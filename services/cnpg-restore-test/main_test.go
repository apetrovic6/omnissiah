package main

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"os/signal"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"
)

const clusterPath = "/apis/postgresql.cnpg.io/v1/namespaces/restore-tests/clusters"

var testNow = time.Date(2026, 12, 28, 5, 20, 0, 0, time.UTC)

// fakeAPI holds at most one Cluster and enforces the UID precondition the way
// the API server does.
type fakeAPI struct {
	mu          sync.Mutex
	uid         string // of the Cluster that exists; "" for none
	created     map[string]any
	phase       string
	pvcs        int // volumes left after the Cluster is gone
	deletes     []string
	policies    []string // propagationPolicy of each delete
	deleteFails int
	noUID       bool // the create answer has no UID
	notReady    bool
	noPrimary   bool
	noPassword  bool
	stuck       bool // a delete is accepted, but the Cluster stays
	onCreate    func()
	onGet       func()
}

func (f *fakeAPI) ServeHTTP(w http.ResponseWriter, req *http.Request) {
	f.mu.Lock()
	defer f.mu.Unlock()
	reply := func(code int, v any) {
		w.WriteHeader(code)
		_ = json.NewEncoder(w).Encode(v)
	}
	fail := func(code int, msg string) { reply(code, map[string]any{"message": msg}) }
	object := func() map[string]any {
		status := map[string]any{"phase": f.phase, "readyInstances": 1, "currentPrimary": "rt-x-1"}
		if f.notReady {
			status["readyInstances"] = 0
		}
		if f.noPrimary {
			status["currentPrimary"] = ""
		}
		return map[string]any{"metadata": map[string]any{"uid": f.uid}, "status": status}
	}
	if req.Header.Get("Authorization") != "Bearer test-token" {
		fail(401, "no token")
		return
	}
	switch path := req.URL.Path; {
	case req.Method == http.MethodPost && path == clusterPath:
		if f.uid != "" {
			fail(409, "already exists")
			return
		}
		_ = json.NewDecoder(req.Body).Decode(&f.created)
		f.uid = "mine"
		if f.onCreate != nil {
			f.onCreate()
		}
		answer := object()
		if f.noUID {
			answer["metadata"] = map[string]any{}
		}
		reply(201, answer)
	case req.Method == http.MethodGet && path == clusterPath+"/rt-x":
		if f.onGet != nil {
			f.onGet()
		}
		if f.uid == "" {
			fail(404, "not found")
			return
		}
		reply(200, object())
	case req.Method == http.MethodDelete && path == clusterPath+"/rt-x":
		var options struct {
			Preconditions struct {
				UID string `json:"uid"`
			} `json:"preconditions"`
			PropagationPolicy string `json:"propagationPolicy"`
		}
		_ = json.NewDecoder(req.Body).Decode(&options)
		f.deletes = append(f.deletes, options.Preconditions.UID)
		f.policies = append(f.policies, options.PropagationPolicy)
		switch {
		case f.deleteFails > 0:
			f.deleteFails--
			fail(500, "try again")
		case f.uid == "":
			fail(404, "not found")
		case options.Preconditions.UID != "" && options.Preconditions.UID != f.uid:
			fail(409, "the UID in the precondition does not match")
		case f.stuck:
			reply(200, map[string]any{})
		default:
			f.uid = ""
			reply(200, map[string]any{})
		}
	case strings.HasSuffix(path, "/secrets/rt-x-superuser"):
		password := []byte("pw")
		if f.noPassword {
			password = nil
		}
		reply(200, map[string]any{"data": map[string][]byte{"password": password}})
	case strings.HasSuffix(path, "/persistentvolumeclaims"):
		if req.URL.Query().Get("labelSelector") != "cnpg.io/cluster=rt-x" {
			fail(400, "wrong selector")
			return
		}
		reply(200, map[string]any{"items": make([]map[string]any, f.pvcs)})
	default:
		fail(404, req.Method+" "+path)
	}
}

func newRunner(t *testing.T, f *fakeAPI) *runner {
	t.Helper()
	if f.phase == "" {
		f.phase = healthyPhase
	}
	server := httptest.NewServer(f)
	t.Cleanup(server.Close)
	token := filepath.Join(t.TempDir(), "token")
	if err := os.WriteFile(token, []byte("test-token\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	answers := map[string]string{
		backupStartSQL:                  epoch(testNow.Add(-3 * time.Hour)),
		"SELECT count(*) FROM public.a": "10",
		"newest":                        epoch(testNow.Add(-4 * time.Hour)),
	}
	return &runner{
		cfg: config{
			Cluster: map[string]any{
				"metadata": map[string]any{"name": "rt-x", "namespace": "restore-tests"},
				"spec":     map[string]any{"instances": 1},
			},
			MinFreeGiB: 20, BackupMaxAgeHours: 36,
			MinRows: map[string]int64{"public.a": 10},
			Newest:  []newestCheck{{Name: "a.updated", SQL: "newest", MaxLagHours: 24}},
		},
		api:     &client{base: server.URL, namespace: "restore-tests", tokenFile: token, http: server.Client()},
		jobName: "job", jobUID: "job-uid",
		freeGiB: func() (uint64, error) { return 60, nil },
		query: func(_ context.Context, password, sql string) (string, error) {
			if password != "pw" {
				return "", errors.New("wrong password")
			}
			return answers[sql], nil
		},
		now: func() time.Time { return testNow }, poll: time.Millisecond,
		cleanup: 200 * time.Millisecond, dbReturn: time.Minute,
	}
}

func epoch(t time.Time) string {
	raw, _ := json.Marshal(t.Unix())
	return string(raw)
}

func wantError(t *testing.T, err error, part string) {
	t.Helper()
	if err == nil || !strings.Contains(err.Error(), part) {
		t.Fatalf("got error %v, want one with %q", err, part)
	}
}

func wantDeletedMine(t *testing.T, f *fakeAPI) {
	t.Helper()
	if f.uid != "" || len(f.deletes) == 0 {
		t.Fatalf("the Cluster is still there (uid %q, deletes %q)", f.uid, f.deletes)
	}
	for _, uid := range f.deletes {
		if uid != "mine" {
			t.Fatalf("a delete without our UID: %q", f.deletes)
		}
	}
	for _, policy := range f.policies {
		if policy != "Background" {
			t.Fatalf("a delete that may orphan the volumes: propagationPolicy %q", f.policies)
		}
	}
}

func TestPass(t *testing.T) {
	f := &fakeAPI{deleteFails: 2}
	if err := newRunner(t, f).run(context.Background()); err != nil {
		t.Fatal(err)
	}
	wantDeletedMine(t, f)
	owners := f.created["metadata"].(map[string]any)["ownerReferences"].([]any)
	if owner := owners[0].(map[string]any); owner["uid"] != "job-uid" || owner["kind"] != "Job" {
		t.Fatalf("the Cluster is not owned by the Job: %v", owner)
	}
}

func TestExistingClusterIsLeftAlone(t *testing.T) {
	f := &fakeAPI{uid: "someone-else"}
	wantError(t, newRunner(t, f).run(context.Background()), "already exists")
	if f.uid != "someone-else" || len(f.deletes) != 0 {
		t.Fatalf("touched a Cluster it did not create (uid %q, deletes %q)", f.uid, f.deletes)
	}
}

func TestReplacedClusterIsLeftAlone(t *testing.T) {
	// Ours is swapped for another one of the same name between two reads.
	f := &fakeAPI{}
	f.onGet = func() { f.uid = "someone-else" }
	err := newRunner(t, f).run(context.Background())
	wantError(t, err, "replaced by another one")
	wantError(t, err, "not the one this run created")
	if f.uid != "someone-else" {
		t.Fatal("deleted a Cluster it did not create")
	}
}

func TestSigtermCleansUp(t *testing.T) {
	for _, during := range []string{"create", "wait"} {
		t.Run(during, func(t *testing.T) {
			ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM)
			defer stop()
			f := &fakeAPI{phase: "Setting up primary"}
			terminate := sync.OnceFunc(func() {
				if err := syscall.Kill(os.Getpid(), syscall.SIGTERM); err != nil {
					t.Error(err)
				}
				<-ctx.Done()
			})
			if during == "create" {
				f.onCreate = terminate
			} else {
				f.onGet = terminate
			}
			wantError(t, newRunner(t, f).run(ctx), "did not finish")
			wantDeletedMine(t, f)
		})
	}
}

func TestTimeoutCleansUp(t *testing.T) {
	f := &fakeAPI{phase: "Setting up primary"}
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Millisecond)
	defer cancel()
	wantError(t, newRunner(t, f).run(ctx), "Setting up primary")
	wantDeletedMine(t, f)
}

func TestLeftoverVolumesFail(t *testing.T) {
	f := &fakeAPI{pvcs: 2}
	wantError(t, newRunner(t, f).run(context.Background()), "2 of its volumes are still there")
}

func TestLowDiskCreatesNothing(t *testing.T) {
	f := &fakeAPI{}
	r := newRunner(t, f)
	r.freeGiB = func() (uint64, error) { return 19, nil }
	wantError(t, r.run(context.Background()), "19 GiB free")
	if f.created != nil {
		t.Fatal("created a Cluster on a full disk")
	}
}

func TestBadConfigCreatesNothing(t *testing.T) {
	meta := func(r *runner) map[string]any { return r.cfg.Cluster["metadata"].(map[string]any) }
	cases := map[string]struct {
		change func(*runner)
		want   string
	}{
		"name":      {func(r *runner) { meta(r)["name"] = "pg-pilot" }, "does not start with rt-"},
		"namespace": {func(r *runner) { meta(r)["namespace"] = "pilot" }, `for namespace "pilot"`},
		"no tables": {func(r *runner) { r.cfg.MinRows = nil }, "no table to count"},
	}
	for name, c := range cases {
		t.Run(name, func(t *testing.T) {
			f := &fakeAPI{}
			r := newRunner(t, f)
			c.change(r)
			wantError(t, r.run(context.Background()), c.want)
			if f.created != nil {
				t.Fatal("created a Cluster")
			}
		})
	}
}

func TestNotReadyIsNotHealthy(t *testing.T) {
	for name, f := range map[string]*fakeAPI{
		"no ready instance": {notReady: true},
		"no primary":        {noPrimary: true},
	} {
		t.Run(name, func(t *testing.T) {
			ctx, cancel := context.WithTimeout(context.Background(), 20*time.Millisecond)
			defer cancel()
			wantError(t, newRunner(t, f).run(ctx), "did not finish")
			wantDeletedMine(t, f)
		})
	}
}

func TestVanishedClusterFailsAtOnce(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	f := &fakeAPI{}
	f.onGet = func() { f.uid = "" }
	wantError(t, newRunner(t, f).run(ctx), "disappeared")
}

func TestCreateWithoutUIDDeletesNothing(t *testing.T) {
	f := &fakeAPI{noUID: true}
	wantError(t, newRunner(t, f).run(context.Background()), "without a UID")
	if len(f.deletes) != 0 {
		t.Fatalf("deleted without knowing the UID: %q", f.deletes)
	}
}

func TestEmptyPasswordFails(t *testing.T) {
	f := &fakeAPI{noPassword: true}
	wantError(t, newRunner(t, f).run(context.Background()), "has no password")
	wantDeletedMine(t, f)
}

func TestStuckClusterIsNotGone(t *testing.T) {
	wantError(t, newRunner(t, &fakeAPI{stuck: true}).run(context.Background()), "the Cluster is still there")
}

func TestLostDatabaseIsGivenUp(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	r := newRunner(t, &fakeAPI{})
	clock := testNow
	r.now = func() time.Time { clock = clock.Add(20 * time.Second); return clock }
	r.query = func(context.Context, string, string) (string, error) { return "", errConnection }
	_, err := r.number(ctx, "pw", "q")
	if !errors.Is(err, errConnection) || ctx.Err() != nil {
		t.Fatalf("got %v (context: %v), want to give up after dbReturn", err, ctx.Err())
	}
}

func TestForbiddenFieldsCreateNothing(t *testing.T) {
	for _, field := range []string{"plugins", "backup", "replica"} {
		f := &fakeAPI{}
		r := newRunner(t, f)
		r.cfg.Cluster["spec"].(map[string]any)[field] = map[string]any{}
		wantError(t, r.run(context.Background()), "spec."+field)
		if f.created != nil {
			t.Fatalf("created a Cluster with spec.%s", field)
		}
	}
}

func TestBadDataFailsAndCleansUp(t *testing.T) {
	cases := map[string]struct{ sql, answer, want string }{
		"empty table":  {"SELECT count(*) FROM public.a", "0", "public.a has 0 rows"},
		"one row less": {"SELECT count(*) FROM public.a", "9", "public.a has 9 rows"},
		"future":       {backupStartSQL, epoch(testNow.Add(time.Hour)), "newest backup is -1h0m0s old"},
		"old backup":   {backupStartSQL, epoch(testNow.Add(-37 * time.Hour)), "newest backup is 37h0m0s old"},
		"old rows":     {"newest", epoch(testNow.Add(-28 * time.Hour)), "newest a.updated is 25h0m0s older"},
		"no timestamp": {"newest", "", "is the table empty?"},
	}
	for name, c := range cases {
		t.Run(name, func(t *testing.T) {
			f := &fakeAPI{}
			r := newRunner(t, f)
			good := r.query
			r.query = func(ctx context.Context, password, sql string) (string, error) {
				if sql == c.sql {
					return c.answer, nil
				}
				return good(ctx, password, sql)
			}
			wantError(t, r.run(context.Background()), c.want)
			wantDeletedMine(t, f)
		})
	}
}

func TestOnlyLostConnectionsAreRetried(t *testing.T) {
	for _, c := range []struct {
		err   error
		calls int
	}{{errConnection, 3}, {errors.New("relation does not exist"), 1}} {
		r := newRunner(t, &fakeAPI{})
		calls := 0
		r.query = func(context.Context, string, string) (string, error) {
			if calls++; calls < 3 {
				return "", c.err
			}
			return "7", nil
		}
		_, err := r.number(context.Background(), "pw", "q")
		if calls != c.calls || (err == nil) != (c.calls == 3) {
			t.Fatalf("%v: %d calls, error %v", c.err, calls, err)
		}
	}
}
