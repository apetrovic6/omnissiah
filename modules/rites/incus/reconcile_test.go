package main

import (
	"encoding/json"
	"fmt"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"
)

const (
	instancesAPI       = "/1.0/instances"
	tankPath           = "/1.0/storage-pools/tank"
	volumePath         = tankPath + "/volumes/custom"
	operationDir       = "/1.0/operations/"
	metricPrefix       = "incus_reconcile_"
	lastSuccess        = metricPrefix + "last_success_timestamp_seconds"
	priorSuccessSample = lastSuccess + " 1234567890\n"
)

// Model the wire format independently of the reconciler. In particular, PUT
// replaces the writable portion rather than merging it into the old object.
type fakeInstancePut struct {
	Architecture string                       `json:"architecture"`
	Config       map[string]string            `json:"config"`
	Devices      map[string]map[string]string `json:"devices"`
	Description  string                       `json:"description"`
	Profiles     []string                     `json:"profiles"`
	Ephemeral    bool                         `json:"ephemeral"`
	Stateful     bool                         `json:"stateful"`
	Restore      string                       `json:"restore,omitempty"`
	DiskOnly     bool                         `json:"disk_only,omitempty"`
}

type fakeInstance struct {
	fakeInstancePut
	Name            string                       `json:"name"`
	Type            string                       `json:"type"`
	Status          string                       `json:"status"`
	Source          map[string]string            `json:"source,omitempty"`
	ExpandedDevices map[string]map[string]string `json:"expanded_devices,omitempty"`
	// Served by GET <instance>/state only: the current QEMU run.
	PID       int64  `json:"-"`
	StartedAt string `json:"-"`
}

type fakeVolumePut struct {
	Config      map[string]string `json:"config"`
	Description string            `json:"description"`
}

type fakeVolume struct {
	fakeVolumePut
	Name        string   `json:"name"`
	Type        string   `json:"type"`
	ContentType string   `json:"content_type"`
	UsedBy      []string `json:"used_by"`
}

type fakeIncus struct {
	t         *testing.T
	mu        sync.Mutex
	instances map[string]*fakeInstance
	volumes   map[string]*fakeVolume
	revisions map[string]int
	pending   map[string]func()
	sequence  int
	first     string
	writes    []string
	waits     int
	conflict  bool
	failAsync bool
}

func (f *fakeIncus) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	f.mu.Lock()
	defer f.mu.Unlock()

	path := r.URL.Path
	if f.first == "" {
		f.first = r.Method + " " + r.URL.RequestURI()
	}
	if r.Method != http.MethodGet {
		f.writes = append(f.writes, r.Method+" "+path)
	}
	switch r.Method + " " + r.URL.RequestURI() {
	case "GET /1.0":
		f.sync(w, map[string]any{"api_version": "1.0", "api_status": "stable", "auth": "trusted"})
		return
	case "GET " + instancesAPI + "?recursion=2":
		instances := make([]*fakeInstance, 0, len(f.instances))
		for _, v := range f.instances {
			instances = append(instances, v)
		}
		slices.SortFunc(instances, func(a, b *fakeInstance) int { return strings.Compare(a.Name, b.Name) })
		f.sync(w, instances)
		return
	case "GET " + tankPath + "/resources":
		f.sync(w, map[string]any{"space": map[string]uint64{"total": 9876543210, "used": 1234567890}})
		return
	case "GET " + volumePath + "?recursion=1":
		volumes := make([]*fakeVolume, 0, len(f.volumes))
		for _, v := range f.volumes {
			volumes = append(volumes, v)
		}
		slices.SortFunc(volumes, func(a, b *fakeVolume) int { return strings.Compare(a.Name, b.Name) })
		f.sync(w, volumes)
		return
	case "POST " + instancesAPI:
		var v fakeInstance
		if !f.decode(w, r, &v) {
			return
		}
		if v.Name == "" || f.instances[v.Name] != nil || v.Source["type"] != "none" || v.Restore != "" {
			f.badRequest(w, r, "invalid instance create")
			return
		}
		for name, d := range v.Devices {
			if d["type"] == "disk" && name != "root" {
				if _, present := d["path"]; present || d["pool"] != "tank" || f.volumes[d["source"]] == nil {
					f.badRequest(w, r, "custom block disk needs an existing volume and no path")
					return
				}
			}
		}
		f.async(w, func() {
			v.Status = "Stopped"
			f.instances[v.Name] = &v
			for name, d := range v.Devices {
				if d["type"] == "disk" && name != "root" {
					vol := f.volumes[d["source"]]
					vol.UsedBy = append(vol.UsedBy, instancesAPI+"/"+v.Name)
					f.revisions[volumePath+"/"+vol.Name]++
				}
			}
		})
		return
	case "POST " + volumePath:
		var v fakeVolume
		if !f.decode(w, r, &v) {
			return
		}
		if v.Name == "" || f.volumes[v.Name] != nil || v.Type != "custom" || v.ContentType != "block" {
			f.badRequest(w, r, "invalid volume create")
			return
		}
		f.volumes[v.Name] = &v
		f.sync(w, nil)
		return
	}

	if op, ok := strings.CutPrefix(path, operationDir); ok && r.Method == http.MethodGet {
		id, suffix := strings.CutSuffix(op, "/wait")
		if complete := f.pending[id]; suffix && r.URL.RawQuery == "timeout=120" && complete != nil {
			delete(f.pending, id)
			f.waits++
			if f.failAsync {
				f.sync(w, map[string]any{"id": id, "status": "Failure", "status_code": 400, "err": "injected asynchronous failure"})
			} else {
				complete()
				f.sync(w, map[string]any{"id": id, "status": "Success", "status_code": 200})
			}
			return
		}
	}
	if base, ok := strings.CutSuffix(path, "/state"); ok && r.Method == http.MethodGet && r.URL.RawQuery == "" {
		if name, ok := itemName(base, instancesAPI); ok && f.instances[name] != nil {
			v := f.instances[name]
			f.sync(w, map[string]any{"status": v.Status, "pid": v.PID, "started_at": v.StartedAt})
			return
		}
	}
	if name, ok := itemName(path, instancesAPI); ok && f.instances[name] != nil && r.URL.RawQuery == "" {
		v := f.instances[name]
		switch r.Method {
		case http.MethodGet:
			w.Header().Set("ETag", f.etag(path))
			f.sync(w, v)
			return
		case http.MethodPut:
			if f.conflict {
				// Simulate a change between GET and PUT, after the client read this ETag.
				f.revisions[path]++
				f.conflict = false
			}
			var put fakeInstancePut
			if f.checkETag(w, r) && f.decode(w, r, &put) {
				if put.Restore != "" || put.DiskOnly {
					f.badRequest(w, r, "snapshot restore is not a reconcile operation")
					return
				}
				f.async(w, func() {
					v.fakeInstancePut = put
					f.revisions[path]++
				})
			}
			return
		}
	}
	if name, ok := itemName(path, volumePath); ok && f.volumes[name] != nil && r.URL.RawQuery == "" {
		v := f.volumes[name]
		switch r.Method {
		case http.MethodGet:
			w.Header().Set("ETag", f.etag(path))
			f.sync(w, v)
			return
		case http.MethodPut:
			var put fakeVolumePut
			if f.checkETag(w, r) && f.decode(w, r, &put) {
				v.fakeVolumePut = put
				f.revisions[path]++
				f.sync(w, nil)
			}
			return
		}
	}
	f.badRequest(w, r, "unexpected API request")
}

func itemName(path, collection string) (string, bool) {
	name, found := strings.CutPrefix(path, collection+"/")
	return name, found && name != "" && !strings.Contains(name, "/")
}

func (f *fakeIncus) response(w http.ResponseWriter, code int, body map[string]any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(code)
	if err := json.NewEncoder(w).Encode(body); err != nil {
		f.t.Errorf("write fake Incus response: %v", err)
	}
}

func (f *fakeIncus) sync(w http.ResponseWriter, metadata any) {
	f.response(w, http.StatusOK, map[string]any{"type": "sync", "status": "Success", "status_code": 200, "metadata": metadata})
}

func (f *fakeIncus) async(w http.ResponseWriter, complete func()) {
	f.sequence++
	id := fmt.Sprintf("00000000-0000-4000-8000-%012x", f.sequence)
	f.pending[id] = complete
	f.response(w, http.StatusAccepted, map[string]any{
		"type": "async", "status": "Operation created", "status_code": 100, "operation": operationDir + id,
	})
}

func (f *fakeIncus) apiError(w http.ResponseWriter, code int, message string) {
	f.response(w, code, map[string]any{"type": "error", "error_code": code, "error": message})
}

func (f *fakeIncus) badRequest(w http.ResponseWriter, r *http.Request, message string) {
	f.t.Errorf("%s %s: %s", r.Method, r.URL, message)
	f.apiError(w, http.StatusBadRequest, message)
}

func (f *fakeIncus) decode(w http.ResponseWriter, r *http.Request, dst any) bool {
	if err := json.NewDecoder(r.Body).Decode(dst); err != nil {
		f.badRequest(w, r, err.Error())
		return false
	}
	return true
}

func (f *fakeIncus) etag(path string) string {
	return strconv.Quote(path + "#" + strconv.Itoa(f.revisions[path]))
}

func (f *fakeIncus) checkETag(w http.ResponseWriter, r *http.Request) bool {
	if r.Header.Get("If-Match") == f.etag(r.URL.Path) {
		return true
	}
	if r.Header.Get("If-Match") == "" {
		f.t.Errorf("%s %s omitted If-Match", r.Method, r.URL)
	}
	f.apiError(w, http.StatusPreconditionFailed, "ETag changed")
	return false
}

type testSpec map[string]map[string]any

func vmSpec(mac string) map[string]any {
	return map[string]any{
		"type": "vm", "cpu": 2, "memory": "10GiB", "mac": mac, "bridge": "br0", "profiles": []string{"default"},
		"autostart": map[string]any{"enable": true, "priority": 70, "delay": 0},
		"disks": map[string]map[string]any{
			"root": {
				"size": "100GiB", "pool": "tank", "bootPriority": 10,
				"ioLimits": map[string]any{
					"readMib": 150, "readIops": 1500, "readBurstMib": 200, "readBurstIops": 2000,
					"writeMib": 40, "writeIops": 400, "writeBurstMib": 80, "writeBurstIops": 800,
				},
			},
		},
	}
}

func luciusSpec() testSpec {
	return testSpec{"lucius": vmSpec("02:00:00:00:00:01")}
}

func (s testSpec) disk(name string) map[string]any {
	return s["lucius"]["disks"].(map[string]map[string]any)[name]
}

func (s testSpec) addVolume(device, size string) {
	s["lucius"]["disks"].(map[string]map[string]any)[device] = map[string]any{
		"size": size, "pool": "tank", "volume": "lucius-" + device, "zfsReserveSpace": true, "zfsBlocksize": "16KiB",
	}
}

type reconcileFixture struct {
	t       *testing.T
	incus   *fakeIncus
	spec    string
	metrics string
	args    []string
}

func newReconcileFixture(t *testing.T) *reconcileFixture {
	t.Helper()
	// Use a short socket pathname regardless of TMPDIR and the subtest name.
	dir, err := os.MkdirTemp("/tmp", "incus-test-")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		if err := os.RemoveAll(dir); err != nil {
			t.Error(err)
		}
	})
	socket := filepath.Join(dir, "unix.socket")
	listener, err := net.Listen("unix", socket)
	if err != nil {
		t.Fatal(err)
	}
	fake := &fakeIncus{
		t: t, instances: make(map[string]*fakeInstance), volumes: make(map[string]*fakeVolume),
		revisions: make(map[string]int), pending: make(map[string]func()),
	}
	server := &httptest.Server{Listener: listener, Config: &http.Server{Handler: fake}}
	server.Start()
	t.Cleanup(server.Close)
	spec, metrics := filepath.Join(dir, "spec.json"), filepath.Join(dir, "metrics.prom")
	return &reconcileFixture{
		t: t, incus: fake, spec: spec, metrics: metrics,
		args: []string{"-spec", spec, "-socket", socket, "-lock", filepath.Join(dir, "lock"), "-metrics-file", metrics},
	}
}

func (f *reconcileFixture) state(inspect func(*fakeIncus)) {
	f.incus.mu.Lock()
	defer f.incus.mu.Unlock()
	inspect(f.incus)
}

func (f *reconcileFixture) invoke(spec testSpec, wantExit, wantWaits int, wantWrites []string, extraArgs ...string) testMetrics {
	f.t.Helper()
	body, err := json.Marshal(map[string]any{"instances": spec})
	if err != nil {
		f.t.Fatal(err)
	}
	if err := os.WriteFile(f.spec, body, 0600); err != nil {
		f.t.Fatal(err)
	}
	before := time.Now().Unix()
	gotExit := run(append(slices.Clone(f.args), extraArgs...))
	after := time.Now().Unix()
	f.state(func(s *fakeIncus) {
		if s.first != "GET /1.0" {
			f.t.Errorf("first request = %q, want GET /1.0", s.first)
		}
		slices.Sort(s.writes)
		want := slices.Clone(wantWrites)
		slices.Sort(want)
		if !slices.Equal(s.writes, want) {
			f.t.Fatalf("run exit = %d; mutating requests = %q, want %q", gotExit, s.writes, want)
		}
		if s.waits != wantWaits || len(s.pending) != 0 {
			f.t.Fatalf("operation waits = %d, want %d; pending operations = %d, want 0", s.waits, wantWaits, len(s.pending))
		}
		s.first, s.writes, s.waits = "", nil, 0
	})
	if gotExit != wantExit {
		f.t.Fatalf("run exit = %d, want %d", gotExit, wantExit)
	}
	if slices.Contains(extraArgs, "-dry-run") {
		return nil
	}
	m := f.readMetrics()
	m.require(f.t, metricPrefix+"last_exit_status", strconv.Itoa(wantExit))
	m.requireTimestamp(f.t, metricPrefix+"last_run_timestamp_seconds", before, after)
	if wantExit == 0 {
		m.requireTimestamp(f.t, lastSuccess, before, after)
	}
	return m
}

func (f *reconcileFixture) seedPriorSuccess() {
	f.t.Helper()
	if err := os.WriteFile(f.metrics, []byte(priorSuccessSample), 0600); err != nil {
		f.t.Fatal(err)
	}
}

type testMetrics map[string]string

func (f *reconcileFixture) readMetrics() testMetrics {
	f.t.Helper()
	body, err := os.ReadFile(f.metrics)
	if err != nil {
		f.t.Fatal(err)
	}
	metrics := testMetrics{}
	for _, line := range strings.Split(string(body), "\n") {
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		key, value, ok := strings.Cut(line, " ")
		if !ok {
			f.t.Fatalf("malformed metric sample: %q", line)
		}
		if _, duplicate := metrics[key]; duplicate {
			f.t.Fatalf("duplicate metric sample: %q", key)
		}
		metrics[key] = value
	}
	return metrics
}

func (m testMetrics) require(t *testing.T, key, want string) {
	t.Helper()
	if got := m[key]; got != want {
		t.Errorf("metric %s = %q, want %q", key, got, want)
	}
}

func (m testMetrics) requireTimestamp(t *testing.T, key string, earliest, latest int64) {
	t.Helper()
	ts, err := strconv.ParseInt(m[key], 10, 64)
	if err != nil || ts < earliest || ts > latest {
		t.Errorf("timestamp %s = %q, want Unix seconds in [%d, %d]", key, m[key], earliest, latest)
	}
}

func (m testMetrics) requireDrift(t *testing.T, want map[string][]string) {
	t.Helper()
	drift := testMetrics{}
	for name, categories := range want {
		for _, category := range categories {
			drift[fmt.Sprintf(metricPrefix+"drift_info{instance=%q,category=%q}", name, category)] = "1"
		}
	}
	for key, value := range drift {
		m.require(t, key, value)
	}
	for key := range m {
		if strings.HasPrefix(key, metricPrefix+"drift_info{") && drift[key] == "" {
			t.Errorf("unexpected drift series: %s %s", key, m[key])
		}
	}
}

func (m testMetrics) requireDrifted(t *testing.T, name string, value int) {
	t.Helper()
	m.require(t, fmt.Sprintf(metricPrefix+"instance_drifted{instance=%q}", name), strconv.Itoa(value))
}

func TestRejectNonUnixSocketPath(t *testing.T) {
	for _, socket := range []string{"https://127.0.0.1:8443", "relative/unix.socket", ""} {
		if _, err := newClient(socket); err == nil {
			t.Errorf("accepted non-absolute Unix socket path %q", socket)
		}
	}
}

func TestParseIECBytesAndFormatDiskLimits(t *testing.T) {
	for _, tt := range []struct {
		size string
		want int64
	}{
		{"350GiB", 350 << 30}, {"60GiB", 60 << 30}, {"512MiB", 512 << 20},
		{"2GB", 2_000_000_000}, {"2097152", 2 << 20},
	} {
		if got, err := parseSize(tt.size); err != nil || got != tt.want {
			t.Errorf("parseSize(%q) = %d, %v; want %d bytes", tt.size, got, err, tt.want)
		}
	}
	for _, size := range []string{"", "-1GiB", "2GiX", "9223372036854775808", "9223372036854775807GiB"} {
		if _, err := parseSize(size); err == nil {
			t.Errorf("parseSize accepted invalid or overflowing size %q", size)
		}
	}
	for _, tt := range []struct {
		mib, iops uint64
		want      string
	}{
		{150, 1500, "150MiB,1500iops"}, {40, 400, "40MiB,400iops"}, {80, 800, "80MiB,800iops"},
		{40, 0, "40MiB"}, {0, 400, "400iops"}, {0, 0, ""},
	} {
		if got := formatDiskLimit(tt.mib, tt.iops); got != tt.want {
			t.Errorf("formatDiskLimit(%d, %d) = %q, want %q", tt.mib, tt.iops, got, tt.want)
		}
	}
}

func TestCreateFreshFleet(t *testing.T) {
	f := newReconcileFixture(t)
	s := luciusSpec()
	s["mars"] = vmSpec("02:00:00:00:00:AB")
	s["ryza"] = vmSpec("02:00:00:00:00:03")
	s["stygies"] = vmSpec("02:00:00:00:00:04")
	s.addVolume("vmdata", "60GiB")
	s.addVolume("vldata", "40GiB")
	m := f.invoke(s, 0, 4, []string{
		"POST " + instancesAPI, "POST " + instancesAPI, "POST " + instancesAPI, "POST " + instancesAPI,
		"POST " + volumePath, "POST " + volumePath,
	})
	m.requireDrift(t, nil)
	m.require(t, metricPrefix+"managed_instances", "4")
	m.require(t, metricPrefix+"unmanaged_instances", "0")
	m.require(t, metricPrefix+`pool_total_bytes{pool="tank"}`, "9876543210")
	m.require(t, metricPrefix+`pool_used_bytes{pool="tank"}`, "1234567890")
	f.state(func(state *fakeIncus) {
		for name, spec := range s {
			v := state.instances[name]
			if v == nil || v.Type != "virtual-machine" || v.Config["user.managed-by"] != "nix" || v.Status != "Stopped" {
				t.Fatalf("instance %s not created as a stopped, managed VM: %+v", name, v)
			}
			if eth := v.Devices["eth0"]; eth["hwaddr"] != strings.ToLower(spec["mac"].(string)) || eth["parent"] != "br0" || eth["nictype"] != "bridged" {
				t.Errorf("instance %s has wrong eth0: %v", name, eth)
			}
			root := v.Devices["root"]
			if root["path"] != "/" || root["pool"] != "tank" || root["size"] != "100GiB" || root["limits.write"] != "40MiB,400iops" || root["limits.write.burst"] != "80MiB,800iops" || root["limits.read"] != "150MiB,1500iops" {
				t.Errorf("instance %s has wrong root device: %v", name, root)
			}
		}
		for dev, size := range map[string]string{"vmdata": "60GiB", "vldata": "40GiB"} {
			name := "lucius-" + dev
			v := state.volumes[name]
			if v == nil || v.ContentType != "block" || v.Config["size"] != size || v.Config["user.managed-by"] != "nix" || v.Config["zfs.reserve_space"] != "true" || v.Config["zfs.blocksize"] != "16KiB" {
				t.Errorf("wrong custom volume %s: %+v", name, v)
			}
			d := state.instances["lucius"].Devices[dev]
			if _, hasPath := d["path"]; hasPath || d["pool"] != "tank" || d["source"] != name || d["type"] != "disk" {
				t.Errorf("wrong attachment for %s: %v", name, d)
			}
		}
	})
	m = f.invoke(s, 0, 0, nil)
	m.requireDrift(t, nil)
	for name := range s {
		m.requireDrifted(t, name, 0)
	}
}

func TestExtraNICIsCreatedAndLaterChangesAreReportOnly(t *testing.T) {
	f, s := newReconcileFixture(t), luciusSpec()
	s["lucius"]["extraNics"] = map[string]any{
		"eth1": map[string]string{"mac": "02:00:00:00:AB:13", "bridge": "br0"},
	}
	f.invoke(s, 0, 1, []string{"POST " + instancesAPI}).requireDrift(t, nil)
	f.state(func(state *fakeIncus) {
		dev := state.instances["lucius"].Devices["eth1"]
		if dev["type"] != "nic" || dev["nictype"] != "bridged" || dev["parent"] != "br0" || dev["hwaddr"] != "02:00:00:00:ab:13" {
			t.Fatalf("wrong storage NIC: %v", dev)
		}
	})
	f.invoke(s, 0, 0, nil).requireDrift(t, nil)
	f.state(func(state *fakeIncus) {
		delete(state.instances["lucius"].Devices, "eth1")
	})
	f.invoke(s, 0, 0, nil).requireDrift(t, map[string][]string{"lucius": {"mac"}})
}

func TestUpdateOnlyCpuMemoryAndIOLimitsWhenStopped(t *testing.T) {
	f, s := newReconcileFixture(t), luciusSpec()
	f.invoke(s, 0, 1, []string{"POST " + instancesAPI})
	var expected fakeInstancePut
	f.state(func(state *fakeIncus) {
		v := state.instances["lucius"]
		v.Architecture = "x86_64"
		v.Description = "operator description"
		v.Ephemeral = true
		v.Stateful = true
		v.Profiles = []string{"default", "operator"}
		v.Config["boot.autostart.priority"] = "15"
		v.Config["volatile.uuid"] = "bf59da2a-c141-45c1-bcde-9865d98ca90d"
		v.Config["image.os"] = "NixOS"
		v.Devices["eth0"]["hwaddr"] = "02:00:00:ff:ff:01"
		v.Devices["root"]["io.cache"] = "none"
		// JSON round-trip copies maps so an unexpected change cannot update the expectation.
		body, err := json.Marshal(v.fakeInstancePut)
		if err != nil {
			t.Fatal(err)
		}
		if err := json.Unmarshal(body, &expected); err != nil {
			t.Fatal(err)
		}
	})
	s["lucius"]["cpu"], s["lucius"]["memory"] = 4, "12GiB"
	s.disk("root")["ioLimits"] = map[string]any{"writeMib": 55, "writeIops": 500}
	expected.Config["limits.cpu"], expected.Config["limits.memory"] = "4", "12GiB"
	root := expected.Devices["root"]
	root["limits.write"] = "55MiB,500iops"
	for _, key := range []string{"limits.write.burst", "limits.read", "limits.read.burst"} {
		delete(root, key)
	}
	m := f.invoke(s, 0, 1, []string{"PUT " + instancesAPI + "/lucius"})
	m.requireDrift(t, map[string][]string{"lucius": {"boot", "mac", "config", "devices"}})
	m.requireDrifted(t, "lucius", 1)
	f.state(func(state *fakeIncus) {
		if got := state.instances["lucius"].fakeInstancePut; !reflect.DeepEqual(got, expected) {
			t.Errorf("instance writable fields after PUT:\n got %+v\nwant %+v", got, expected)
		}
	})
	f.invoke(s, 0, 0, nil)
}

// running marks lucius as a running VM in the given QEMU run.
func running(f *reconcileFixture, pid int64, startedAt string) {
	f.state(func(state *fakeIncus) {
		v := state.instances["lucius"]
		v.Status, v.PID, v.StartedAt = "Running", pid, startedAt
	})
}

func requireLimits(t *testing.T, f *reconcileFixture, cpu, memory, pendingRun string) {
	t.Helper()
	f.state(func(state *fakeIncus) {
		cfg := state.instances["lucius"].Config
		if cfg["limits.cpu"] != cpu || cfg["limits.memory"] != memory || cfg[pendingRunKey] != pendingRun {
			t.Errorf("limits = cpu %q, memory %q, pending run %q; want %q, %q, %q",
				cfg["limits.cpu"], cfg["limits.memory"], cfg[pendingRunKey], cpu, memory, pendingRun)
		}
	})
}

func TestRunningVMGetsIncreasesForItsNextRestart(t *testing.T) {
	f, s := newReconcileFixture(t), luciusSpec()
	f.invoke(s, 0, 1, []string{"POST " + instancesAPI})
	running(f, 100, "2026-12-19T16:00:00Z")
	s["lucius"]["cpu"], s["lucius"]["memory"] = 4, "12GiB"
	s.disk("root")["ioLimits"] = map[string]any{"writeMib": 55, "writeIops": 500}
	s.disk("root")["size"] = "120GiB"
	m := f.invoke(s, 0, 1, []string{"PUT " + instancesAPI + "/lucius"})
	m.requireDrift(t, map[string][]string{"lucius": {"cpu_memory_pending_restart"}})
	m.requireDrifted(t, "lucius", 1)
	requireLimits(t, f, "4", "12GiB", "2026-12-19T16:00:00Z pid 100")
	f.state(func(state *fakeIncus) {
		if root := state.instances["lucius"].Devices["root"]; root["limits.write"] != "55MiB,500iops" || root["size"] != "120GiB" {
			t.Errorf("running VM disk changes not applied: %v", root)
		}
	})

	// The same QEMU run hasn't picked the limits up yet.
	f.invoke(s, 0, 0, nil).requireDrift(t, map[string][]string{"lucius": {"cpu_memory_pending_restart"}})

	// A reboot from inside the guest starts a new QEMU run.
	running(f, 200, "2026-12-19T16:30:00Z")
	m = f.invoke(s, 0, 1, []string{"PUT " + instancesAPI + "/lucius"})
	m.requireDrift(t, nil)
	m.requireDrifted(t, "lucius", 0)
	requireLimits(t, f, "4", "12GiB", "")
	f.invoke(s, 0, 0, nil).requireDrift(t, nil)
}

func TestStopEndsPendingRestart(t *testing.T) {
	f, s := newReconcileFixture(t), luciusSpec()
	f.invoke(s, 0, 1, []string{"POST " + instancesAPI})
	running(f, 100, "2026-12-19T16:00:00Z")
	s["lucius"]["cpu"] = 4
	f.invoke(s, 0, 1, []string{"PUT " + instancesAPI + "/lucius"}).
		requireDrift(t, map[string][]string{"lucius": {"cpu_memory_pending_restart"}})
	f.state(func(state *fakeIncus) { state.instances["lucius"].Status = "Stopped" })
	f.invoke(s, 0, 1, []string{"PUT " + instancesAPI + "/lucius"}).requireDrift(t, nil)
	requireLimits(t, f, "4", "10GiB", "")
}

func TestRunningVMDefersDecreasesUntilStopped(t *testing.T) {
	f, s := newReconcileFixture(t), luciusSpec()
	f.invoke(s, 0, 1, []string{"POST " + instancesAPI})
	running(f, 100, "2026-12-19T16:00:00Z")
	// One increase and one decrease: only the increase is written while running.
	s["lucius"]["cpu"], s["lucius"]["memory"] = 4, "8GiB"
	m := f.invoke(s, 0, 1, []string{"PUT " + instancesAPI + "/lucius"})
	m.requireDrift(t, map[string][]string{"lucius": {"cpu_memory_pending_restart", "cpu_memory_pending_stop"}})
	requireLimits(t, f, "4", "10GiB", "2026-12-19T16:00:00Z pid 100")

	s["lucius"]["cpu"] = 1
	f.invoke(s, 0, 0, nil).
		requireDrift(t, map[string][]string{"lucius": {"cpu_memory_pending_restart", "cpu_memory_pending_stop"}})
	requireLimits(t, f, "4", "10GiB", "2026-12-19T16:00:00Z pid 100")

	f.state(func(state *fakeIncus) { state.instances["lucius"].Status = "Stopped" })
	m = f.invoke(s, 0, 1, []string{"PUT " + instancesAPI + "/lucius"})
	m.requireDrift(t, nil)
	m.requireDrifted(t, "lucius", 0)
	requireLimits(t, f, "1", "8GiB", "")
}

func TestRunningVMWithoutKnownRunDefersLimits(t *testing.T) {
	f, s := newReconcileFixture(t), luciusSpec()
	f.invoke(s, 0, 1, []string{"POST " + instancesAPI})
	running(f, 0, "")
	s["lucius"]["cpu"] = 4
	f.invoke(s, 0, 0, nil).requireDrift(t, map[string][]string{"lucius": {"cpu_memory_pending_stop"}})
	requireLimits(t, f, "2", "10GiB", "")

	// A marker from an earlier run stays until the current run is known.
	f.state(func(state *fakeIncus) { state.instances["lucius"].Config[pendingRunKey] = "earlier pid 7" })
	f.invoke(s, 0, 0, nil).
		requireDrift(t, map[string][]string{"lucius": {"cpu_memory_pending_restart", "cpu_memory_pending_stop"}})
	requireLimits(t, f, "2", "10GiB", "earlier pid 7")
}

func TestIncreases(t *testing.T) {
	for _, tt := range []struct {
		key, current, want string
		up                 bool
	}{
		{"limits.cpu", "2", "4", true},
		{"limits.cpu", "4", "2", false},
		{"limits.cpu", "2", "2", false},
		{"limits.cpu", "0-1", "4", false},
		{"limits.cpu", "", "4", false},
		{"limits.memory", "6000MiB", "8192MiB", true},
		{"limits.memory", "8GiB", "8192MiB", false},
		{"limits.memory", "10GiB", "8GiB", false},
		{"limits.memory", "50%", "8GiB", false},
	} {
		if got := increases(tt.key, tt.current, tt.want); got != tt.up {
			t.Errorf("increases(%q, %q, %q) = %v, want %v", tt.key, tt.current, tt.want, got, tt.up)
		}
	}
}

func TestReportOnlyDriftNeverMutates(t *testing.T) {
	for _, tt := range []struct {
		name, category string
		drift          func(*fakeInstance)
	}{
		{"type", "type", func(v *fakeInstance) { v.Type = "container" }},
		{"hwaddr", "mac", func(v *fakeInstance) { v.Devices["eth0"]["hwaddr"] = "02:00:00:ff:ff:01" }},
		{"bridge", "mac", func(v *fakeInstance) { v.Devices["eth0"]["parent"] = "br1" }},
		{"autostart", "boot", func(v *fakeInstance) { v.Config["boot.autostart.priority"] = "3" }},
		{"secureboot", "boot", func(v *fakeInstance) { v.Config["security.secureboot"] = "true" }},
		{"watchdog", "devices", func(v *fakeInstance) { v.Config["raw.qemu.conf"] = "operator QEMU config" }},
		{"extra_disk", "devices", func(v *fakeInstance) { v.Devices["operator"] = map[string]string{"type": "disk"} }},
		{"extra_profile_device", "devices", func(v *fakeInstance) {
			v.ExpandedDevices = map[string]map[string]string{"operator": {"type": "nic"}}
		}},
		{"missing_disk", "devices", func(v *fakeInstance) { delete(v.Devices, "vmdata") }},
	} {
		t.Run(tt.name, func(t *testing.T) {
			f, s := newReconcileFixture(t), luciusSpec()
			s.addVolume("vmdata", "60GiB")
			f.invoke(s, 0, 1, []string{"POST " + instancesAPI, "POST " + volumePath})
			f.state(func(state *fakeIncus) { tt.drift(state.instances["lucius"]) })
			m := f.invoke(s, 0, 0, nil)
			m.requireDrift(t, map[string][]string{"lucius": {tt.category}})
			m.requireDrifted(t, "lucius", 1)
		})
	}
}

func TestBurstDurationDoesNotBlockOtherChanges(t *testing.T) {
	f, s := newReconcileFixture(t), luciusSpec()
	f.invoke(s, 0, 1, []string{"POST " + instancesAPI})
	f.state(func(state *fakeIncus) {
		state.instances["lucius"].Devices["root"]["limits.write.burst.length"] = "2s"
	})
	s.disk("root")["ioLimits"] = nil
	s["lucius"]["cpu"] = 4
	m := f.invoke(s, 0, 1, []string{"PUT " + instancesAPI + "/lucius"})
	m.requireDrift(t, map[string][]string{"lucius": {"devices"}})
	f.state(func(state *fakeIncus) {
		v := state.instances["lucius"]
		root := v.Devices["root"]
		if v.Config["limits.cpu"] != "4" || root["limits.write.burst"] != "80MiB,800iops" || root["limits.write.burst.length"] != "2s" {
			t.Errorf("CPU update did not preserve the operator's burst: config=%v root=%v", v.Config, root)
		}
	})
	f.invoke(s, 0, 0, nil)
}

func TestGrowDiskOnlyAndNeverShrink(t *testing.T) {
	f, s := newReconcileFixture(t), luciusSpec()
	s.addVolume("vmdata", "60GiB")
	f.invoke(s, 0, 1, []string{"POST " + instancesAPI, "POST " + volumePath})
	f.state(func(state *fakeIncus) {
		v := state.volumes["lucius-vmdata"]
		v.Description = "preserve data disk description"
		v.Config["user.note"] = "preserve data disk metadata"
	})
	assertSizes := func() {
		f.state(func(state *fakeIncus) {
			if size := state.instances["lucius"].Devices["root"]["size"]; size != "120GiB" {
				t.Errorf("root size = %q, want 120GiB", size)
			}
			want := fakeVolumePut{Config: map[string]string{
				"size": "80GiB", "user.managed-by": "nix", "user.note": "preserve data disk metadata",
				"zfs.reserve_space": "true", "zfs.blocksize": "16KiB",
			}, Description: "preserve data disk description"}
			if got := state.volumes["lucius-vmdata"].fakeVolumePut; !reflect.DeepEqual(got, want) {
				t.Errorf("volume writable fields = %+v, want %+v", got, want)
			}
		})
	}
	s.disk("root")["size"], s.disk("vmdata")["size"] = "120GiB", "80GiB"
	m := f.invoke(s, 0, 1, []string{"PUT " + instancesAPI + "/lucius", "PUT " + volumePath + "/lucius-vmdata"})
	m.requireDrift(t, nil)
	m.requireDrifted(t, "lucius", 0)
	assertSizes()
	// Different size syntax for the same byte count is not a resize.
	s.disk("root")["size"], s.disk("vmdata")["size"] = "122880MiB", "81920MiB"
	f.invoke(s, 0, 0, nil).requireDrift(t, nil)
	for _, disk := range []string{"root", "vmdata"} {
		previous := s.disk(disk)["size"]
		s.disk(disk)["size"] = "1GiB"
		m = f.invoke(s, 0, 0, nil)
		m.requireDrift(t, map[string][]string{"lucius": {"disk_shrink"}})
		m.requireDrifted(t, "lucius", 1)
		assertSizes()
		s.disk(disk)["size"] = previous
	}
}

func TestUnsafeVolumeAttachmentIsNotGrown(t *testing.T) {
	for _, tt := range []struct {
		name    string
		makeBad func(*fakeInstance, *fakeVolume)
	}{
		{"unmanaged", func(_ *fakeInstance, v *fakeVolume) { delete(v.Config, "user.managed-by") }},
		{"different_source", func(i *fakeInstance, _ *fakeVolume) { i.Devices["vmdata"]["source"] = "foreign" }},
		{"shared", func(_ *fakeInstance, v *fakeVolume) { v.UsedBy = append(v.UsedBy, instancesAPI+"/other") }},
		{"unknown_size", func(_ *fakeInstance, v *fakeVolume) { delete(v.Config, "size") }},
		{"filesystem", func(_ *fakeInstance, v *fakeVolume) { v.ContentType = "filesystem" }},
	} {
		t.Run(tt.name, func(t *testing.T) {
			f, s := newReconcileFixture(t), luciusSpec()
			s.addVolume("vmdata", "60GiB")
			f.invoke(s, 0, 1, []string{"POST " + instancesAPI, "POST " + volumePath})
			f.state(func(state *fakeIncus) { tt.makeBad(state.instances["lucius"], state.volumes["lucius-vmdata"]) })
			s.disk("vmdata")["size"] = "80GiB"
			m := f.invoke(s, 0, 0, nil)
			m.requireDrift(t, map[string][]string{"lucius": {"devices"}})
			m.requireDrifted(t, "lucius", 1)
		})
	}
}

func TestReusePreservedVolumeOnlyWhenSafe(t *testing.T) {
	for _, tt := range []struct {
		name, owner, size, drift string
	}{
		{name: "grow", owner: "nix", size: "60GiB"},
		{name: "shrink", owner: "nix", size: "100GiB", drift: "disk_shrink"},
		{name: "foreign", owner: "operator", size: "60GiB", drift: "devices"},
	} {
		t.Run(tt.name, func(t *testing.T) {
			f, s := newReconcileFixture(t), luciusSpec()
			s.addVolume("vldata", "40GiB")
			s.addVolume("vmdata", "80GiB")
			f.state(func(state *fakeIncus) {
				state.volumes["lucius-vmdata"] = &fakeVolume{
					Name: "lucius-vmdata", Type: "custom", ContentType: "block",
					fakeVolumePut: fakeVolumePut{Config: map[string]string{
						"size": tt.size, "user.managed-by": tt.owner, "zfs.reserve_space": "true", "zfs.blocksize": "16KiB",
					}},
				}
			})
			if tt.drift != "" {
				// Reject the instance before creating its other (missing) disk.
				m := f.invoke(s, 0, 0, nil)
				m.requireDrift(t, map[string][]string{"lucius": {tt.drift}})
				m.requireDrifted(t, "lucius", 1)
				return
			}
			m := f.invoke(s, 0, 1, []string{"PUT " + volumePath + "/lucius-vmdata", "POST " + volumePath, "POST " + instancesAPI})
			m.requireDrift(t, nil)
			f.state(func(state *fakeIncus) {
				if size := state.volumes["lucius-vmdata"].Config["size"]; size != "80GiB" {
					t.Errorf("reused volume size = %q, want 80GiB", size)
				}
			})
			f.invoke(s, 0, 0, nil).requireDrift(t, nil)
		})
	}
}

func TestUnmanagedIsolationAndUndeclaredManagedDrift(t *testing.T) {
	f, s := newReconcileFixture(t), luciusSpec()
	f.invoke(s, 0, 1, []string{"POST " + instancesAPI})
	f.state(func(state *fakeIncus) { state.instances["scratch"] = &fakeInstance{Name: "scratch", Status: "Running"} })
	m := f.invoke(s, 0, 0, nil)
	m.require(t, metricPrefix+"unmanaged_instances", "1")
	m.requireDrift(t, nil)
	f.state(func(state *fakeIncus) {
		state.instances["mars"] = &fakeInstance{Name: "mars", Status: "Stopped"}
		state.instances["old-vm"] = &fakeInstance{Name: "old-vm", Status: "Running", fakeInstancePut: fakeInstancePut{Config: map[string]string{"user.managed-by": "nix"}}}
	})
	s["mars"] = vmSpec("02:00:00:00:00:02")
	m = f.invoke(s, 0, 0, nil)
	m.require(t, metricPrefix+"unmanaged_instances", "2")
	m.requireDrift(t, map[string][]string{"mars": {"unmanaged_collision"}, "old-vm": {"undeclared_instance"}})
	m.requireDrifted(t, "mars", 1)
	m.requireDrifted(t, "lucius", 0)
}

func TestETagConflict412(t *testing.T) {
	f, s := newReconcileFixture(t), luciusSpec()
	f.invoke(s, 0, 1, []string{"POST " + instancesAPI})
	f.seedPriorSuccess()
	f.state(func(state *fakeIncus) { state.conflict = true })
	s["lucius"]["cpu"] = 4
	f.invoke(s, 1, 0, []string{"PUT " + instancesAPI + "/lucius"}).require(t, lastSuccess, "1234567890")
	// A subsequent run must re-read state and use the fresh ETag.
	f.invoke(s, 0, 1, []string{"PUT " + instancesAPI + "/lucius"}).requireDrift(t, nil)
}

func TestAsyncOperationFailure(t *testing.T) {
	f, s := newReconcileFixture(t), luciusSpec()
	f.seedPriorSuccess()
	f.state(func(state *fakeIncus) { state.failAsync = true })
	f.invoke(s, 1, 1, []string{"POST " + instancesAPI}).require(t, lastSuccess, "1234567890")
}

func TestDryRunDoesNotMutate(t *testing.T) {
	f, s := newReconcileFixture(t), luciusSpec()
	s.addVolume("vmdata", "60GiB")
	f.invoke(s, 0, 1, []string{"POST " + instancesAPI, "POST " + volumePath})
	f.seedPriorSuccess()
	s["lucius"]["cpu"] = 4
	s.disk("vmdata")["size"] = "80GiB"
	s["mars"] = vmSpec("02:00:00:00:00:02")
	f.invoke(s, 0, 0, nil, "-dry-run")
	body, err := os.ReadFile(f.metrics)
	if err != nil {
		t.Fatal(err)
	}
	if string(body) != priorSuccessSample {
		t.Errorf("dry-run changed metrics: got %q, want %q", body, priorSuccessSample)
	}
}
