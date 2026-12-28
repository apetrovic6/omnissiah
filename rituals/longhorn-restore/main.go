// longhorn-restore restores wiped Longhorn volumes from the NFS BackupTarget
// and statically binds their Kubernetes PersistentVolumes and
// PersistentVolumeClaims (HOM-255).
//
// Dry-run by default: without -apply it only runs read-only `kubectl get`
// commands and prints the restore plan. It never modifies or deletes any
// existing Longhorn Volume, PersistentVolume, or PersistentVolumeClaim.
//
// Runs with the Go standard library only, either packaged via the flake
// (`nix run .#longhorn-restore`) or on a cold workstation without evaluating
// this flake (`nix shell nixpkgs#go -c go run ./rituals/longhorn-restore/main.go`).
//
// See docs/manual.md "Longhorn bulk volume restore (HOM-255)".
package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
)

const (
	longhornNamespace = "longhorn-system"
	defaultSCName     = "longhorn"
)

type kubectlRunner interface {
	run(ctx context.Context, stdin string, args ...string) (string, error)
}

type execKubectl struct {
	contextName string
	kubeconfig  string
}

func (k *execKubectl) baseArgs() []string {
	var args []string
	if k.kubeconfig != "" {
		args = append(args, "--kubeconfig", k.kubeconfig)
	}
	if k.contextName != "" {
		args = append(args, "--context", k.contextName)
	}
	return args
}

func (k *execKubectl) run(ctx context.Context, stdin string, args ...string) (string, error) {
	fullArgs := append(k.baseArgs(), args...)
	cmd := exec.CommandContext(ctx, "kubectl", fullArgs...)
	if stdin != "" {
		cmd.Stdin = strings.NewReader(stdin)
	}
	var stdout, stderr bytes.Buffer
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr
	if err := cmd.Run(); err != nil {
		msg := strings.TrimSpace(stderr.String())
		if msg == "" {
			msg = err.Error()
		}
		return stdout.String(), fmt.Errorf("kubectl %s: %s", strings.Join(fullArgs, " "), msg)
	}
	return stdout.String(), nil
}

// Kubernetes and Longhorn v1beta2 API shapes (decoded from `kubectl ... -o json`).

type backupTarget struct {
	Metadata struct {
		Name string `json:"name"`
	} `json:"metadata"`
	Spec struct {
		BackupTargetURL string `json:"backupTargetURL"`
	} `json:"spec"`
	Status struct {
		Available bool   `json:"available"`
		Message   string `json:"message"`
	} `json:"status"`
}

type backupVolume struct {
	Metadata struct {
		Name string `json:"name"`
	} `json:"metadata"`
	Spec struct {
		BackupTargetName string `json:"backupTargetName"`
		VolumeName       string `json:"volumeName"`
	} `json:"spec"`
	Status struct {
		LastBackupName   string            `json:"lastBackupName"`
		LastBackupAt     string            `json:"lastBackupAt"`
		Size             string            `json:"size"`
		StorageClassName string            `json:"storageClassName"`
		Labels           map[string]string `json:"labels"`
	} `json:"status"`
}

type backupVolumeList struct {
	Items []backupVolume `json:"items"`
}

type backup struct {
	Metadata struct {
		Name string `json:"name"`
	} `json:"metadata"`
	Status struct {
		State            string            `json:"state"`
		URL              string            `json:"url"`
		VolumeSize       string            `json:"volumeSize"`
		VolumeName       string            `json:"volumeName"`
		BackupTargetName string            `json:"backupTargetName"`
		BackupCreatedAt  string            `json:"backupCreatedAt"`
		Labels           map[string]string `json:"labels"`
	} `json:"status"`
}

type backupList struct {
	Items []backup `json:"items"`
}

// kubernetesStatus matches Longhorn's JSON payload stored under the
// `KubernetesStatus` label on Backup/BackupVolume objects.
type kubernetesStatus struct {
	Namespace string `json:"namespace"`
	PVCName   string `json:"pvcName"`
	PVName    string `json:"pvName"`
	PVStatus  string `json:"pvStatus"`
}

type longhornCondition struct {
	Type    string `json:"type"`
	Status  string `json:"status"`
	Reason  string `json:"reason"`
	Message string `json:"message"`
}

type longhornVolume struct {
	Metadata struct {
		Name string `json:"name"`
	} `json:"metadata"`
	Status struct {
		State            string              `json:"state"`
		RestoreInitiated bool                `json:"restoreInitiated"`
		RestoreRequired  bool                `json:"restoreRequired"`
		Conditions       []longhornCondition `json:"conditions"`
	} `json:"status"`
}

type longhornVolumeList struct {
	Items []longhornVolume `json:"items"`
}

type namedObject struct {
	Metadata struct {
		Name      string `json:"name"`
		Namespace string `json:"namespace"`
	} `json:"metadata"`
}

type namedObjectList struct {
	Items []namedObject `json:"items"`
}

type pvcObject struct {
	Metadata struct {
		Name      string `json:"name"`
		Namespace string `json:"namespace"`
	} `json:"metadata"`
	Status struct {
		Phase string `json:"phase"`
	} `json:"status"`
}

type storageClass struct {
	Metadata struct {
		Name string `json:"name"`
	} `json:"metadata"`
	Provisioner   string            `json:"provisioner"`
	ReclaimPolicy string            `json:"reclaimPolicy"`
	Parameters    map[string]string `json:"parameters"`
}

type storageClassList struct {
	Items []storageClass `json:"items"`
}

type clusterState struct {
	target          backupTarget
	backupVolumes   []backupVolume
	backups         []backup
	existingVolumes map[string]bool
	existingPVs     map[string]bool
	existingPVCs    map[string]bool // "namespace/name"
	existingNS      map[string]bool
	storageClasses  map[string]storageClass
}

type manifestPVC struct {
	Namespace        string
	Name             string
	AccessModes      []string
	StorageClassName string
	StorageRequest   string
}

type planAction string

const (
	actionRestore planAction = "RESTORE"
	actionSkip    planAction = "SKIP"
	actionMissing planAction = "MISSING"
)

type planItem struct {
	Action           planAction
	Reason           string
	Namespace        string
	PVCName          string
	VolumeName       string
	BackupVolumeName string
	BackupName       string
	BackupURL        string
	BackupAt         string
	VolumeSizeBytes  string // exact byte count string for Longhorn Volume.spec.size
	CapacityStorage  string // Kubernetes quantity matching backup size (PV & PVC)
	AccessMode       string // "ReadWriteOnce" or "ReadWriteMany"
	LHAccessMode     string // "rwo" or "rwx"
	Share            bool
	StorageClassName string
	ReclaimPolicy    string
	Replicas         int
	BackupTargetName string
	VolumeAttributes map[string]string
	CreateNamespace  bool
}

type options struct {
	contextName         string
	kubeconfig          string
	apply               bool
	printManifests      bool
	manifestsDir        string
	allBackups          bool
	unmatchedAccessMode string // "", "ReadWriteOnce", or "ReadWriteMany"
	skipStorageClass    map[string]bool
	backupTarget        string
	filterNamespaces    map[string]bool
	filterPVCs          map[string]bool
	concurrency         int
	waitTimeout         time.Duration
	pollInterval        time.Duration
	manifestPVCs        map[string]manifestPVC // nil when manifest loading disabled
}

func fetchClusterState(ctx context.Context, runner kubectlRunner, targetName string) (clusterState, error) {
	st := clusterState{
		existingVolumes: make(map[string]bool),
		existingPVs:     make(map[string]bool),
		existingPVCs:    make(map[string]bool),
		existingNS:      make(map[string]bool),
		storageClasses:  make(map[string]storageClass),
	}

	raw, err := runner.run(ctx, "", "-n", longhornNamespace, "get", "backuptargets.longhorn.io", targetName, "-o", "json")
	if err != nil {
		return st, fmt.Errorf("fetching BackupTarget %q: %w", targetName, err)
	}
	if err := json.Unmarshal([]byte(raw), &st.target); err != nil {
		return st, fmt.Errorf("decoding BackupTarget %q: %w", targetName, err)
	}

	raw, err = runner.run(ctx, "", "-n", longhornNamespace, "get", "backupvolumes.longhorn.io", "-o", "json")
	if err != nil {
		return st, fmt.Errorf("listing BackupVolumes: %w", err)
	}
	var bvList backupVolumeList
	if err := json.Unmarshal([]byte(raw), &bvList); err != nil {
		return st, fmt.Errorf("decoding BackupVolumes: %w", err)
	}
	st.backupVolumes = bvList.Items

	raw, err = runner.run(ctx, "", "-n", longhornNamespace, "get", "backups.longhorn.io", "-o", "json")
	if err != nil {
		return st, fmt.Errorf("listing Backups: %w", err)
	}
	var bList backupList
	if err := json.Unmarshal([]byte(raw), &bList); err != nil {
		return st, fmt.Errorf("decoding Backups: %w", err)
	}
	st.backups = bList.Items

	raw, err = runner.run(ctx, "", "-n", longhornNamespace, "get", "volumes.longhorn.io", "-o", "json")
	if err != nil {
		return st, fmt.Errorf("listing Longhorn Volumes: %w", err)
	}
	var vList longhornVolumeList
	if err := json.Unmarshal([]byte(raw), &vList); err != nil {
		return st, fmt.Errorf("decoding Longhorn Volumes: %w", err)
	}
	for _, v := range vList.Items {
		st.existingVolumes[v.Metadata.Name] = true
	}

	raw, err = runner.run(ctx, "", "get", "pv", "-o", "json")
	if err != nil {
		return st, fmt.Errorf("listing PersistentVolumes: %w", err)
	}
	var pvList namedObjectList
	if err := json.Unmarshal([]byte(raw), &pvList); err != nil {
		return st, fmt.Errorf("decoding PersistentVolumes: %w", err)
	}
	for _, pv := range pvList.Items {
		st.existingPVs[pv.Metadata.Name] = true
	}

	raw, err = runner.run(ctx, "", "get", "pvc", "-A", "-o", "json")
	if err != nil {
		return st, fmt.Errorf("listing PersistentVolumeClaims: %w", err)
	}
	var pvcList namedObjectList
	if err := json.Unmarshal([]byte(raw), &pvcList); err != nil {
		return st, fmt.Errorf("decoding PersistentVolumeClaims: %w", err)
	}
	for _, pvc := range pvcList.Items {
		st.existingPVCs[pvc.Metadata.Namespace+"/"+pvc.Metadata.Name] = true
	}

	raw, err = runner.run(ctx, "", "get", "ns", "-o", "json")
	if err != nil {
		return st, fmt.Errorf("listing Namespaces: %w", err)
	}
	var nsList namedObjectList
	if err := json.Unmarshal([]byte(raw), &nsList); err != nil {
		return st, fmt.Errorf("decoding Namespaces: %w", err)
	}
	for _, ns := range nsList.Items {
		st.existingNS[ns.Metadata.Name] = true
	}

	raw, err = runner.run(ctx, "", "get", "sc", "-o", "json")
	if err != nil {
		return st, fmt.Errorf("listing StorageClasses: %w", err)
	}
	var scList storageClassList
	if err := json.Unmarshal([]byte(raw), &scList); err != nil {
		return st, fmt.Errorf("decoding StorageClasses: %w", err)
	}
	for _, sc := range scList.Items {
		st.storageClasses[sc.Metadata.Name] = sc
	}

	return st, nil
}

// loadManifestPVCs reads rendered nixidy manifests in dir and returns every
// Longhorn PersistentVolumeClaim (standalone PVC, StatefulSet
// volumeClaimTemplates, and Kanidm CR) keyed by "namespace/name".
func loadManifestPVCs(dir string) (map[string]manifestPVC, error) {
	result := make(map[string]manifestPVC)
	err := filepath.WalkDir(dir, func(path string, d fs.DirEntry, walkErr error) error {
		if walkErr != nil {
			return walkErr
		}
		if d.IsDir() || !strings.HasSuffix(d.Name(), ".yaml") {
			return nil
		}
		raw, err := os.ReadFile(path)
		if err != nil {
			return err
		}
		for _, pvc := range parseManifestYAML(string(raw)) {
			if pvc.Namespace == "" || pvc.Name == "" {
				continue
			}
			sc := pvc.StorageClassName
			if sc == "" {
				sc = defaultSCName
			}
			if !isLonghornStorageClass(sc) {
				continue
			}
			pvc.StorageClassName = sc
			result[pvc.Namespace+"/"+pvc.Name] = pvc
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	return result, nil
}

func isLonghornStorageClass(sc string) bool {
	return sc == "longhorn" || strings.HasPrefix(sc, "longhorn-")
}

// parseManifestYAML parses single- or multi-document nixidy-rendered YAML for
// PersistentVolumeClaim, StatefulSet, and Kanidm resources using stdlib only.
func parseManifestYAML(content string) []manifestPVC {
	docs := splitYAMLDocs(content)
	var out []manifestPVC
	for _, doc := range docs {
		lines := yamlLines(doc)
		kind := topLevelScalar(lines, "kind")
		switch kind {
		case "PersistentVolumeClaim":
			if pvc, ok := parseStandalonePVC(lines); ok {
				out = append(out, pvc)
			}
		case "StatefulSet":
			out = append(out, parseStatefulSetPVCs(lines)...)
		case "Kanidm":
			out = append(out, parseKanidmPVCs(lines)...)
		}
	}
	return out
}

type yamlLine struct {
	indent int
	text   string
}

func splitYAMLDocs(content string) []string {
	var docs []string
	var cur []string
	for _, raw := range strings.Split(content, "\n") {
		if strings.TrimSpace(raw) == "---" {
			if len(cur) > 0 {
				docs = append(docs, strings.Join(cur, "\n"))
				cur = nil
			}
			continue
		}
		cur = append(cur, raw)
	}
	if len(cur) > 0 {
		docs = append(docs, strings.Join(cur, "\n"))
	}
	return docs
}

func yamlLines(doc string) []yamlLine {
	var out []yamlLine
	for _, raw := range strings.Split(doc, "\n") {
		trimmed := strings.TrimSpace(raw)
		if trimmed == "" || strings.HasPrefix(trimmed, "#") {
			continue
		}
		indent := len(raw) - len(strings.TrimLeft(raw, " "))
		out = append(out, yamlLine{indent: indent, text: trimmed})
	}
	return out
}

func unquoteYAML(s string) string {
	s = strings.TrimSpace(s)
	if len(s) >= 2 && ((s[0] == '"' && s[len(s)-1] == '"') || (s[0] == '\'' && s[len(s)-1] == '\'')) {
		return s[1 : len(s)-1]
	}
	return s
}

func parseKV(text string) (string, string, bool) {
	idx := strings.IndexByte(text, ':')
	if idx <= 0 {
		return "", "", false
	}
	key := strings.TrimSpace(text[:idx])
	val := unquoteYAML(text[idx+1:])
	return key, val, true
}

func topLevelScalar(lines []yamlLine, want string) string {
	for _, l := range lines {
		if l.indent != 0 {
			continue
		}
		if k, v, ok := parseKV(l.text); ok && k == want {
			return v
		}
	}
	return ""
}

// childBlock returns lines strictly nested under a key at wantIndent.
func childBlock(lines []yamlLine, wantIndent int, key string) []yamlLine {
	for i, l := range lines {
		if l.indent == wantIndent {
			if k, v, ok := parseKV(l.text); ok && k == key && v == "" {
				var block []yamlLine
				for _, next := range lines[i+1:] {
					if next.indent <= wantIndent {
						break
					}
					block = append(block, next)
				}
				return block
			}
		}
	}
	return nil
}

// listItems splits a YAML sequence block (starting with "- ") into per-item
// blocks normalized so item keys sit at indent 0.
func listItems(block []yamlLine) [][]yamlLine {
	if len(block) == 0 {
		return nil
	}
	itemIndent := block[0].indent
	var items [][]yamlLine
	var cur []yamlLine
	for _, l := range block {
		if l.indent == itemIndent && strings.HasPrefix(l.text, "- ") {
			if len(cur) > 0 {
				items = append(items, cur)
				cur = nil
			}
			rest := strings.TrimSpace(strings.TrimPrefix(l.text, "- "))
			cur = append(cur, yamlLine{indent: 0, text: rest})
			continue
		}
		if len(cur) > 0 {
			rel := l.indent - (itemIndent + 2)
			if rel < 0 {
				rel = 0
			}
			cur = append(cur, yamlLine{indent: rel, text: l.text})
		}
	}
	if len(cur) > 0 {
		items = append(items, cur)
	}
	return items
}

func scalarAt(lines []yamlLine, indent int, key string) string {
	for _, l := range lines {
		if l.indent != indent {
			continue
		}
		if k, v, ok := parseKV(l.text); ok && k == key {
			return v
		}
	}
	return ""
}

func parsePVCSpecBlock(specLines []yamlLine) (accessModes []string, scName, storageReq string) {
	if len(specLines) == 0 {
		return nil, "", ""
	}
	baseIndent := specLines[0].indent
	scName = scalarAt(specLines, baseIndent, "storageClassName")

	if amBlock := childBlock(specLines, baseIndent, "accessModes"); len(amBlock) > 0 {
		for _, l := range amBlock {
			if strings.HasPrefix(l.text, "- ") {
				accessModes = append(accessModes, unquoteYAML(strings.TrimPrefix(l.text, "- ")))
			}
		}
	}
	if resBlock := childBlock(specLines, baseIndent, "resources"); len(resBlock) > 0 {
		reqBlock := childBlock(resBlock, resBlock[0].indent, "requests")
		if len(reqBlock) > 0 {
			storageReq = scalarAt(reqBlock, reqBlock[0].indent, "storage")
		}
	}
	return accessModes, scName, storageReq
}

func parseStandalonePVC(lines []yamlLine) (manifestPVC, bool) {
	meta := childBlock(lines, 0, "metadata")
	spec := childBlock(lines, 0, "spec")
	if len(meta) == 0 || len(spec) == 0 {
		return manifestPVC{}, false
	}
	metaIndent := meta[0].indent
	am, sc, req := parsePVCSpecBlock(spec)
	return manifestPVC{
		Namespace:        scalarAt(meta, metaIndent, "namespace"),
		Name:             scalarAt(meta, metaIndent, "name"),
		AccessModes:      am,
		StorageClassName: sc,
		StorageRequest:   req,
	}, true
}

func parseStatefulSetPVCs(lines []yamlLine) []manifestPVC {
	meta := childBlock(lines, 0, "metadata")
	spec := childBlock(lines, 0, "spec")
	if len(meta) == 0 || len(spec) == 0 {
		return nil
	}
	metaIndent := meta[0].indent
	ns := scalarAt(meta, metaIndent, "namespace")
	stsName := scalarAt(meta, metaIndent, "name")
	specIndent := spec[0].indent

	replicas := 1
	if rStr := scalarAt(spec, specIndent, "replicas"); rStr != "" {
		if n, err := strconv.Atoi(rStr); err == nil && n > 0 {
			replicas = n
		}
	}
	vctBlock := childBlock(spec, specIndent, "volumeClaimTemplates")
	if len(vctBlock) == 0 {
		return nil
	}
	var out []manifestPVC
	for _, item := range listItems(vctBlock) {
		tplMeta := childBlock(item, 0, "metadata")
		tplSpec := childBlock(item, 0, "spec")
		if len(tplMeta) == 0 || len(tplSpec) == 0 {
			continue
		}
		tplName := scalarAt(tplMeta, tplMeta[0].indent, "name")
		if tplName == "" {
			continue
		}
		am, sc, req := parsePVCSpecBlock(tplSpec)
		for i := 0; i < replicas; i++ {
			out = append(out, manifestPVC{
				Namespace:        ns,
				Name:             fmt.Sprintf("%s-%s-%d", tplName, stsName, i),
				AccessModes:      am,
				StorageClassName: sc,
				StorageRequest:   req,
			})
		}
	}
	return out
}

func parseKanidmPVCs(lines []yamlLine) []manifestPVC {
	meta := childBlock(lines, 0, "metadata")
	spec := childBlock(lines, 0, "spec")
	if len(meta) == 0 || len(spec) == 0 {
		return nil
	}
	ns := scalarAt(meta, meta[0].indent, "namespace")
	crName := scalarAt(meta, meta[0].indent, "name")
	specIndent := spec[0].indent

	storageBlock := childBlock(spec, specIndent, "storage")
	if len(storageBlock) == 0 {
		return nil
	}
	vctBlock := childBlock(storageBlock, storageBlock[0].indent, "volumeClaimTemplate")
	if len(vctBlock) == 0 {
		return nil
	}
	vctSpec := childBlock(vctBlock, vctBlock[0].indent, "spec")
	if len(vctSpec) == 0 {
		return nil
	}
	am, sc, req := parsePVCSpecBlock(vctSpec)

	groupsBlock := childBlock(spec, specIndent, "replicaGroups")
	var out []manifestPVC
	for _, item := range listItems(groupsBlock) {
		gName := scalarAt(item, 0, "name")
		if gName == "" {
			continue
		}
		replicas := 1
		if rStr := scalarAt(item, 0, "replicas"); rStr != "" {
			if n, err := strconv.Atoi(rStr); err == nil && n > 0 {
				replicas = n
			}
		}
		for i := 0; i < replicas; i++ {
			out = append(out, manifestPVC{
				Namespace:        ns,
				Name:             fmt.Sprintf("kanidm-data-%s-%s-%d", crName, gName, i),
				AccessModes:      am,
				StorageClassName: sc,
				StorageRequest:   req,
			})
		}
	}
	return out
}

// buildPlan computes the restore/skip/missing plan purely from observed
// cluster state and options. It performs no I/O.
func buildPlan(st clusterState, opts options) []planItem {
	backupsByName := make(map[string]backup, len(st.backups))
	for _, b := range st.backups {
		backupsByName[b.Metadata.Name] = b
	}

	type candidate struct {
		bv       backupVolume
		bk       backup
		ks       kubernetesStatus
		ts       time.Time
		tsValid  bool
		tsRaw    string
		scName   string
		manifest *manifestPVC
	}

	var items []planItem
	byPVC := make(map[string][]candidate)
	coveredManifestPVCs := make(map[string]bool)

	for _, bv := range st.backupVolumes {
		target := bv.Spec.BackupTargetName
		if target == "" {
			target = "default"
		}
		if opts.backupTarget != "" && target != opts.backupTarget {
			continue
		}

		if bv.Status.LastBackupName == "" {
			items = append(items, planItem{
				Action:           actionSkip,
				Reason:           "no lastBackupName on BackupVolume",
				BackupVolumeName: bv.Metadata.Name,
				VolumeName:       bv.Spec.VolumeName,
			})
			continue
		}
		bk, ok := backupsByName[bv.Status.LastBackupName]
		if !ok {
			items = append(items, planItem{
				Action:           actionSkip,
				Reason:           fmt.Sprintf("latest backup %q not found in backups.longhorn.io", bv.Status.LastBackupName),
				BackupVolumeName: bv.Metadata.Name,
				BackupName:       bv.Status.LastBackupName,
				VolumeName:       bv.Spec.VolumeName,
			})
			continue
		}
		if bk.Status.State != "Completed" {
			items = append(items, planItem{
				Action:           actionSkip,
				Reason:           fmt.Sprintf("latest backup %q state is %q (not Completed)", bk.Metadata.Name, bk.Status.State),
				BackupVolumeName: bv.Metadata.Name,
				BackupName:       bk.Metadata.Name,
				VolumeName:       bv.Spec.VolumeName,
			})
			continue
		}
		if bk.Status.URL == "" || bk.Status.VolumeSize == "" {
			items = append(items, planItem{
				Action:           actionSkip,
				Reason:           fmt.Sprintf("latest backup %q missing status.url or status.volumeSize", bk.Metadata.Name),
				BackupVolumeName: bv.Metadata.Name,
				BackupName:       bk.Metadata.Name,
				VolumeName:       bv.Spec.VolumeName,
			})
			continue
		}

		ks, ok := parseKubernetesStatus(bk.Status.Labels, bv.Status.Labels)
		if !ok || ks.Namespace == "" || ks.PVCName == "" {
			items = append(items, planItem{
				Action:           actionSkip,
				Reason:           "missing KubernetesStatus namespace/pvcName label on backup",
				BackupVolumeName: bv.Metadata.Name,
				BackupName:       bk.Metadata.Name,
				VolumeName:       bv.Spec.VolumeName,
			})
			continue
		}

		pvcKey := ks.Namespace + "/" + ks.PVCName
		if len(opts.filterNamespaces) > 0 && !opts.filterNamespaces[ks.Namespace] {
			continue
		}
		if len(opts.filterPVCs) > 0 && !opts.filterPVCs[pvcKey] {
			continue
		}

		var mpPtr *manifestPVC
		if opts.manifestPVCs != nil {
			if mp, found := opts.manifestPVCs[pvcKey]; found {
				mpCopy := mp
				mpPtr = &mpCopy
			}
		}

		scName := ""
		if mpPtr != nil && mpPtr.StorageClassName != "" {
			scName = mpPtr.StorageClassName
		} else if bv.Status.StorageClassName != "" {
			scName = bv.Status.StorageClassName
		} else {
			scName = defaultSCName
		}

		if opts.skipStorageClass[scName] {
			items = append(items, planItem{
				Action:           actionSkip,
				Reason:           fmt.Sprintf("storageClass %q is excluded (use -skip-storage-class=\"\" to include)", scName),
				Namespace:        ks.Namespace,
				PVCName:          ks.PVCName,
				VolumeName:       preferredVolumeName(ks, bv),
				BackupVolumeName: bv.Metadata.Name,
				BackupName:       bk.Metadata.Name,
				StorageClassName: scName,
			})
			continue
		}

		if opts.manifestPVCs != nil && !opts.allBackups && mpPtr == nil {
			items = append(items, planItem{
				Action:           actionSkip,
				Reason:           "PVC not in current rendered manifests (pass -all-backups and -unmatched-access-mode to include)",
				Namespace:        ks.Namespace,
				PVCName:          ks.PVCName,
				VolumeName:       preferredVolumeName(ks, bv),
				BackupVolumeName: bv.Metadata.Name,
				BackupName:       bk.Metadata.Name,
				StorageClassName: scName,
			})
			continue
		}

		tsRaw := bk.Status.BackupCreatedAt
		if tsRaw == "" {
			tsRaw = bv.Status.LastBackupAt
		}
		ts, tsErr := time.Parse(time.RFC3339, tsRaw)

		byPVC[pvcKey] = append(byPVC[pvcKey], candidate{
			bv:       bv,
			bk:       bk,
			ks:       ks,
			ts:       ts,
			tsValid:  tsErr == nil && tsRaw != "",
			tsRaw:    tsRaw,
			scName:   scName,
			manifest: mpPtr,
		})
	}

	// Resolve duplicates per namespace/pvcName and apply existing-resource guards.
	pvcKeys := make([]string, 0, len(byPVC))
	for k := range byPVC {
		pvcKeys = append(pvcKeys, k)
	}
	sort.Strings(pvcKeys)

	for _, pvcKey := range pvcKeys {
		cands := byPVC[pvcKey]
		var winner *candidate
		if len(cands) == 1 {
			winner = &cands[0]
		} else {
			allValid := true
			for _, c := range cands {
				if !c.tsValid {
					allValid = false
					break
				}
			}
			if !allValid {
				for _, c := range cands {
					items = append(items, planItem{
						Action:           actionSkip,
						Reason:           fmt.Sprintf("ambiguous duplicate backups for %s (missing/unparseable timestamp)", pvcKey),
						Namespace:        c.ks.Namespace,
						PVCName:          c.ks.PVCName,
						VolumeName:       preferredVolumeName(c.ks, c.bv),
						BackupVolumeName: c.bv.Metadata.Name,
						BackupName:       c.bk.Metadata.Name,
						BackupAt:         c.tsRaw,
						StorageClassName: c.scName,
					})
				}
				continue
			}
			sort.Slice(cands, func(i, j int) bool {
				if cands[i].ts.Equal(cands[j].ts) {
					return cands[i].bv.Metadata.Name < cands[j].bv.Metadata.Name
				}
				return cands[i].ts.After(cands[j].ts)
			})
			if cands[0].ts.Equal(cands[1].ts) {
				for _, c := range cands {
					items = append(items, planItem{
						Action:           actionSkip,
						Reason:           fmt.Sprintf("ambiguous duplicate backups for %s (tied timestamp %s)", pvcKey, c.tsRaw),
						Namespace:        c.ks.Namespace,
						PVCName:          c.ks.PVCName,
						VolumeName:       preferredVolumeName(c.ks, c.bv),
						BackupVolumeName: c.bv.Metadata.Name,
						BackupName:       c.bk.Metadata.Name,
						BackupAt:         c.tsRaw,
						StorageClassName: c.scName,
					})
				}
				continue
			}
			winner = &cands[0]
			for _, older := range cands[1:] {
				items = append(items, planItem{
					Action:           actionSkip,
					Reason:           fmt.Sprintf("superseded by %s (%s)", winner.bv.Metadata.Name, winner.tsRaw),
					Namespace:        older.ks.Namespace,
					PVCName:          older.ks.PVCName,
					VolumeName:       preferredVolumeName(older.ks, older.bv),
					BackupVolumeName: older.bv.Metadata.Name,
					BackupName:       older.bk.Metadata.Name,
					BackupAt:         older.tsRaw,
					StorageClassName: older.scName,
				})
			}
		}

		c := *winner
		volName := preferredVolumeName(c.ks, c.bv)
		if volName == "" {
			items = append(items, planItem{
				Action:           actionSkip,
				Reason:           "cannot determine target volume name",
				Namespace:        c.ks.Namespace,
				PVCName:          c.ks.PVCName,
				BackupVolumeName: c.bv.Metadata.Name,
				BackupName:       c.bk.Metadata.Name,
				StorageClassName: c.scName,
			})
			continue
		}

		// Never touch any existing Volume, PV, or PVC.
		if st.existingPVCs[pvcKey] {
			coveredManifestPVCs[pvcKey] = true
			items = append(items, planItem{
				Action:           actionSkip,
				Reason:           fmt.Sprintf("PVC %s already exists", pvcKey),
				Namespace:        c.ks.Namespace,
				PVCName:          c.ks.PVCName,
				VolumeName:       volName,
				BackupVolumeName: c.bv.Metadata.Name,
				BackupName:       c.bk.Metadata.Name,
				BackupAt:         c.tsRaw,
				StorageClassName: c.scName,
			})
			continue
		}
		if st.existingPVs[volName] {
			coveredManifestPVCs[pvcKey] = true
			items = append(items, planItem{
				Action:           actionSkip,
				Reason:           fmt.Sprintf("PV %s already exists", volName),
				Namespace:        c.ks.Namespace,
				PVCName:          c.ks.PVCName,
				VolumeName:       volName,
				BackupVolumeName: c.bv.Metadata.Name,
				BackupName:       c.bk.Metadata.Name,
				BackupAt:         c.tsRaw,
				StorageClassName: c.scName,
			})
			continue
		}
		if st.existingVolumes[volName] {
			coveredManifestPVCs[pvcKey] = true
			items = append(items, planItem{
				Action:           actionSkip,
				Reason:           fmt.Sprintf("Longhorn Volume %s already exists", volName),
				Namespace:        c.ks.Namespace,
				PVCName:          c.ks.PVCName,
				VolumeName:       volName,
				BackupVolumeName: c.bv.Metadata.Name,
				BackupName:       c.bk.Metadata.Name,
				BackupAt:         c.tsRaw,
				StorageClassName: c.scName,
			})
			continue
		}

		sizeBytes, err := strconv.ParseInt(c.bk.Status.VolumeSize, 10, 64)
		if err != nil || sizeBytes <= 0 {
			items = append(items, planItem{
				Action:           actionSkip,
				Reason:           fmt.Sprintf("invalid backup volumeSize %q", c.bk.Status.VolumeSize),
				Namespace:        c.ks.Namespace,
				PVCName:          c.ks.PVCName,
				VolumeName:       volName,
				BackupVolumeName: c.bv.Metadata.Name,
				BackupName:       c.bk.Metadata.Name,
				StorageClassName: c.scName,
			})
			continue
		}

		// AccessMode: read from the manifest; never silently default an
		// unmatched backup to RWO (an RWX volume restored as RWO breaks mounts).
		var accessMode string
		if c.manifest != nil {
			accessMode = "ReadWriteOnce"
			for _, am := range c.manifest.AccessModes {
				if am == "ReadWriteMany" {
					accessMode = "ReadWriteMany"
					break
				}
			}
		} else if opts.unmatchedAccessMode != "" {
			accessMode = opts.unmatchedAccessMode
		} else {
			items = append(items, planItem{
				Action:           actionSkip,
				Reason:           "PVC not in manifests and -unmatched-access-mode not set (cannot determine ReadWriteOnce vs ReadWriteMany)",
				Namespace:        c.ks.Namespace,
				PVCName:          c.ks.PVCName,
				VolumeName:       volName,
				BackupVolumeName: c.bv.Metadata.Name,
				BackupName:       c.bk.Metadata.Name,
				BackupAt:         c.tsRaw,
				StorageClassName: c.scName,
			})
			continue
		}

		isRWX := accessMode == "ReadWriteMany"
		lhAccessMode := "rwo"
		if isRWX {
			lhAccessMode = "rwx"
		}

		// Always use the backup's own size for Volume, PV, and PVC. If the
		// manifest requests more, Argo CD applies the larger request as a
		// normal online expansion after restore.
		sc, hasSC := st.storageClasses[c.scName]
		replicas, reclaimPolicy, volAttrs := resolveStorageClassDefaults(c.scName, sc, hasSC, opts.backupTarget, isRWX)

		coveredManifestPVCs[pvcKey] = true
		items = append(items, planItem{
			Action:           actionRestore,
			Namespace:        c.ks.Namespace,
			PVCName:          c.ks.PVCName,
			VolumeName:       volName,
			BackupVolumeName: c.bv.Metadata.Name,
			BackupName:       c.bk.Metadata.Name,
			BackupURL:        c.bk.Status.URL,
			BackupAt:         c.tsRaw,
			VolumeSizeBytes:  c.bk.Status.VolumeSize,
			CapacityStorage:  formatK8sQuantityBytes(sizeBytes),
			AccessMode:       accessMode,
			LHAccessMode:     lhAccessMode,
			Share:            isRWX,
			StorageClassName: c.scName,
			ReclaimPolicy:    reclaimPolicy,
			Replicas:         replicas,
			BackupTargetName: opts.backupTarget,
			VolumeAttributes: volAttrs,
			CreateNamespace:  !st.existingNS[c.ks.Namespace],
		})
	}

	// Report every manifest PVC with no usable backup as MISSING so an app
	// never starts on a silently blank volume.
	if opts.manifestPVCs != nil {
		mKeys := make([]string, 0, len(opts.manifestPVCs))
		for k := range opts.manifestPVCs {
			mKeys = append(mKeys, k)
		}
		sort.Strings(mKeys)
		for _, pvcKey := range mKeys {
			mp := opts.manifestPVCs[pvcKey]
			if len(opts.filterNamespaces) > 0 && !opts.filterNamespaces[mp.Namespace] {
				continue
			}
			if len(opts.filterPVCs) > 0 && !opts.filterPVCs[pvcKey] {
				continue
			}
			if opts.skipStorageClass[mp.StorageClassName] {
				continue
			}
			if st.existingPVCs[pvcKey] || coveredManifestPVCs[pvcKey] {
				continue
			}
			mode := "ReadWriteOnce"
			for _, am := range mp.AccessModes {
				if am == "ReadWriteMany" {
					mode = "ReadWriteMany"
					break
				}
			}
			items = append(items, planItem{
				Action:           actionMissing,
				Reason:           "no usable completed backup found on BackupTarget",
				Namespace:        mp.Namespace,
				PVCName:          mp.Name,
				AccessMode:       mode,
				StorageClassName: mp.StorageClassName,
			})
		}
	}

	sort.Slice(items, func(i, j int) bool {
		if items[i].Namespace != items[j].Namespace {
			return items[i].Namespace < items[j].Namespace
		}
		if items[i].PVCName != items[j].PVCName {
			return items[i].PVCName < items[j].PVCName
		}
		if items[i].Action != items[j].Action {
			return items[i].Action < items[j].Action
		}
		return items[i].BackupVolumeName < items[j].BackupVolumeName
	})
	return items
}

func parseKubernetesStatus(primary, fallback map[string]string) (kubernetesStatus, bool) {
	raw := primary["KubernetesStatus"]
	if raw == "" {
		raw = fallback["KubernetesStatus"]
	}
	if raw == "" {
		return kubernetesStatus{}, false
	}
	var ks kubernetesStatus
	if err := json.Unmarshal([]byte(raw), &ks); err != nil {
		return kubernetesStatus{}, false
	}
	return ks, true
}

func preferredVolumeName(ks kubernetesStatus, bv backupVolume) string {
	if ks.PVName != "" {
		return ks.PVName
	}
	if bv.Spec.VolumeName != "" {
		return bv.Spec.VolumeName
	}
	return bv.Metadata.Name
}

func resolveStorageClassDefaults(scName string, sc storageClass, hasSC bool, backupTarget string, isRWX bool) (int, string, map[string]string) {
	replicas := 2
	reclaim := "Retain"
	staleTimeout := "30"
	dataLocality := "disabled"
	fsType := "ext4"
	dataEngine := "v1"
	disableRev := "true"
	unmap := "ignored"

	if scName == "longhorn-rec-1" {
		replicas = 1
		reclaim = "Delete"
		staleTimeout = "2880"
	} else if scName == "longhorn-rec-delete-strict-local" {
		replicas = 1
		reclaim = "Delete"
		dataLocality = "strict-local"
		staleTimeout = "2880"
	} else if scName == "longhorn-cnpg-strict-local" {
		replicas = 1
		reclaim = "Retain"
		dataLocality = "strict-local"
		staleTimeout = "2880"
	}

	if hasSC {
		if sc.ReclaimPolicy != "" {
			reclaim = sc.ReclaimPolicy
		}
		if v := sc.Parameters["numberOfReplicas"]; v != "" {
			if n, err := strconv.Atoi(v); err == nil && n > 0 {
				replicas = n
			}
		}
		if v := sc.Parameters["staleReplicaTimeout"]; v != "" {
			staleTimeout = v
		}
		if v := sc.Parameters["dataLocality"]; v != "" {
			dataLocality = v
		}
		if v := sc.Parameters["fsType"]; v != "" {
			fsType = v
		}
		if v := sc.Parameters["dataEngine"]; v != "" {
			dataEngine = v
		}
		if v := sc.Parameters["disableRevisionCounter"]; v != "" {
			disableRev = v
		}
		if v := sc.Parameters["unmapMarkSnapChainRemoved"]; v != "" {
			unmap = v
		}
	}

	attrs := map[string]string{
		"backupTargetName":          backupTarget,
		"dataEngine":                dataEngine,
		"dataLocality":              dataLocality,
		"disableRevisionCounter":    disableRev,
		"fromBackup":                "",
		"fsType":                    fsType,
		"numberOfReplicas":          strconv.Itoa(replicas),
		"staleReplicaTimeout":       staleTimeout,
		"unmapMarkSnapChainRemoved": unmap,
	}
	if isRWX {
		attrs["share"] = "true"
	}
	return replicas, reclaim, attrs
}

func formatK8sQuantityBytes(b int64) string {
	const (
		gib = int64(1 << 30)
		mib = int64(1 << 20)
	)
	if b > 0 && b%gib == 0 {
		return fmt.Sprintf("%dGi", b/gib)
	}
	if b > 0 && b%mib == 0 {
		return fmt.Sprintf("%dMi", b/mib)
	}
	return strconv.FormatInt(b, 10)
}

func renderManifests(it planItem) (volYAML, pvYAML, pvcYAML string) {
	dataLocality := it.VolumeAttributes["dataLocality"]
	if dataLocality == "" {
		dataLocality = "disabled"
	}
	dataEngine := it.VolumeAttributes["dataEngine"]
	if dataEngine == "" {
		dataEngine = "v1"
	}
	fsType := it.VolumeAttributes["fsType"]
	if fsType == "" {
		fsType = "ext4"
	}

	volYAML = fmt.Sprintf(`apiVersion: longhorn.io/v1beta2
kind: Volume
metadata:
  name: %s
  namespace: %s
spec:
  accessMode: %s
  backupTargetName: %s
  dataEngine: %s
  dataLocality: %s
  fromBackup: %q
  frontend: blockdev
  numberOfReplicas: %d
  size: %q
`, it.VolumeName, longhornNamespace, it.LHAccessMode, it.BackupTargetName, dataEngine, dataLocality, it.BackupURL, it.Replicas, it.VolumeSizeBytes)

	attrKeys := make([]string, 0, len(it.VolumeAttributes))
	for k := range it.VolumeAttributes {
		attrKeys = append(attrKeys, k)
	}
	sort.Strings(attrKeys)
	var attrBuf strings.Builder
	for _, k := range attrKeys {
		fmt.Fprintf(&attrBuf, "      %s: %q\n", k, it.VolumeAttributes[k])
	}

	pvYAML = fmt.Sprintf(`apiVersion: v1
kind: PersistentVolume
metadata:
  name: %s
spec:
  accessModes:
    - %s
  capacity:
    storage: %s
  claimRef:
    name: %s
    namespace: %s
  csi:
    driver: driver.longhorn.io
    fsType: %s
    volumeAttributes:
%s    volumeHandle: %s
  persistentVolumeReclaimPolicy: %s
  storageClassName: %s
  volumeMode: Filesystem
`, it.VolumeName, it.AccessMode, it.CapacityStorage, it.PVCName, it.Namespace, fsType, attrBuf.String(), it.VolumeName, it.ReclaimPolicy, it.StorageClassName)

	pvcYAML = fmt.Sprintf(`apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: %s
  namespace: %s
spec:
  accessModes:
    - %s
  resources:
    requests:
      storage: %s
  storageClassName: %s
  volumeMode: Filesystem
  volumeName: %s
`, it.PVCName, it.Namespace, it.AccessMode, it.CapacityStorage, it.StorageClassName, it.VolumeName)

	return volYAML, pvYAML, pvcYAML
}

func printPlan(w io.Writer, st clusterState, items []planItem, opts options) {
	mode := "DRY-RUN (no cluster changes; pass -apply to restore)"
	if opts.apply {
		mode = "APPLY"
	}
	fmt.Fprintf(w, "Mode: %s\n", mode)
	fmt.Fprintf(w, "BackupTarget: %s (%s, available=%v)\n", st.target.Metadata.Name, st.target.Spec.BackupTargetURL, st.target.Status.Available)
	if !st.target.Status.Available {
		fmt.Fprintf(w, "WARNING: BackupTarget %q is not available (%s)\n", st.target.Metadata.Name, st.target.Status.Message)
	}
	if opts.manifestsDir != "" {
		fmt.Fprintf(w, "Manifests: %s (%d Longhorn PVCs loaded, all-backups=%v)\n", opts.manifestsDir, len(opts.manifestPVCs), opts.allBackups)
	}
	fmt.Fprintln(w)

	var restores, skips, missing int
	for _, it := range items {
		target := it.BackupVolumeName
		if it.Namespace != "" && it.PVCName != "" {
			target = it.Namespace + "/" + it.PVCName
		}
		switch it.Action {
		case actionRestore:
			restores++
			nsNote := ""
			if it.CreateNamespace {
				nsNote = " [will create ns]"
			}
			fmt.Fprintf(w, "  RESTORE  %-42s  vol=%-40s  mode=%-13s  size=%-5s  sc=%-14s  rep=%d  backup=%s%s\n",
				target, it.VolumeName, it.AccessMode, it.CapacityStorage, it.StorageClassName, it.Replicas, it.BackupName, nsNote)
		case actionMissing:
			missing++
			fmt.Fprintf(w, "  MISSING  %-42s  mode=%-13s  sc=%-14s  (%s)\n",
				target, it.AccessMode, it.StorageClassName, it.Reason)
		default:
			skips++
			fmt.Fprintf(w, "  SKIP     %-42s  (%s)\n", target, it.Reason)
		}
	}
	fmt.Fprintf(w, "\nSummary: %d to restore, %d skipped, %d missing\n", restores, skips, missing)

	if opts.printManifests {
		for _, it := range items {
			if it.Action != actionRestore {
				continue
			}
			vol, pv, pvc := renderManifests(it)
			fmt.Fprintf(w, "\n# %s/%s (%s)\n---\n%s---\n%s---\n%s", it.Namespace, it.PVCName, it.VolumeName, vol, pv, pvc)
		}
	}
}

func executePlan(ctx context.Context, runner kubectlRunner, st clusterState, items []planItem, opts options, w io.Writer) error {
	if !opts.apply {
		return nil
	}
	if len(opts.manifestPVCs) == 0 {
		return errors.New("refusing -apply: no rendered manifests loaded (-manifests-dir is required so RWX vs RWO accessModes are known)")
	}
	if !st.target.Status.Available {
		return fmt.Errorf("refusing -apply: BackupTarget %q is not available (%s)", st.target.Metadata.Name, st.target.Status.Message)
	}

	var (
		toRestore []planItem
		missing   []string
	)
	nsToCreate := make(map[string]bool)
	for _, it := range items {
		switch it.Action {
		case actionRestore:
			toRestore = append(toRestore, it)
			if it.CreateNamespace {
				nsToCreate[it.Namespace] = true
			}
		case actionMissing:
			missing = append(missing, it.Namespace+"/"+it.PVCName)
		}
	}

	var failures []string
	if len(toRestore) == 0 {
		fmt.Fprintln(w, "Nothing to restore.")
	} else {
		nsNames := make([]string, 0, len(nsToCreate))
		for ns := range nsToCreate {
			nsNames = append(nsNames, ns)
		}
		sort.Strings(nsNames)
		for _, ns := range nsNames {
			fmt.Fprintf(w, "Creating missing namespace %s...\n", ns)
			if _, err := runner.run(ctx, "", "create", "namespace", ns); err != nil {
				return fmt.Errorf("creating namespace %s: %w", ns, err)
			}
		}

		conc := opts.concurrency
		if conc < 1 {
			conc = 1
		}
		sem := make(chan struct{}, conc)
		var (
			wg sync.WaitGroup
			mu sync.Mutex
		)

		for _, it := range toRestore {
			it := it
			wg.Add(1)
			go func() {
				defer wg.Done()
				sem <- struct{}{}
				defer func() { <-sem }()

				err := restoreOne(ctx, runner, it, opts, w, &mu)
				if err != nil {
					mu.Lock()
					failures = append(failures, fmt.Sprintf("%s/%s: %v", it.Namespace, it.PVCName, err))
					fmt.Fprintf(w, "FAILED   %s/%s: %v\n", it.Namespace, it.PVCName, err)
					mu.Unlock()
				}
			}()
		}
		wg.Wait()
	}

	if len(failures) > 0 && len(missing) > 0 {
		sort.Strings(failures)
		sort.Strings(missing)
		return fmt.Errorf("%d restore(s) failed and %d manifest PVC(s) missing backups:\n  failed: %s\n  missing: %s",
			len(failures), len(missing), strings.Join(failures, "; "), strings.Join(missing, ", "))
	}
	if len(failures) > 0 {
		sort.Strings(failures)
		return fmt.Errorf("%d restore(s) failed:\n  %s", len(failures), strings.Join(failures, "\n  "))
	}
	if len(missing) > 0 {
		sort.Strings(missing)
		return fmt.Errorf("%d manifest PVC(s) have no usable backup (MISSING): %s", len(missing), strings.Join(missing, ", "))
	}
	return nil
}

func restoreOne(ctx context.Context, runner kubectlRunner, it planItem, opts options, w io.Writer, mu *sync.Mutex) error {
	logf := func(format string, args ...any) {
		mu.Lock()
		fmt.Fprintf(w, format+"\n", args...)
		mu.Unlock()
	}

	volYAML, pvYAML, pvcYAML := renderManifests(it)

	logf("START    %s/%s -> Volume %s (%s, %s)", it.Namespace, it.PVCName, it.VolumeName, it.AccessMode, it.CapacityStorage)
	if _, err := runner.run(ctx, volYAML, "create", "-f", "-"); err != nil {
		return fmt.Errorf("creating Longhorn Volume %s: %w", it.VolumeName, err)
	}

	if err := waitVolumeRestored(ctx, runner, it.VolumeName, opts.waitTimeout, opts.pollInterval); err != nil {
		return err
	}
	logf("RESTORED %s/%s -> Volume %s detached; creating PV and PVC", it.Namespace, it.PVCName, it.VolumeName)

	if _, err := runner.run(ctx, pvYAML, "create", "-f", "-"); err != nil {
		return fmt.Errorf("creating PV %s: %w", it.VolumeName, err)
	}
	if _, err := runner.run(ctx, pvcYAML, "create", "-f", "-"); err != nil {
		return fmt.Errorf("creating PVC %s/%s: %w", it.Namespace, it.PVCName, err)
	}

	if err := waitPVCBound(ctx, runner, it.Namespace, it.PVCName, opts.waitTimeout, opts.pollInterval); err != nil {
		return err
	}
	logf("BOUND    %s/%s -> PV %s", it.Namespace, it.PVCName, it.VolumeName)
	return nil
}

// waitVolumeRestored waits for Longhorn's volume controller to initiate the
// restore (`status.restoreInitiated == true`, set in
// longhorn-manager/controller/volume_controller.go `checkAndInitVolumeRestore`),
// finish copying data (`status.restoreRequired == false`), and detach the
// volume (`status.state == "detached"`).
func waitVolumeRestored(ctx context.Context, runner kubectlRunner, volName string, timeout, interval time.Duration) error {
	deadline := time.Now().Add(timeout)
	for {
		raw, err := runner.run(ctx, "", "-n", longhornNamespace, "get", "volumes.longhorn.io", volName, "-o", "json")
		if err != nil {
			return fmt.Errorf("polling Volume %s: %w", volName, err)
		}
		var v longhornVolume
		if err := json.Unmarshal([]byte(raw), &v); err != nil {
			return fmt.Errorf("decoding Volume %s: %w", volName, err)
		}
		for _, cond := range v.Status.Conditions {
			if cond.Type == "Restore" && strings.EqualFold(cond.Reason, "RestoreFailure") {
				return fmt.Errorf("Volume %s restore failed: %s", volName, cond.Message)
			}
		}
		if v.Status.RestoreInitiated && !v.Status.RestoreRequired && v.Status.State == "detached" {
			return nil
		}
		if time.Now().After(deadline) {
			return fmt.Errorf("timed out waiting for Volume %s restore (state=%q, restoreInitiated=%v, restoreRequired=%v)",
				volName, v.Status.State, v.Status.RestoreInitiated, v.Status.RestoreRequired)
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(interval):
		}
	}
}

func waitPVCBound(ctx context.Context, runner kubectlRunner, ns, name string, timeout, interval time.Duration) error {
	deadline := time.Now().Add(timeout)
	for {
		raw, err := runner.run(ctx, "", "-n", ns, "get", "pvc", name, "-o", "json")
		if err != nil {
			return fmt.Errorf("polling PVC %s/%s: %w", ns, name, err)
		}
		var pvc pvcObject
		if err := json.Unmarshal([]byte(raw), &pvc); err != nil {
			return fmt.Errorf("decoding PVC %s/%s: %w", ns, name, err)
		}
		if pvc.Status.Phase == "Bound" {
			return nil
		}
		if time.Now().After(deadline) {
			return fmt.Errorf("timed out waiting for PVC %s/%s to bind (phase=%q)", ns, name, pvc.Status.Phase)
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(interval):
		}
	}
}

func detectManifestsDir() string {
	cwd, err := os.Getwd()
	if err != nil {
		return ""
	}
	dir := cwd
	for {
		candidate := filepath.Join(dir, "modules", "noosphere", "taghmata", "nixidy", "manifests", "prod")
		if info, err := os.Stat(candidate); err == nil && info.IsDir() {
			return candidate
		}
		parent := filepath.Dir(dir)
		if parent == dir {
			return ""
		}
		dir = parent
	}
}

func parseCSVSet(raw string) map[string]bool {
	out := make(map[string]bool)
	for _, part := range strings.Split(raw, ",") {
		part = strings.TrimSpace(part)
		if part != "" {
			out[part] = true
		}
	}
	return out
}

func runCLI(ctx context.Context, args []string, runner kubectlRunner, stdout, stderr io.Writer) error {
	fs := flag.NewFlagSet("longhorn-restore", flag.ContinueOnError)
	fs.SetOutput(stderr)

	var opts options
	var skipSC, filterNS, filterPVC string
	fs.StringVar(&opts.contextName, "context", "default", "kubectl context (passed as --context on every call)")
	fs.StringVar(&opts.kubeconfig, "kubeconfig", "", "optional kubeconfig path (e.g. /etc/rancher/rke2/rke2.yaml on terra)")
	fs.BoolVar(&opts.apply, "apply", false, "create Volumes, PVs, and PVCs (default is dry-run)")
	fs.BoolVar(&opts.printManifests, "print-manifests", false, "print generated Volume/PV/PVC YAML manifests")
	fs.StringVar(&opts.manifestsDir, "manifests-dir", detectManifestsDir(), "path to rendered prod manifests for RWX/StorageClass lookup (required for -apply)")
	fs.BoolVar(&opts.allBackups, "all-backups", false, "include backups whose PVC is not in -manifests-dir (requires -unmatched-access-mode)")
	fs.StringVar(&opts.unmatchedAccessMode, "unmatched-access-mode", "", "explicit accessMode for backups not in -manifests-dir (ReadWriteOnce or ReadWriteMany; empty skips them)")
	fs.StringVar(&skipSC, "skip-storage-class", "longhorn-cnpg-strict-local", "comma-separated StorageClasses to skip")
	fs.StringVar(&opts.backupTarget, "backup-target", "default", "Longhorn BackupTarget name in longhorn-system")
	fs.StringVar(&filterNS, "namespace", "", "comma-separated namespaces to include")
	fs.StringVar(&filterPVC, "pvc", "", "comma-separated namespace/pvcName entries to include")
	fs.IntVar(&opts.concurrency, "concurrency", 2, "maximum volumes to restore in parallel under -apply")
	fs.DurationVar(&opts.waitTimeout, "wait-timeout", 30*time.Minute, "per-volume wait timeout for restore and PVC bind")
	opts.pollInterval = 5 * time.Second

	if err := fs.Parse(args); err != nil {
		return err
	}
	if fs.NArg() > 0 {
		return fmt.Errorf("unexpected positional arguments: %v", fs.Args())
	}
	if opts.unmatchedAccessMode != "" && opts.unmatchedAccessMode != "ReadWriteOnce" && opts.unmatchedAccessMode != "ReadWriteMany" {
		return fmt.Errorf("invalid -unmatched-access-mode %q (want ReadWriteOnce or ReadWriteMany)", opts.unmatchedAccessMode)
	}

	opts.skipStorageClass = parseCSVSet(skipSC)
	opts.filterNamespaces = parseCSVSet(filterNS)
	opts.filterPVCs = parseCSVSet(filterPVC)

	if opts.manifestsDir != "" {
		pvcs, err := loadManifestPVCs(opts.manifestsDir)
		if err != nil {
			return fmt.Errorf("loading manifests from %s: %w", opts.manifestsDir, err)
		}
		opts.manifestPVCs = pvcs
	}
	if opts.apply && len(opts.manifestPVCs) == 0 {
		return errors.New("refusing -apply: no rendered manifests loaded (-manifests-dir is required so RWX vs RWO accessModes are known)")
	}

	if runner == nil {
		runner = &execKubectl{contextName: opts.contextName, kubeconfig: opts.kubeconfig}
	}

	st, err := fetchClusterState(ctx, runner, opts.backupTarget)
	if err != nil {
		return err
	}

	items := buildPlan(st, opts)
	printPlan(stdout, st, items, opts)
	return executePlan(ctx, runner, st, items, opts, stdout)
}

func main() {
	if err := runCLI(context.Background(), os.Args[1:], nil, os.Stdout, os.Stderr); err != nil {
		if errors.Is(err, flag.ErrHelp) {
			os.Exit(0)
		}
		fmt.Fprintf(os.Stderr, "longhorn-restore: %v\n", err)
		os.Exit(1)
	}
}
