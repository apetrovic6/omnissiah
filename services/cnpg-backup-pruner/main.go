// cnpg-backup-pruner deletes CloudNativePG Backup objects (records only: the
// data in Garage is pruned by each ObjectStore's retentionPolicy) that are
// older than -max-age-days, except the newest -keep completed backups of each
// cluster and any backup that is still in progress (HOM-136).
//
// It runs in-cluster with its ServiceAccount and talks to the API server with
// the standard library only, so the image is this one static binary.
package main

import (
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
	"sort"
	"strings"
	"time"
)

const (
	saDir    = "/var/run/secrets/kubernetes.io/serviceaccount"
	apiGroup = "/apis/postgresql.cnpg.io/v1"
)

type backup struct {
	Metadata struct {
		Name              string    `json:"name"`
		Namespace         string    `json:"namespace"`
		CreationTimestamp time.Time `json:"creationTimestamp"`
	} `json:"metadata"`
	Spec struct {
		Cluster struct {
			Name string `json:"name"`
		} `json:"cluster"`
	} `json:"spec"`
	Status struct {
		Phase string `json:"phase"`
	} `json:"status"`
}

type backupList struct {
	Metadata struct {
		Continue string `json:"continue"`
	} `json:"metadata"`
	Items []backup `json:"items"`
}

// inProgress phases are never deleted; an empty phase means the operator has
// not picked the backup up yet.
var inProgress = map[string]bool{"": true, "pending": true, "started": true, "running": true}

// selectForDeletion returns the backups to delete, oldest first.
func selectForDeletion(items []backup, now time.Time, maxAge time.Duration, keep int) []backup {
	protected := map[string]bool{}
	completed := map[string][]backup{} // by namespace/cluster
	for _, b := range items {
		if b.Status.Phase == "completed" {
			key := b.Metadata.Namespace + "/" + b.Spec.Cluster.Name
			completed[key] = append(completed[key], b)
		}
	}
	for _, list := range completed {
		sort.Slice(list, func(i, j int) bool {
			return list[i].Metadata.CreationTimestamp.After(list[j].Metadata.CreationTimestamp)
		})
		for i := 0; i < keep && i < len(list); i++ {
			protected[list[i].Metadata.Namespace+"/"+list[i].Metadata.Name] = true
		}
	}
	cutoff := now.Add(-maxAge)
	var out []backup
	for _, b := range items {
		id := b.Metadata.Namespace + "/" + b.Metadata.Name
		if inProgress[b.Status.Phase] || protected[id] || !b.Metadata.CreationTimestamp.Before(cutoff) {
			continue
		}
		out = append(out, b)
	}
	sort.Slice(out, func(i, j int) bool {
		return out[i].Metadata.CreationTimestamp.Before(out[j].Metadata.CreationTimestamp)
	})
	return out
}

type client struct {
	base  string
	token string
	http  *http.Client
}

func inCluster() (*client, error) {
	host, port := os.Getenv("KUBERNETES_SERVICE_HOST"), os.Getenv("KUBERNETES_SERVICE_PORT")
	if host == "" || port == "" {
		return nil, errors.New("not running in a cluster (KUBERNETES_SERVICE_HOST/PORT unset)")
	}
	token, err := os.ReadFile(saDir + "/token")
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
		base:  "https://" + net.JoinHostPort(host, port),
		token: strings.TrimSpace(string(token)),
		http: &http.Client{
			Timeout:   30 * time.Second,
			Transport: &http.Transport{TLSClientConfig: &tls.Config{RootCAs: pool, MinVersion: tls.VersionTLS12}},
		},
	}, nil
}

func (c *client) do(ctx context.Context, method, path string, ok ...int) ([]byte, int, error) {
	req, err := http.NewRequestWithContext(ctx, method, c.base+path, nil)
	if err != nil {
		return nil, 0, err
	}
	req.Header.Set("Authorization", "Bearer "+c.token)
	req.Header.Set("Accept", "application/json")
	resp, err := c.http.Do(req)
	if err != nil {
		return nil, 0, err
	}
	defer resp.Body.Close()
	body, err := io.ReadAll(io.LimitReader(resp.Body, 64<<20))
	if err != nil {
		return nil, resp.StatusCode, err
	}
	for _, code := range ok {
		if resp.StatusCode == code {
			return body, resp.StatusCode, nil
		}
	}
	return nil, resp.StatusCode, fmt.Errorf("%s %s: %s: %s", method, path, resp.Status, strings.TrimSpace(string(body)))
}

func (c *client) listBackups(ctx context.Context) ([]backup, error) {
	var all []backup
	cont := ""
	for {
		q := url.Values{"limit": {"500"}}
		if cont != "" {
			q.Set("continue", cont)
		}
		body, _, err := c.do(ctx, http.MethodGet, apiGroup+"/backups?"+q.Encode(), http.StatusOK)
		if err != nil {
			return nil, err
		}
		var page backupList
		if err := json.Unmarshal(body, &page); err != nil {
			return nil, err
		}
		all = append(all, page.Items...)
		if cont = page.Metadata.Continue; cont == "" {
			return all, nil
		}
	}
}

func (c *client) deleteBackup(ctx context.Context, b backup) error {
	path := fmt.Sprintf("%s/namespaces/%s/backups/%s", apiGroup,
		url.PathEscape(b.Metadata.Namespace), url.PathEscape(b.Metadata.Name))
	// 404: already gone (idempotent, like kubectl --ignore-not-found).
	_, _, err := c.do(ctx, http.MethodDelete, path, http.StatusOK, http.StatusAccepted, http.StatusNotFound)
	return err
}

func main() {
	maxAgeDays := flag.Int("max-age-days", 35, "delete backups older than this many days")
	keep := flag.Int("keep", 7, "always keep this many newest completed backups per cluster")
	dryRun := flag.Bool("dry-run", false, "print what would be deleted, delete nothing")
	input := flag.String("input", "", "read the Backup list from this JSON file (`kubectl get backups -A -o json`) instead of the API; implies -dry-run")
	flag.Parse()
	log.SetFlags(0)

	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Minute)
	defer cancel()
	var c *client
	var items []backup
	if *input != "" {
		*dryRun = true
		raw, err := os.ReadFile(*input)
		if err != nil {
			log.Fatal(err)
		}
		var list backupList
		if err := json.Unmarshal(raw, &list); err != nil {
			log.Fatal(err)
		}
		items = list.Items
	} else {
		var err error
		if c, err = inCluster(); err != nil {
			log.Fatal(err)
		}
		if items, err = c.listBackups(ctx); err != nil {
			log.Fatal(err)
		}
	}
	doomed := selectForDeletion(items, time.Now(), time.Duration(*maxAgeDays)*24*time.Hour, *keep)
	if len(doomed) == 0 {
		fmt.Printf("nothing to prune: %d backups, none older than %d days outside the newest %d completed per cluster\n",
			len(items), *maxAgeDays, *keep)
		return
	}
	verb := "deleting"
	if *dryRun {
		verb = "would delete"
	}
	fmt.Printf("%s %d of %d backups:\n", verb, len(doomed), len(items))
	failed := 0
	for _, b := range doomed {
		fmt.Printf("  %s/%s (cluster %s, %s, %s)\n", b.Metadata.Namespace, b.Metadata.Name,
			b.Spec.Cluster.Name, b.Status.Phase, b.Metadata.CreationTimestamp.Format(time.RFC3339))
		if *dryRun {
			continue
		}
		if err := c.deleteBackup(ctx, b); err != nil {
			log.Print(err)
			failed++
		}
	}
	if failed > 0 {
		log.Fatalf("%d deletions failed", failed)
	}
}
