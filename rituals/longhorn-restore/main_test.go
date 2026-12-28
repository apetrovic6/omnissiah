package main

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"
)

type recordedCall struct {
	args  []string
	stdin string
}

type fakeKubectl struct {
	mu      sync.Mutex
	calls   []recordedCall
	handler func(stdin string, args ...string) (string, error)
}

func (f *fakeKubectl) run(_ context.Context, stdin string, args ...string) (string, error) {
	f.mu.Lock()
	cp := append([]string(nil), args...)
	f.calls = append(f.calls, recordedCall{args: cp, stdin: stdin})
	h := f.handler
	f.mu.Unlock()
	if h != nil {
		return h(stdin, args...)
	}
	return "", nil
}

func (f *fakeKubectl) mutatingCalls() []recordedCall {
	f.mu.Lock()
	defer f.mu.Unlock()
	var out []recordedCall
	for _, c := range f.calls {
		for _, a := range c.args {
			if a == "create" || a == "apply" || a == "patch" || a == "delete" {
				out = append(out, c)
				break
			}
		}
	}
	return out
}

func mkKubeStatusLabel(ns, pvc, pv string) map[string]string {
	b, _ := json.Marshal(kubernetesStatus{Namespace: ns, PVCName: pvc, PVName: pv, PVStatus: "Bound"})
	return map[string]string{"KubernetesStatus": string(b)}
}

func mkBackupPair(bvName, bkName, ns, pvc, pv, sc, sizeBytes, createdAt string) (backupVolume, backup) {
	var bv backupVolume
	bv.Metadata.Name = bvName
	bv.Spec.BackupTargetName = "default"
	bv.Spec.VolumeName = pv
	bv.Status.LastBackupName = bkName
	bv.Status.LastBackupAt = createdAt
	bv.Status.Size = sizeBytes
	bv.Status.StorageClassName = sc
	bv.Status.Labels = mkKubeStatusLabel(ns, pvc, pv)

	var bk backup
	bk.Metadata.Name = bkName
	bk.Status.State = "Completed"
	bk.Status.URL = fmt.Sprintf("nfs://192.168.1.61:/volume1/longhorn_backup?backup=%s&volume=%s", bkName, pv)
	bk.Status.VolumeSize = sizeBytes
	bk.Status.VolumeName = pv
	bk.Status.BackupTargetName = "default"
	bk.Status.BackupCreatedAt = createdAt
	bk.Status.Labels = mkKubeStatusLabel(ns, pvc, pv)
	return bv, bk
}

func baseClusterState() clusterState {
	st := clusterState{
		existingVolumes: map[string]bool{},
		existingPVs:     map[string]bool{},
		existingPVCs:    map[string]bool{},
		existingNS:      map[string]bool{"forgejo": true, "yarr": true},
		storageClasses: map[string]storageClass{
			"longhorn": {
				ReclaimPolicy: "Retain",
				Parameters: map[string]string{
					"numberOfReplicas":          "2",
					"staleReplicaTimeout":       "30",
					"dataLocality":              "disabled",
					"fsType":                    "ext4",
					"dataEngine":                "v1",
					"disableRevisionCounter":    "true",
					"unmapMarkSnapChainRemoved": "ignored",
				},
			},
			"longhorn-rec-1": {
				ReclaimPolicy: "Delete",
				Parameters: map[string]string{
					"numberOfReplicas":    "1",
					"staleReplicaTimeout": "2880",
					"fsType":              "ext4",
				},
			},
		},
	}
	st.target.Metadata.Name = "default"
	st.target.Spec.BackupTargetURL = "nfs://192.168.1.61:/volume1/longhorn_backup"
	st.target.Status.Available = true
	return st
}

func defaultOpts(manifests map[string]manifestPVC) options {
	return options{
		contextName:      "default",
		backupTarget:     "default",
		skipStorageClass: map[string]bool{"longhorn-cnpg-strict-local": true},
		manifestPVCs:     manifests,
		concurrency:      2,
		waitTimeout:      5 * time.Second,
		pollInterval:     time.Millisecond,
	}
}

func readOnlyClusterHandler(st clusterState) func(stdin string, args ...string) (string, error) {
	return func(_ string, args ...string) (string, error) {
		joined := strings.Join(args, " ")
		switch {
		case strings.Contains(joined, "get backuptargets.longhorn.io"):
			b, _ := json.Marshal(st.target)
			return string(b), nil
		case strings.Contains(joined, "get backupvolumes.longhorn.io"):
			b, _ := json.Marshal(backupVolumeList{Items: st.backupVolumes})
			return string(b), nil
		case strings.Contains(joined, "get backups.longhorn.io"):
			b, _ := json.Marshal(backupList{Items: st.backups})
			return string(b), nil
		case strings.Contains(joined, "get volumes.longhorn.io"):
			b, _ := json.Marshal(longhornVolumeList{})
			return string(b), nil
		case strings.Contains(joined, "get pv "):
			b, _ := json.Marshal(namedObjectList{})
			return string(b), nil
		case strings.Contains(joined, "get pvc "):
			b, _ := json.Marshal(namedObjectList{})
			return string(b), nil
		case strings.Contains(joined, "get ns "):
			b, _ := json.Marshal(namedObjectList{})
			return string(b), nil
		case strings.Contains(joined, "get sc "):
			var scs []storageClass
			for _, sc := range st.storageClasses {
				scs = append(scs, sc)
			}
			b, _ := json.Marshal(storageClassList{Items: scs})
			return string(b), nil
		default:
			return "", fmt.Errorf("unexpected kubectl call: %s", joined)
		}
	}
}

func TestExistingVolumePVOrPVCIsSkipped(t *testing.T) {
	for _, tc := range []struct {
		name         string
		setup        func(*clusterState)
		wantReasonIn string
	}{
		{
			name:         "existing Longhorn Volume",
			setup:        func(s *clusterState) { s.existingVolumes["pvc-vol-1"] = true },
			wantReasonIn: "Longhorn Volume pvc-vol-1 already exists",
		},
		{
			name:         "existing PersistentVolume",
			setup:        func(s *clusterState) { s.existingPVs["pvc-vol-1"] = true },
			wantReasonIn: "PV pvc-vol-1 already exists",
		},
		{
			name:         "existing PersistentVolumeClaim",
			setup:        func(s *clusterState) { s.existingPVCs["forgejo/gitea-shared-storage"] = true },
			wantReasonIn: "PVC forgejo/gitea-shared-storage already exists",
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			st := baseClusterState()
			bv, bk := mkBackupPair("pvc-vol-1", "backup-1", "forgejo", "gitea-shared-storage", "pvc-vol-1", "longhorn", "10737418240", "2026-12-28T02:00:00Z")
			st.backupVolumes = []backupVolume{bv}
			st.backups = []backup{bk}
			tc.setup(&st)

			opts := defaultOpts(map[string]manifestPVC{
				"forgejo/gitea-shared-storage": {
					Namespace:        "forgejo",
					Name:             "gitea-shared-storage",
					AccessModes:      []string{"ReadWriteOnce"},
					StorageClassName: "longhorn",
					StorageRequest:   "10Gi",
				},
			})
			opts.apply = true

			items := buildPlan(st, opts)
			if len(items) != 1 {
				t.Fatalf("got %d items, want 1: %+v", len(items), items)
			}
			if items[0].Action != actionSkip {
				t.Fatalf("action = %s, want SKIP", items[0].Action)
			}
			if !strings.Contains(items[0].Reason, tc.wantReasonIn) {
				t.Fatalf("reason = %q, want substring %q", items[0].Reason, tc.wantReasonIn)
			}

			runner := &fakeKubectl{}
			var out bytes.Buffer
			if err := executePlan(context.Background(), runner, st, items, opts, &out); err != nil {
				t.Fatalf("executePlan: %v", err)
			}
			if got := runner.mutatingCalls(); len(got) != 0 {
				t.Fatalf("expected zero mutating kubectl calls for skipped resource, got %d: %+v", len(got), got)
			}
		})
	}
}

func TestDryRunCreatesNothingWithoutApply(t *testing.T) {
	st := baseClusterState()
	bv, bk := mkBackupPair("pvc-vol-1", "backup-1", "forgejo", "gitea-shared-storage", "pvc-vol-1", "longhorn", "10737418240", "2026-12-28T02:00:00Z")
	st.backupVolumes = []backupVolume{bv}
	st.backups = []backup{bk}

	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, "PersistentVolumeClaim-gitea-shared-storage.yaml"), []byte(`apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: gitea-shared-storage
  namespace: forgejo
spec:
  accessModes:
    - ReadWriteOnce
  resources:
    requests:
      storage: 10Gi
  storageClassName: longhorn
`), 0o644); err != nil {
		t.Fatal(err)
	}

	runner := &fakeKubectl{handler: readOnlyClusterHandler(st)}
	var stdout, stderr bytes.Buffer
	// Deliberately omit -apply (default must be dry-run).
	err := runCLI(context.Background(), []string{"-manifests-dir=" + dir}, runner, &stdout, &stderr)
	if err != nil {
		t.Fatalf("runCLI dry-run failed: %v\nstderr=%s", err, stderr.String())
	}
	if !strings.Contains(stdout.String(), "DRY-RUN") {
		t.Fatalf("expected DRY-RUN banner, got:\n%s", stdout.String())
	}
	if !strings.Contains(stdout.String(), "RESTORE  forgejo/gitea-shared-storage") {
		t.Fatalf("expected planned RESTORE line, got:\n%s", stdout.String())
	}
	if got := runner.mutatingCalls(); len(got) != 0 {
		t.Fatalf("dry-run performed mutating calls: %+v", got)
	}

	// Direct executePlan guard: even if handed RESTORE items, apply=false must
	// never invoke kubectl.
	directRunner := &fakeKubectl{}
	opts := defaultOpts(map[string]manifestPVC{
		"forgejo/gitea-shared-storage": {
			Namespace:        "forgejo",
			Name:             "gitea-shared-storage",
			AccessModes:      []string{"ReadWriteOnce"},
			StorageClassName: "longhorn",
			StorageRequest:   "10Gi",
		},
	})
	opts.apply = false
	plan := buildPlan(st, opts)
	if len(plan) != 1 || plan[0].Action != actionRestore {
		t.Fatalf("expected 1 RESTORE item, got %+v", plan)
	}
	if err := executePlan(context.Background(), directRunner, st, plan, opts, &stdout); err != nil {
		t.Fatalf("executePlan dry-run: %v", err)
	}
	if len(directRunner.calls) != 0 {
		t.Fatalf("executePlan with apply=false called kubectl: %+v", directRunner.calls)
	}
}

func TestExecKubectlBaseArgsIncludesContextAndKubeconfig(t *testing.T) {
	k := &execKubectl{contextName: "default", kubeconfig: "/etc/rancher/rke2/rke2.yaml"}
	got := strings.Join(k.baseArgs(), " ")
	want := "--kubeconfig /etc/rancher/rke2/rke2.yaml --context default"
	if got != want {
		t.Fatalf("baseArgs = %q, want %q", got, want)
	}
}

func TestMissingManifestPVCListedAndFailsApply(t *testing.T) {
	st := baseClusterState()
	st.existingPVCs["forgejo/gitea-shared-storage"] = true

	manifests := map[string]manifestPVC{
		"forgejo/gitea-shared-storage": {
			Namespace:        "forgejo",
			Name:             "gitea-shared-storage",
			AccessModes:      []string{"ReadWriteOnce"},
			StorageClassName: "longhorn",
			StorageRequest:   "10Gi",
		},
		"obsidian/database-storage-obsidian-couchdb-0": {
			Namespace:        "obsidian",
			Name:             "database-storage-obsidian-couchdb-0",
			AccessModes:      []string{"ReadWriteOnce"},
			StorageClassName: "longhorn",
			StorageRequest:   "10Gi",
		},
		"harbor/pg-harbor-rev2-1": {
			Namespace:        "harbor",
			Name:             "pg-harbor-rev2-1",
			AccessModes:      []string{"ReadWriteOnce"},
			StorageClassName: "longhorn-cnpg-strict-local",
			StorageRequest:   "20Gi",
		},
		"yarr/bazarr-pvc": {
			Namespace:        "yarr",
			Name:             "bazarr-pvc",
			AccessModes:      []string{"ReadWriteMany"},
			StorageClassName: "longhorn",
			StorageRequest:   "2Gi",
		},
	}

	// Filter out yarr so only obsidian should be reported MISSING (forgejo exists,
	// harbor is in skipStorageClass, yarr is filtered out).
	opts := defaultOpts(manifests)
	opts.filterNamespaces = map[string]bool{"forgejo": true, "obsidian": true, "harbor": true}
	opts.apply = true

	items := buildPlan(st, opts)
	if len(items) != 1 {
		t.Fatalf("got %d items, want exactly 1 MISSING item: %+v", len(items), items)
	}
	if items[0].Action != actionMissing || items[0].Namespace != "obsidian" || items[0].PVCName != "database-storage-obsidian-couchdb-0" {
		t.Fatalf("unexpected item: %+v", items[0])
	}

	var buf bytes.Buffer
	printPlan(&buf, st, items, opts)
	if !strings.Contains(buf.String(), "MISSING  obsidian/database-storage-obsidian-couchdb-0") {
		t.Fatalf("plan output missing MISSING line:\n%s", buf.String())
	}
	if !strings.Contains(buf.String(), "Summary: 0 to restore, 0 skipped, 1 missing") {
		t.Fatalf("plan summary missing missing-count:\n%s", buf.String())
	}

	runner := &fakeKubectl{}
	err := executePlan(context.Background(), runner, st, items, opts, &buf)
	if err == nil {
		t.Fatal("expected executePlan with -apply and MISSING PVC to return an error, got nil")
	}
	if !strings.Contains(err.Error(), "obsidian/database-storage-obsidian-couchdb-0") {
		t.Fatalf("error %q did not name the missing PVC", err)
	}
}

func TestCapacityUsesBackupSizeNotLargerManifest(t *testing.T) {
	st := baseClusterState()
	// Backup is 2Gi, while manifest requests 10Gi. All three objects must use 2Gi
	// so the PV never claims space the restored Longhorn volume does not have.
	bv, bk := mkBackupPair("pvc-obs", "backup-obs", "obsidian", "database-storage-obsidian-couchdb-0", "pvc-obs", "longhorn", "2147483648", "2026-12-28T02:00:00Z")
	st.backupVolumes = []backupVolume{bv}
	st.backups = []backup{bk}

	opts := defaultOpts(map[string]manifestPVC{
		"obsidian/database-storage-obsidian-couchdb-0": {
			Namespace:        "obsidian",
			Name:             "database-storage-obsidian-couchdb-0",
			AccessModes:      []string{"ReadWriteOnce"},
			StorageClassName: "longhorn",
			StorageRequest:   "10Gi",
		},
	})

	items := buildPlan(st, opts)
	if len(items) != 1 || items[0].Action != actionRestore {
		t.Fatalf("expected 1 RESTORE item, got %+v", items)
	}
	if items[0].VolumeSizeBytes != "2147483648" || items[0].CapacityStorage != "2Gi" {
		t.Fatalf("size mismatch: VolumeSizeBytes=%q CapacityStorage=%q, want 2147483648 / 2Gi", items[0].VolumeSizeBytes, items[0].CapacityStorage)
	}
	volYAML, pvYAML, pvcYAML := renderManifests(items[0])
	if !strings.Contains(volYAML, `size: "2147483648"`) {
		t.Errorf("Volume manifest size mismatch:\n%s", volYAML)
	}
	if !strings.Contains(pvYAML, "storage: 2Gi") || strings.Contains(pvYAML, "storage: 10Gi") {
		t.Errorf("PV manifest must use backup size 2Gi:\n%s", pvYAML)
	}
	if !strings.Contains(pvcYAML, "storage: 2Gi") || strings.Contains(pvcYAML, "storage: 10Gi") {
		t.Errorf("PVC manifest must use backup size 2Gi:\n%s", pvcYAML)
	}
}

func TestRefusesApplyWithoutManifestsAndUnmatchedAccessModeGuard(t *testing.T) {
	st := baseClusterState()
	bv, bk := mkBackupPair("pvc-unmatched", "backup-u", "extra", "extra-pvc", "pvc-unmatched", "longhorn", "2147483648", "2026-12-28T02:00:00Z")
	st.backupVolumes = []backupVolume{bv}
	st.backups = []backup{bk}

	t.Run("refuses -apply when no manifests are loaded", func(t *testing.T) {
		runner := &fakeKubectl{handler: readOnlyClusterHandler(st)}
		var stdout, stderr bytes.Buffer
		err := runCLI(context.Background(), []string{"-manifests-dir=", "-all-backups", "-unmatched-access-mode=ReadWriteOnce", "-apply"}, runner, &stdout, &stderr)
		if err == nil {
			t.Fatal("expected error refusing -apply without manifests, got nil")
		}
		if !strings.Contains(err.Error(), "no rendered manifests loaded") {
			t.Fatalf("unexpected error: %v", err)
		}
		if got := runner.mutatingCalls(); len(got) != 0 {
			t.Fatalf("expected zero mutating calls, got %+v", got)
		}
	})

	t.Run("unmatched backup skipped without -unmatched-access-mode", func(t *testing.T) {
		opts := defaultOpts(map[string]manifestPVC{
			"forgejo/gitea-shared-storage": {Namespace: "forgejo", Name: "gitea-shared-storage", AccessModes: []string{"ReadWriteOnce"}, StorageClassName: "longhorn"},
		})
		opts.allBackups = true
		st2 := st
		st2.existingPVCs = map[string]bool{"forgejo/gitea-shared-storage": true}
		items := buildPlan(st2, opts)
		if len(items) != 1 || items[0].Action != actionSkip {
			t.Fatalf("expected unmatched backup to be SKIP, got %+v", items)
		}
		if !strings.Contains(items[0].Reason, "-unmatched-access-mode") {
			t.Fatalf("unexpected skip reason %q", items[0].Reason)
		}
	})

	t.Run("unmatched backup uses explicit -unmatched-access-mode", func(t *testing.T) {
		opts := defaultOpts(map[string]manifestPVC{
			"forgejo/gitea-shared-storage": {Namespace: "forgejo", Name: "gitea-shared-storage", AccessModes: []string{"ReadWriteOnce"}, StorageClassName: "longhorn"},
		})
		opts.allBackups = true
		opts.unmatchedAccessMode = "ReadWriteMany"
		st2 := st
		st2.existingPVCs = map[string]bool{"forgejo/gitea-shared-storage": true}
		items := buildPlan(st2, opts)
		if len(items) != 1 || items[0].Action != actionRestore {
			t.Fatalf("expected 1 RESTORE item, got %+v", items)
		}
		if items[0].AccessMode != "ReadWriteMany" || items[0].LHAccessMode != "rwx" || !items[0].Share {
			t.Fatalf("expected RWX from -unmatched-access-mode, got %+v", items[0])
		}
	})
}

func TestWaitVolumeRestoredRequiresRestoreInitiated(t *testing.T) {
	t.Run("waits until restoreInitiated=true before accepting detached", func(t *testing.T) {
		polls := 0
		runner := &fakeKubectl{
			handler: func(_ string, _ ...string) (string, error) {
				polls++
				var v longhornVolume
				v.Metadata.Name = "pvc-1"
				switch polls {
				case 1:
					// Freshly created Volume before Longhorn starts restore:
					// detached and restoreRequired=false, but restoreInitiated=false.
					v.Status.State = "detached"
					v.Status.RestoreInitiated = false
					v.Status.RestoreRequired = false
				case 2:
					v.Status.State = "attaching"
					v.Status.RestoreInitiated = true
					v.Status.RestoreRequired = true
				default:
					v.Status.State = "detached"
					v.Status.RestoreInitiated = true
					v.Status.RestoreRequired = false
				}
				b, _ := json.Marshal(v)
				return string(b), nil
			},
		}
		if err := waitVolumeRestored(context.Background(), runner, "pvc-1", 2*time.Second, time.Millisecond); err != nil {
			t.Fatalf("waitVolumeRestored failed: %v", err)
		}
		if polls < 3 {
			t.Fatalf("waitVolumeRestored returned after %d poll(s) before restoreInitiated became true", polls)
		}
	})

	t.Run("times out if restoreInitiated never becomes true", func(t *testing.T) {
		runner := &fakeKubectl{
			handler: func(_ string, _ ...string) (string, error) {
				var v longhornVolume
				v.Metadata.Name = "pvc-stuck"
				v.Status.State = "detached"
				v.Status.RestoreInitiated = false
				v.Status.RestoreRequired = false
				b, _ := json.Marshal(v)
				return string(b), nil
			},
		}
		err := waitVolumeRestored(context.Background(), runner, "pvc-stuck", 15*time.Millisecond, 2*time.Millisecond)
		if err == nil {
			t.Fatal("expected timeout when restoreInitiated stays false, got nil")
		}
		if !strings.Contains(err.Error(), "restoreInitiated=false") {
			t.Fatalf("unexpected error: %v", err)
		}
	})
}

func TestRefusesApplyWhenBackupTargetUnavailable(t *testing.T) {
	st := baseClusterState()
	st.target.Status.Available = false
	st.target.Status.Message = "nfs mount timed out"
	bv, bk := mkBackupPair("pvc-vol-1", "backup-1", "forgejo", "gitea-shared-storage", "pvc-vol-1", "longhorn", "10737418240", "2026-12-28T02:00:00Z")
	st.backupVolumes = []backupVolume{bv}
	st.backups = []backup{bk}

	opts := defaultOpts(map[string]manifestPVC{
		"forgejo/gitea-shared-storage": {
			Namespace:        "forgejo",
			Name:             "gitea-shared-storage",
			AccessModes:      []string{"ReadWriteOnce"},
			StorageClassName: "longhorn",
			StorageRequest:   "10Gi",
		},
	})
	opts.apply = true

	items := buildPlan(st, opts)
	runner := &fakeKubectl{}
	var out bytes.Buffer
	err := executePlan(context.Background(), runner, st, items, opts, &out)
	if err == nil {
		t.Fatal("expected error refusing -apply when BackupTarget is unavailable, got nil")
	}
	if !strings.Contains(err.Error(), "not available") {
		t.Fatalf("unexpected error: %v", err)
	}
	if got := runner.mutatingCalls(); len(got) != 0 {
		t.Fatalf("expected zero mutating calls, got %+v", got)
	}
}

func TestAmbiguousDuplicateIsSkippedAndNewerWinsWhenDistinct(t *testing.T) {
	manifests := map[string]manifestPVC{
		"forgejo/gitea-shared-storage": {
			Namespace:        "forgejo",
			Name:             "gitea-shared-storage",
			AccessModes:      []string{"ReadWriteOnce"},
			StorageClassName: "longhorn",
			StorageRequest:   "10Gi",
		},
	}

	t.Run("tied timestamp skips both and marks PVC missing", func(t *testing.T) {
		st := baseClusterState()
		bv1, bk1 := mkBackupPair("pvc-old", "backup-a", "forgejo", "gitea-shared-storage", "pvc-old", "longhorn", "10737418240", "2026-12-28T02:00:00Z")
		bv2, bk2 := mkBackupPair("pvc-new", "backup-b", "forgejo", "gitea-shared-storage", "pvc-new", "longhorn", "10737418240", "2026-12-28T02:00:00Z")
		st.backupVolumes = []backupVolume{bv1, bv2}
		st.backups = []backup{bk1, bk2}

		items := buildPlan(st, defaultOpts(manifests))
		var skips, missing int
		for _, it := range items {
			switch it.Action {
			case actionSkip:
				if !strings.Contains(it.Reason, "ambiguous duplicate") {
					t.Fatalf("unexpected skip reason %q", it.Reason)
				}
				skips++
			case actionMissing:
				missing++
			default:
				t.Fatalf("expected no RESTORE for tied duplicate, got %+v", it)
			}
		}
		if skips != 2 || missing != 1 {
			t.Fatalf("got skips=%d missing=%d, want 2 skips + 1 missing (%+v)", skips, missing, items)
		}
	})

	t.Run("missing timestamp skips both and marks PVC missing", func(t *testing.T) {
		st := baseClusterState()
		bv1, bk1 := mkBackupPair("pvc-old", "backup-a", "forgejo", "gitea-shared-storage", "pvc-old", "longhorn", "10737418240", "")
		bv2, bk2 := mkBackupPair("pvc-new", "backup-b", "forgejo", "gitea-shared-storage", "pvc-new", "longhorn", "10737418240", "2026-12-28T02:00:00Z")
		st.backupVolumes = []backupVolume{bv1, bv2}
		st.backups = []backup{bk1, bk2}

		items := buildPlan(st, defaultOpts(manifests))
		var skips, missing int
		for _, it := range items {
			switch it.Action {
			case actionSkip:
				if !strings.Contains(it.Reason, "ambiguous duplicate") {
					t.Fatalf("unexpected skip reason %q", it.Reason)
				}
				skips++
			case actionMissing:
				missing++
			default:
				t.Fatalf("expected no RESTORE for missing-timestamp duplicate, got %+v", it)
			}
		}
		if skips != 2 || missing != 1 {
			t.Fatalf("got skips=%d missing=%d, want 2 skips + 1 missing (%+v)", skips, missing, items)
		}
	})

	t.Run("distinct timestamps picks strictly newer and skips older", func(t *testing.T) {
		st := baseClusterState()
		bv1, bk1 := mkBackupPair("pvc-old", "backup-a", "forgejo", "gitea-shared-storage", "pvc-old", "longhorn", "10737418240", "2026-12-20T02:00:00Z")
		bv2, bk2 := mkBackupPair("pvc-new", "backup-b", "forgejo", "gitea-shared-storage", "pvc-new", "longhorn", "10737418240", "2026-12-28T02:00:00Z")
		st.backupVolumes = []backupVolume{bv1, bv2}
		st.backups = []backup{bk1, bk2}

		items := buildPlan(st, defaultOpts(manifests))
		if len(items) != 2 {
			t.Fatalf("got %d items, want 2: %+v", len(items), items)
		}
		var gotRestore, gotSkip int
		for _, it := range items {
			if it.BackupVolumeName == "pvc-new" && it.Action == actionRestore {
				gotRestore++
			}
			if it.BackupVolumeName == "pvc-old" && it.Action == actionSkip && strings.Contains(it.Reason, "superseded") {
				gotSkip++
			}
		}
		if gotRestore != 1 || gotSkip != 1 {
			t.Fatalf("unexpected duplicate resolution: %+v", items)
		}
	})
}

func TestRWXStaysRWXInVolumePVAndPVC(t *testing.T) {
	st := baseClusterState()
	bv, bk := mkBackupPair("pvc-bazarr", "backup-bazarr", "yarr", "bazarr-pvc", "pvc-bazarr", "longhorn", "2147483648", "2026-12-28T02:00:00Z")
	st.backupVolumes = []backupVolume{bv}
	st.backups = []backup{bk}

	opts := defaultOpts(map[string]manifestPVC{
		"yarr/bazarr-pvc": {
			Namespace:        "yarr",
			Name:             "bazarr-pvc",
			AccessModes:      []string{"ReadWriteMany"},
			StorageClassName: "longhorn",
			StorageRequest:   "2Gi",
		},
	})

	items := buildPlan(st, opts)
	if len(items) != 1 || items[0].Action != actionRestore {
		t.Fatalf("expected 1 RESTORE item, got %+v", items)
	}
	it := items[0]
	if it.AccessMode != "ReadWriteMany" || it.LHAccessMode != "rwx" || !it.Share {
		t.Fatalf("RWX lost during planning: %+v", it)
	}

	volYAML, pvYAML, pvcYAML := renderManifests(it)
	for name, check := range map[string]struct {
		doc  string
		want []string
	}{
		"Volume": {
			doc:  volYAML,
			want: []string{"accessMode: rwx", `size: "2147483648"`, "numberOfReplicas: 2"},
		},
		"PV": {
			doc:  pvYAML,
			want: []string{"- ReadWriteMany", `share: "true"`, "storageClassName: longhorn", "volumeHandle: pvc-bazarr"},
		},
		"PVC": {
			doc:  pvcYAML,
			want: []string{"- ReadWriteMany", "storageClassName: longhorn", "volumeName: pvc-bazarr", "storage: 2Gi"},
		},
	} {
		for _, sub := range check.want {
			if !strings.Contains(check.doc, sub) {
				t.Errorf("%s manifest missing %q:\n%s", name, sub, check.doc)
			}
		}
	}
}

func TestCNPGAndRetiredBackupsSkippedByDefault(t *testing.T) {
	st := baseClusterState()
	bvCNPG, bkCNPG := mkBackupPair("pvc-cnpg", "backup-cnpg", "harbor", "pg-harbor-rev2-1", "pvc-cnpg", "longhorn-cnpg-strict-local", "21474836480", "2026-12-28T02:00:00Z")
	bvOld, bkOld := mkBackupPair("pvc-retired", "backup-retired", "ncps", "ncps-redis-0", "pvc-retired", "longhorn", "1073741824", "2026-12-28T02:00:00Z")
	st.backupVolumes = []backupVolume{bvCNPG, bvOld}
	st.backups = []backup{bkCNPG, bkOld}

	items := buildPlan(st, defaultOpts(map[string]manifestPVC{}))
	if len(items) != 2 {
		t.Fatalf("got %d items, want 2", len(items))
	}
	for _, it := range items {
		if it.Action != actionSkip {
			t.Fatalf("expected SKIP for %s/%s, got %s", it.Namespace, it.PVCName, it.Action)
		}
	}
}

func TestApplyCreatesNamespaceVolumePVPVCInOrder(t *testing.T) {
	st := baseClusterState()
	delete(st.existingNS, "obsidian")
	bv, bk := mkBackupPair("pvc-obs", "backup-obs", "obsidian", "database-storage-obsidian-couchdb-0", "pvc-obs", "longhorn", "10737418240", "2026-12-28T02:00:00Z")
	st.backupVolumes = []backupVolume{bv}
	st.backups = []backup{bk}

	opts := defaultOpts(map[string]manifestPVC{
		"obsidian/database-storage-obsidian-couchdb-0": {
			Namespace:        "obsidian",
			Name:             "database-storage-obsidian-couchdb-0",
			AccessModes:      []string{"ReadWriteOnce"},
			StorageClassName: "longhorn",
			StorageRequest:   "10Gi",
		},
	})
	opts.apply = true

	items := buildPlan(st, opts)
	if len(items) != 1 || items[0].Action != actionRestore || !items[0].CreateNamespace {
		t.Fatalf("unexpected plan: %+v", items)
	}

	var stepOrder []string
	pollCount := 0
	runner := &fakeKubectl{
		handler: func(stdin string, args ...string) (string, error) {
			joined := strings.Join(args, " ")
			switch {
			case joined == "create namespace obsidian":
				stepOrder = append(stepOrder, "create-ns")
				return "namespace/obsidian created", nil
			case joined == "create -f -" && strings.Contains(stdin, "kind: Volume"):
				stepOrder = append(stepOrder, "create-volume")
				return "volume.longhorn.io/pvc-obs created", nil
			case strings.Contains(joined, "get volumes.longhorn.io pvc-obs"):
				pollCount++
				var v longhornVolume
				v.Metadata.Name = "pvc-obs"
				switch pollCount {
				case 1:
					v.Status.RestoreInitiated = false
					v.Status.RestoreRequired = false
					v.Status.State = "detached"
				case 2:
					v.Status.RestoreInitiated = true
					v.Status.RestoreRequired = true
					v.Status.State = "attaching"
				default:
					v.Status.RestoreInitiated = true
					v.Status.RestoreRequired = false
					v.Status.State = "detached"
				}
				b, _ := json.Marshal(v)
				return string(b), nil
			case joined == "create -f -" && strings.Contains(stdin, "kind: PersistentVolume\n"):
				stepOrder = append(stepOrder, "create-pv")
				return "persistentvolume/pvc-obs created", nil
			case joined == "create -f -" && strings.Contains(stdin, "kind: PersistentVolumeClaim\n"):
				stepOrder = append(stepOrder, "create-pvc")
				return "persistentvolumeclaim/database-storage-obsidian-couchdb-0 created", nil
			case strings.Contains(joined, "get pvc database-storage-obsidian-couchdb-0"):
				var pvc pvcObject
				pvc.Status.Phase = "Bound"
				b, _ := json.Marshal(pvc)
				return string(b), nil
			default:
				return "", fmt.Errorf("unexpected call: %s", joined)
			}
		},
	}

	var out bytes.Buffer
	if err := executePlan(context.Background(), runner, st, items, opts, &out); err != nil {
		t.Fatalf("executePlan failed: %v\n%s", err, out.String())
	}
	want := []string{"create-ns", "create-volume", "create-pv", "create-pvc"}
	if strings.Join(stepOrder, ",") != strings.Join(want, ",") {
		t.Fatalf("apply order = %v, want %v", stepOrder, want)
	}
}

func TestParseManifestFixturesAndLiveRepoManifests(t *testing.T) {
	dir := t.TempDir()
	files := map[string]string{
		"PersistentVolumeClaim-bazarr-pvc.yaml": `apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: bazarr-pvc
  namespace: yarr
spec:
  accessModes:
    - ReadWriteMany
  resources:
    requests:
      storage: 2Gi
  storageClassName: longhorn
`,
		"PersistentVolumeClaim-karakeep-meilisearch.yaml": `apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: karakeep-meilisearch
  namespace: karakeep
spec:
  accessModes:
    - ReadWriteOnce
  resources:
    requests:
      storage: 1Gi
`,
		"StatefulSet-obsidian-couchdb.yaml": `apiVersion: apps/v1
kind: StatefulSet
metadata:
  name: obsidian-couchdb
  namespace: obsidian
spec:
  replicas: 1
  volumeClaimTemplates:
    - metadata:
        name: database-storage
      spec:
        accessModes:
          - ReadWriteOnce
        resources:
          requests:
            storage: 10Gi
        storageClassName: longhorn
`,
		"Kanidm-idm.yaml": `apiVersion: kaniop.rs/v1beta1
kind: Kanidm
metadata:
  name: idm
  namespace: kanidm
spec:
  replicaGroups:
    - name: main
      replicas: 1
  storage:
    volumeClaimTemplate:
      spec:
        accessModes:
          - ReadWriteOnce
        resources:
          requests:
            storage: 1Gi
        storageClassName: longhorn
`,
		"PersistentVolumeClaim-nfs.yaml": `apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: trivy-java-db
  namespace: trivy-system
spec:
  accessModes:
    - ReadWriteMany
  resources:
    requests:
      storage: 5Gi
  storageClassName: synology-nfs
`,
	}
	for name, body := range files {
		if err := os.WriteFile(filepath.Join(dir, name), []byte(body), 0o644); err != nil {
			t.Fatal(err)
		}
	}

	got, err := loadManifestPVCs(dir)
	if err != nil {
		t.Fatalf("loadManifestPVCs: %v", err)
	}
	if _, found := got["trivy-system/trivy-java-db"]; found {
		t.Fatal("non-Longhorn synology-nfs PVC should not be included")
	}
	for _, want := range []struct {
		key, mode, sc string
	}{
		{"yarr/bazarr-pvc", "ReadWriteMany", "longhorn"},
		{"karakeep/karakeep-meilisearch", "ReadWriteOnce", "longhorn"},
		{"obsidian/database-storage-obsidian-couchdb-0", "ReadWriteOnce", "longhorn"},
		{"kanidm/kanidm-data-idm-main-0", "ReadWriteOnce", "longhorn"},
	} {
		p, ok := got[want.key]
		if !ok {
			t.Fatalf("missing %s in %+v", want.key, got)
		}
		if p.StorageClassName != want.sc || len(p.AccessModes) == 0 || p.AccessModes[0] != want.mode {
			t.Errorf("%s = %+v, want mode=%s sc=%s", want.key, p, want.mode, want.sc)
		}
	}

	// Bonus check when running inside the real checkout (skipped inside buildGoModule sandbox).
	repoManifests := filepath.Join("..", "..", "modules", "noosphere", "taghmata", "nixidy", "manifests", "prod")
	if info, err := os.Stat(repoManifests); err == nil && info.IsDir() {
		realPVCs, err := loadManifestPVCs(repoManifests)
		if err != nil {
			t.Fatalf("loadManifestPVCs(prod): %v", err)
		}
		for _, rwx := range []string{
			"yarr/bazarr-pvc",
			"yarr/lidarr-pvc",
			"yarr/prowlarr-pvc",
			"yarr/radarr-pvc",
			"yarr/seerr-pvc",
			"yarr/sonarr-pvc",
		} {
			p, ok := realPVCs[rwx]
			if !ok {
				t.Errorf("prod manifests missing expected RWX PVC %s", rwx)
				continue
			}
			if len(p.AccessModes) == 0 || p.AccessModes[0] != "ReadWriteMany" {
				t.Errorf("prod PVC %s accessModes = %v, want ReadWriteMany", rwx, p.AccessModes)
			}
		}
		for _, rwo := range []string{
			"bytestash/bytestash-data",
			"figcraft/figcraft-data",
			"forgejo/gitea-shared-storage",
			"harbor/data-harbor-redis-0",
			"harbor/data-harbor-trivy-0",
			"harbor/harbor-jobservice",
			"kanidm/kanidm-data-idm-main-0",
			"karakeep/data-karakeep-0",
			"karakeep/karakeep-meilisearch",
			"memos/memos-data",
			"obsidian/database-storage-obsidian-couchdb-0",
			"tautulli/tautulli-config",
			"yarr/aurral-config",
			"yarr/sabnzbd-config",
		} {
			p, ok := realPVCs[rwo]
			if !ok {
				t.Errorf("prod manifests missing expected RWO PVC %s", rwo)
				continue
			}
			if p.StorageClassName != "longhorn" || len(p.AccessModes) == 0 || p.AccessModes[0] != "ReadWriteOnce" {
				t.Errorf("prod PVC %s = %+v, want RWO longhorn", rwo, p)
			}
		}
		if p, ok := realPVCs["searxng/searxng-pvc"]; !ok || p.StorageClassName != "longhorn-rec-1" {
			t.Errorf("prod PVC searxng/searxng-pvc = %+v, want storageClassName=longhorn-rec-1", p)
		}
	}
}
