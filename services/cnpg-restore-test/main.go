// cnpg-restore-test restores one CloudNativePG database from its latest backup
// into a throwaway Cluster, checks the data, and deletes the Cluster (HOM-174).
//
// It runs in-cluster as a Job. The Cluster manifest and the checks come from a
// JSON file that Nix renders (apps/datavault/restore-tests). It uses the
// standard library plus `psql`, which the Postgres image it runs in provides.
//
// It deletes only the Cluster it created itself, by UID. If the name is taken,
// it fails and leaves that Cluster alone. If the program is killed, the Job's
// TTL and the Cluster's ownerReference remove what is left.
package main

import (
	"bytes"
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"
)

const (
	saDir        = "/var/run/secrets/kubernetes.io/serviceaccount"
	namePrefix   = "rt-"
	healthyPhase = "Cluster in healthy state"

	// CNPG's PGDATA keeps the restored backup's label under this name once
	// recovery is over. Postgres itself parses the timestamp and its zone.
	backupStartSQL = `SELECT extract(epoch FROM substring(pg_read_file('backup_label.old') FROM 'START TIME: ([^\n]*)')::timestamptz)::bigint`
)

type config struct {
	// Cluster is the complete manifest, without ownerReferences.
	Cluster map[string]any `json:"cluster"`
	// Database is the database the checks run in.
	Database string `json:"database"`
	// MinFreeGiB is the free space the node's disk must have before the start.
	MinFreeGiB uint64 `json:"minFreeGiB"`
	// BackupMaxAgeHours is how old the restored base backup may be.
	BackupMaxAgeHours int64 `json:"backupMaxAgeHours"`
	// MinRows is the least number of rows per table.
	MinRows map[string]int64 `json:"minRows"`
	// Newest are timestamps that must be close enough to the backup's start.
	Newest []newestCheck `json:"newest"`
}

type newestCheck struct {
	// Name says what the query reads; SQL returns one epoch, in seconds.
	Name string `json:"name"`
	SQL  string `json:"sql"`
	// MaxLagHours is how much older than the backup's start it may be.
	MaxLagHours int64 `json:"maxLagHours"`
}

type clusterObject struct {
	Metadata struct {
		UID string `json:"uid"`
	} `json:"metadata"`
	Status struct {
		Phase          string `json:"phase"`
		PhaseReason    string `json:"phaseReason"`
		ReadyInstances int    `json:"readyInstances"`
		CurrentPrimary string `json:"currentPrimary"`
	} `json:"status"`
}

// validate refuses a manifest that could archive to, or apply retention on,
// the backups it restores from. The read-only S3 key is the hard limit; this
// catches a mistake before anything is created.
func (c *config) validate(namespace string) error {
	meta, _ := c.Cluster["metadata"].(map[string]any)
	spec, _ := c.Cluster["spec"].(map[string]any)
	if meta == nil || spec == nil {
		return errors.New("the Cluster manifest has no metadata or spec")
	}
	if name, _ := meta["name"].(string); !strings.HasPrefix(name, namePrefix) {
		return fmt.Errorf("the Cluster name %q does not start with %s", name, namePrefix)
	}
	if ns, _ := meta["namespace"].(string); ns != namespace {
		return fmt.Errorf("the Cluster is for namespace %q, this Job runs in %q", ns, namespace)
	}
	for _, field := range []string{"plugins", "backup", "replica"} {
		if _, found := spec[field]; found {
			return fmt.Errorf("the Cluster sets spec.%s, which could write to the backups", field)
		}
	}
	if len(c.MinRows) == 0 {
		return errors.New("no table to count: an empty database would pass")
	}
	return nil
}

func (c *config) clusterName() string {
	return c.Cluster["metadata"].(map[string]any)["name"].(string)
}

type apiError struct {
	code int
	msg  string
}

func (e *apiError) Error() string { return e.msg }

func hasCode(err error, code int) bool {
	var e *apiError
	return errors.As(err, &e) && e.code == code
}

type client struct {
	base      string
	namespace string
	tokenFile string
	http      *http.Client
}

func inCluster() (*client, error) {
	host, port := os.Getenv("KUBERNETES_SERVICE_HOST"), os.Getenv("KUBERNETES_SERVICE_PORT")
	if host == "" || port == "" {
		return nil, errors.New("not running in a cluster (KUBERNETES_SERVICE_HOST/PORT unset)")
	}
	ns, err := os.ReadFile(saDir + "/namespace")
	if err != nil {
		return nil, err
	}
	caPEM, err := os.ReadFile(saDir + "/ca.crt")
	if err != nil {
		return nil, err
	}
	pool := x509.NewCertPool()
	if !pool.AppendCertsFromPEM(caPEM) {
		return nil, errors.New("no certificates in " + saDir + "/ca.crt")
	}
	return &client{
		base:      "https://" + net.JoinHostPort(host, port),
		namespace: strings.TrimSpace(string(ns)),
		tokenFile: saDir + "/token",
		http: &http.Client{
			Timeout:   30 * time.Second,
			Transport: &http.Transport{TLSClientConfig: &tls.Config{RootCAs: pool, MinVersion: tls.VersionTLS12}},
		},
	}, nil
}

// do sends one request and decodes a 2xx answer into out (if not nil).
func (c *client) do(ctx context.Context, method, path string, in, out any) error {
	var body io.Reader
	if in != nil {
		raw, err := json.Marshal(in)
		if err != nil {
			return err
		}
		body = bytes.NewReader(raw)
	}
	req, err := http.NewRequestWithContext(ctx, method, c.base+path, body)
	if err != nil {
		return err
	}
	// Read every time: the kubelet rotates the projected token.
	token, err := os.ReadFile(c.tokenFile)
	if err != nil {
		return err
	}
	req.Header.Set("Authorization", "Bearer "+strings.TrimSpace(string(token)))
	req.Header.Set("Accept", "application/json")
	if in != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	resp, err := c.http.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	raw, err := io.ReadAll(io.LimitReader(resp.Body, 16<<20))
	if err != nil {
		return err
	}
	if resp.StatusCode/100 != 2 {
		// Only the message: a Status never carries the object, but stay strict.
		var status struct {
			Message string `json:"message"`
		}
		_ = json.Unmarshal(raw, &status)
		return &apiError{resp.StatusCode, fmt.Sprintf("%s %s: %s: %s", method, path, resp.Status, status.Message)}
	}
	if out == nil {
		return nil
	}
	return json.Unmarshal(raw, out)
}

func (c *client) clustersPath() string {
	return "/apis/postgresql.cnpg.io/v1/namespaces/" + url.PathEscape(c.namespace) + "/clusters"
}

func (c *client) corePath(rest string) string {
	return "/api/v1/namespaces/" + url.PathEscape(c.namespace) + "/" + rest
}

// errConnection marks a query that never reached a server, or lost it.
var errConnection = errors.New("no database connection")

type runner struct {
	cfg      config
	api      *client
	jobName  string
	jobUID   string
	freeGiB  func() (uint64, error)
	query    func(ctx context.Context, password, sql string) (string, error)
	now      func() time.Time
	poll     time.Duration
	cleanup  time.Duration // limit for the deletion
	dbReturn time.Duration // how long a lost database may take to come back
}

// run is the whole test. It returns nil only if the data passed its checks and
// everything it created is gone again.
func (r *runner) run(ctx context.Context) (err error) {
	if err := r.cfg.validate(r.api.namespace); err != nil {
		return err
	}
	free, err := r.freeGiB()
	if err != nil {
		return fmt.Errorf("reading the node's free disk space: %w", err)
	}
	if free < r.cfg.MinFreeGiB {
		return fmt.Errorf("the node has %d GiB free, below the %d GiB this test wants; nothing was created", free, r.cfg.MinFreeGiB)
	}

	started := r.now()
	uid, err := r.create(ctx)
	if err != nil {
		return err
	}
	defer func() {
		// Not ctx: it is already over after a timeout or SIGTERM.
		cleanupCtx, cancel := context.WithTimeout(context.WithoutCancel(ctx), r.cleanup)
		defer cancel()
		if cleanupErr := r.remove(cleanupCtx, uid); cleanupErr != nil {
			err = errors.Join(err, fmt.Errorf("cleanup: %w", cleanupErr))
		}
	}()

	if err := r.waitHealthy(ctx, uid); err != nil {
		return err
	}
	log.Printf("restored and healthy after %s", r.now().Sub(started).Round(time.Second))
	return r.check(ctx)
}

// create makes the Cluster and returns its UID. Any error means that there is
// no Cluster of ours to delete by UID.
func (r *runner) create(ctx context.Context) (string, error) {
	if err := ctx.Err(); err != nil {
		return "", err
	}
	manifest := map[string]any{}
	for k, v := range r.cfg.Cluster {
		manifest[k] = v
	}
	meta := map[string]any{}
	for k, v := range r.cfg.Cluster["metadata"].(map[string]any) {
		meta[k] = v
	}
	meta["ownerReferences"] = []map[string]any{{
		"apiVersion": "batch/v1", "kind": "Job", "name": r.jobName, "uid": r.jobUID,
		"controller": false, "blockOwnerDeletion": false,
	}}
	manifest["metadata"] = meta

	// A SIGTERM must not cut this request: its answer holds the UID.
	createCtx, cancel := context.WithTimeout(context.WithoutCancel(ctx), 30*time.Second)
	defer cancel()
	var created clusterObject
	err := r.api.do(createCtx, http.MethodPost, r.api.clustersPath(), manifest, &created)
	if hasCode(err, http.StatusConflict) {
		return "", fmt.Errorf("a Cluster %s already exists; it is not ours, so it stays: %w", r.cfg.clusterName(), err)
	}
	if err != nil {
		return "", fmt.Errorf("creating the Cluster: %w", err)
	}
	if created.Metadata.UID == "" {
		return "", errors.New("the API server returned a Cluster without a UID; the Job's TTL removes it")
	}
	log.Printf("created Cluster %s (%s)", r.cfg.clusterName(), created.Metadata.UID)
	return created.Metadata.UID, nil
}

func (r *runner) waitHealthy(ctx context.Context, uid string) error {
	last := ""
	for {
		var c clusterObject
		err := r.api.do(ctx, http.MethodGet, r.api.clustersPath()+"/"+r.cfg.clusterName(), nil, &c)
		switch {
		case hasCode(err, http.StatusNotFound):
			return errors.New("the Cluster disappeared while it was being restored")
		case err != nil:
			if ctx.Err() == nil {
				log.Printf("reading the Cluster: %v (will retry)", err)
			}
		case c.Metadata.UID != uid:
			return errors.New("the Cluster was replaced by another one while it was being restored")
		default:
			if state := strings.TrimSpace(c.Status.Phase + " " + c.Status.PhaseReason); state != last {
				log.Printf("cluster: %s", state)
				last = state
			}
			if c.Status.Phase == healthyPhase && c.Status.ReadyInstances == 1 && c.Status.CurrentPrimary != "" {
				return nil
			}
		}
		if err := sleep(ctx, r.poll); err != nil {
			return fmt.Errorf("the restore did not finish (last state %q): %w", last, err)
		}
	}
}

// check runs every check and reports all failures, not only the first.
func (r *runner) check(ctx context.Context) error {
	password, err := r.password(ctx)
	if err != nil {
		return err
	}
	start, err := r.number(ctx, password, backupStartSQL)
	if err != nil {
		return fmt.Errorf("the restored backup's start time: %w", err)
	}
	backupStart := time.Unix(start, 0).UTC()
	age := r.now().Sub(backupStart)
	log.Printf("base backup started %s, %s ago", backupStart.Format(time.RFC3339), age.Round(time.Minute))

	var failed []error
	if limit := time.Duration(r.cfg.BackupMaxAgeHours) * time.Hour; age > limit || age < -5*time.Minute {
		failed = append(failed, fmt.Errorf("the newest backup is %s old, the limit is %s", age.Round(time.Minute), limit))
	}
	for table, least := range r.cfg.MinRows {
		rows, err := r.number(ctx, password, "SELECT count(*) FROM "+table)
		switch {
		case err != nil:
			failed = append(failed, fmt.Errorf("counting %s: %w", table, err))
		case rows < least:
			failed = append(failed, fmt.Errorf("%s has %d rows, expected at least %d", table, rows, least))
		default:
			log.Printf("%s: %d rows (at least %d)", table, rows, least)
		}
	}
	for _, n := range r.cfg.Newest {
		epoch, err := r.number(ctx, password, n.SQL)
		if err != nil {
			failed = append(failed, fmt.Errorf("newest %s: %w", n.Name, err))
			continue
		}
		newest := time.Unix(epoch, 0).UTC()
		lag, limit := backupStart.Sub(newest), time.Duration(n.MaxLagHours)*time.Hour
		if lag > limit {
			failed = append(failed, fmt.Errorf("newest %s is %s older than the backup, the limit is %s", n.Name, lag.Round(time.Minute), limit))
			continue
		}
		log.Printf("newest %s: %s", n.Name, newest.Format(time.RFC3339))
	}
	return errors.Join(failed...)
}

func (r *runner) password(ctx context.Context) (string, error) {
	var secret struct {
		Data map[string][]byte `json:"data"`
	}
	if err := r.api.do(ctx, http.MethodGet, r.api.corePath("secrets/"+r.cfg.clusterName()+"-superuser"), nil, &secret); err != nil {
		return "", fmt.Errorf("reading the throwaway's superuser Secret: %w", err)
	}
	if len(secret.Data["password"]) == 0 {
		return "", errors.New("the throwaway's superuser Secret has no password")
	}
	return string(secret.Data["password"]), nil
}

// number runs a query that returns one integer. It retries only a missing
// connection: CNPG restarts the instance once after the restore, to drop the
// Barman sidecar.
func (r *runner) number(ctx context.Context, password, sql string) (int64, error) {
	deadline := r.now().Add(r.dbReturn)
	for {
		out, err := r.query(ctx, password, sql)
		if err == nil {
			out = strings.TrimSpace(out)
			if out == "" {
				return 0, errors.New("no value (is the table empty?)")
			}
			return strconv.ParseInt(out, 10, 64)
		}
		if !errors.Is(err, errConnection) || r.now().After(deadline) {
			return 0, err
		}
		if sleepErr := sleep(ctx, r.poll); sleepErr != nil {
			return 0, errors.Join(err, sleepErr)
		}
	}
}

// remove deletes the Cluster with this UID and waits until its volumes are
// gone. The UID precondition makes the API server refuse any other Cluster of
// the same name.
func (r *runner) remove(ctx context.Context, uid string) error {
	name := r.cfg.clusterName()
	path := r.api.clustersPath() + "/" + name
	options := map[string]any{
		"apiVersion": "v1", "kind": "DeleteOptions", "propagationPolicy": "Background",
		"preconditions": map[string]any{"uid": uid},
	}
	for {
		err := r.api.do(ctx, http.MethodDelete, path, options, nil)
		if err == nil || hasCode(err, http.StatusNotFound) {
			break
		}
		if hasCode(err, http.StatusConflict) {
			return fmt.Errorf("the Cluster %s is not the one this run created; it stays: %w", name, err)
		}
		log.Printf("deleting the Cluster: %v (will retry)", err)
		if sleepErr := sleep(ctx, r.poll); sleepErr != nil {
			return errors.Join(err, sleepErr)
		}
	}
	// A PVC goes only once no pod uses it, so no PVC means no pod either.
	selector := url.Values{"labelSelector": {"cnpg.io/cluster=" + name}}
	left := "the Cluster is still there"
	for {
		var c clusterObject
		var pvcs struct {
			Items []json.RawMessage `json:"items"`
		}
		err := r.api.do(ctx, http.MethodGet, path, nil, &c)
		if hasCode(err, http.StatusNotFound) || (err == nil && c.Metadata.UID != uid) {
			err = r.api.do(ctx, http.MethodGet, r.api.corePath("persistentvolumeclaims?"+selector.Encode()), nil, &pvcs)
			if err == nil && len(pvcs.Items) == 0 {
				log.Printf("deleted Cluster %s and its volumes", name)
				return nil
			}
			if err == nil {
				left = fmt.Sprintf("the Cluster is gone, but %d of its volumes are still there", len(pvcs.Items))
			}
		}
		if sleepErr := sleep(ctx, r.poll); sleepErr != nil {
			return errors.Join(errors.New(left), err, sleepErr)
		}
	}
}

func sleep(ctx context.Context, d time.Duration) error {
	t := time.NewTimer(d)
	defer t.Stop()
	select {
	case <-ctx.Done():
		return context.Cause(ctx)
	case <-t.C:
		return nil
	}
}

// psql returns a query function for the throwaway's read-write Service.
func psql(host, database string) func(context.Context, string, string) (string, error) {
	return func(ctx context.Context, password, sql string) (string, error) {
		cmd := exec.CommandContext(ctx, "psql", "-XAtq", "-v", "ON_ERROR_STOP=1", "-c", sql)
		cmd.Env = append(os.Environ(),
			"PGHOST="+host, "PGPORT=5432", "PGUSER=postgres", "PGDATABASE="+database,
			"PGPASSWORD="+password, "PGSSLMODE=require", "PGCONNECT_TIMEOUT=10",
			"PGOPTIONS=-c default_transaction_read_only=on -c statement_timeout=300000 -c search_path=")
		var stdout, stderr bytes.Buffer
		cmd.Stdout, cmd.Stderr = &stdout, &stderr
		err := cmd.Run()
		var exit *exec.ExitError
		switch {
		case err == nil:
			return stdout.String(), nil
		case errors.As(err, &exit) && exit.ExitCode() == 2:
			// psql(1): 2 is a connection that failed or went away.
			return "", fmt.Errorf("%w: %s", errConnection, strings.TrimSpace(stderr.String()))
		default:
			return "", fmt.Errorf("psql: %w: %s", err, strings.TrimSpace(stderr.String()))
		}
	}
}

func diskFreeGiB(path string) func() (uint64, error) {
	return func() (uint64, error) {
		var s syscall.Statfs_t
		if err := syscall.Statfs(path, &s); err != nil {
			return 0, err
		}
		return s.Bavail * uint64(s.Bsize) >> 30, nil
	}
}

// install copies this binary, so that a container of another image can run it.
func install(dir string) error {
	self, err := os.Executable()
	if err != nil {
		return err
	}
	raw, err := os.ReadFile(self)
	if err != nil {
		return err
	}
	return os.WriteFile(filepath.Join(dir, "cnpg-restore-test"), raw, 0o755)
}

func main() {
	installDir := flag.String("install", "", "copy this binary into the directory and exit")
	configFile := flag.String("config", "", "the test's JSON file")
	diskPath := flag.String("disk", "/work", "a path on the disk that will hold the throwaway's volumes")
	timeout := flag.Duration("timeout", 45*time.Minute, "limit for the restore and the checks, without the cleanup")
	flag.Parse()
	log.SetFlags(0)

	if *installDir != "" {
		if err := install(*installDir); err != nil {
			log.Fatal(err)
		}
		return
	}

	raw, err := os.ReadFile(*configFile)
	if err != nil {
		log.Fatal(err)
	}
	r := runner{
		jobName: os.Getenv("JOB_NAME"), jobUID: os.Getenv("JOB_UID"),
		freeGiB: diskFreeGiB(*diskPath), now: time.Now,
		poll: 5 * time.Second, cleanup: 8 * time.Minute, dbReturn: 10 * time.Minute,
	}
	if err := json.Unmarshal(raw, &r.cfg); err != nil {
		log.Fatal(err)
	}
	if r.jobName == "" || r.jobUID == "" {
		log.Fatal("JOB_NAME or JOB_UID is unset: without an owner, a crash would leave the Cluster behind")
	}
	if r.api, err = inCluster(); err != nil {
		log.Fatal(err)
	}
	if err := r.cfg.validate(r.api.namespace); err != nil {
		log.Fatal(err)
	}
	r.query = psql(r.cfg.clusterName()+"-rw."+r.api.namespace+".svc", r.cfg.Database)

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, syscall.SIGINT)
	defer stop()
	ctx, cancel := context.WithTimeout(ctx, *timeout)
	defer cancel()
	begin := time.Now()
	if err := r.run(ctx); err != nil {
		log.Fatalf("FAILED after %s: %v", time.Since(begin).Round(time.Second), err)
	}
	log.Printf("PASSED in %s: restored, checked and removed", time.Since(begin).Round(time.Second))
}
