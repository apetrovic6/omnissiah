package main

import (
	"context"
	"fmt"
	"log"
	"net/http"
	"net/url"
	"slices"
	"strconv"
	"strings"
)

type instancePut struct {
	Architecture string                       `json:"architecture"`
	Config       map[string]string            `json:"config"`
	Devices      map[string]map[string]string `json:"devices"`
	Ephemeral    bool                         `json:"ephemeral"`
	Profiles     []string                     `json:"profiles"`
	Stateful     bool                         `json:"stateful"`
	Description  string                       `json:"description"`
}

type instanceIdentity struct {
	Name   string            `json:"name"`
	Config map[string]string `json:"config"`
}

type instance struct {
	instancePut
	Type            string                       `json:"type"`
	Status          string                       `json:"status"`
	ExpandedDevices map[string]map[string]string `json:"expanded_devices"`
}

type volumePut struct {
	Config      map[string]string `json:"config"`
	Description string            `json:"description"`
}

type volume struct {
	volumePut
	ContentType string   `json:"content_type"`
	UsedBy      []string `json:"used_by"`
}

type poolSpace struct {
	Total uint64 `json:"total"`
	Used  uint64 `json:"used"`
}

type reconciler struct {
	client *client
	dryRun bool
	result observation
}

func (r *reconciler) reconcile(ctx context.Context, s spec) error {
	var server struct {
		Environment struct {
			Clustered bool `json:"server_clustered"`
		} `json:"environment"`
	}
	if _, err := r.client.get(ctx, "/1.0", &server); err != nil {
		return err
	}
	if server.Environment.Clustered {
		return fmt.Errorf("reconciliation is supported only on a standalone Incus daemon")
	}
	var instances []instanceIdentity
	if _, err := r.client.get(ctx, "/1.0/instances?recursion=2", &instances); err != nil {
		return err
	}
	live := make(map[string]bool, len(instances))
	for _, v := range instances {
		managed := v.Config[ownerKey] == "nix"
		live[v.Name] = managed
		if !managed {
			r.result.unmanaged++
		} else if _, declared := s.Instances[v.Name]; !declared {
			r.result.drift(v.Name, "undeclared_instance")
		}
	}

	// A pool may be referenced for root disks alone, which don't need a custom volume listing.
	pools := make(map[string]bool)
	for _, vm := range s.Instances {
		for device, disk := range vm.Disks {
			pools[disk.Pool] = pools[disk.Pool] || device != "root"
		}
	}
	volumes := make(map[string]map[string]bool)
	r.result.pools = make(map[string]poolSpace, len(pools))
	for _, pool := range sortedKeys(pools) {
		var resources struct {
			Space poolSpace `json:"space"`
		}
		if _, err := r.client.get(ctx, poolPath(pool)+"/resources", &resources); err != nil {
			return err
		}
		r.result.pools[pool] = resources.Space
		if pools[pool] {
			var custom []struct {
				Name string `json:"name"`
			}
			if _, err := r.client.get(ctx, customVolumesPath(pool)+"?recursion=1", &custom); err != nil {
				return err
			}
			names := make(map[string]bool, len(custom))
			for _, vol := range custom {
				names[vol.Name] = true
			}
			volumes[pool] = names
		}
	}

	for _, name := range sortedKeys(s.Instances) {
		vm := s.Instances[name]
		managed, exists := live[name]
		var err error
		switch {
		case !exists:
			err = r.create(ctx, name, vm, volumes)
		case !managed:
			r.result.drift(name, "unmanaged_collision")
		default:
			err = r.update(ctx, name, vm, volumes)
		}
		if err != nil {
			return fmt.Errorf("instance %s: %w", name, err)
		}
	}
	return nil
}

func (r *reconciler) mutate(ctx context.Context, method, path, etag string, body any) error {
	if r.dryRun {
		log.Printf("dry run: %s %s", method, path)
		return nil
	}
	if err := r.client.write(ctx, method, path, etag, body); err != nil {
		return err
	}
	log.Printf("applied %s %s", method, path)
	return nil
}

type volumeChange struct {
	method, path, etag string
	body               any
}

// A preserved volume is usable only if owned by Nix, block-backed and not in
// use elsewhere. Missing volumes may be created only for a new instance.
func (r *reconciler) planVolume(ctx context.Context, instance, device string, disk diskSpec, exists, creating bool) (volumeChange, bool, error) {
	name := disk.volumeName(instance, device)
	path := customVolumePath(disk.Pool, name)
	if !exists {
		if !creating {
			r.result.drift(instance, "devices")
			return volumeChange{}, false, nil
		}
		body := struct {
			volumePut
			Name        string `json:"name"`
			Type        string `json:"type"`
			ContentType string `json:"content_type"`
		}{volumePut{Config: disk.volumeConfig()}, name, "custom", "block"}
		return volumeChange{http.MethodPost, customVolumesPath(disk.Pool), "", body}, true, nil
	}

	var live volume
	etag, err := r.client.get(ctx, path, &live)
	if err != nil {
		return volumeChange{}, false, err
	}
	if live.ContentType != "block" || live.Config[ownerKey] != "nix" || slices.ContainsFunc(live.UsedBy, func(used string) bool {
		return creating || !volumeUsedBy(used, instance)
	}) {
		r.result.drift(instance, "devices")
		return volumeChange{}, false, nil
	}
	if incusTrue(live.Config["zfs.reserve_space"]) != disk.ZFSReserveSpace ||
		(disk.ZFSBlocksize != nil && live.Config["zfs.blocksize"] != *disk.ZFSBlocksize) {
		r.result.drift(instance, "devices")
	}
	growth, safe := r.compareSize(instance, live.Config["size"], disk.Size)
	if growth {
		live.Config["size"] = disk.Size
		return volumeChange{http.MethodPut, path, etag, live.volumePut}, true, nil
	}
	return volumeChange{}, !creating || safe, nil
}

func volumeUsedBy(raw, instance string) bool {
	u, err := url.Parse(raw)
	if err != nil || u.Host != "" || u.Scheme != "" || u.Path != "/1.0/instances/"+instance {
		return false
	}
	project := u.Query().Get("project")
	return project == "" || project == "default"
}

func incusTrue(value string) bool {
	switch strings.ToLower(value) {
	case "true", "yes", "on", "1":
		return true
	}
	return false
}

// No size update is safe if Incus hasn't reported a positive current size.
func (r *reconciler) compareSize(name, current, desired string) (grow, notShrink bool) {
	live, err := parseSize(current)
	if err != nil {
		r.result.drift(name, "devices")
		return false, false
	}
	want, _ := parseSize(desired) // All desired sizes were validated before querying Incus.
	if want < live {
		r.result.drift(name, "disk_shrink")
		return false, false
	}
	return want > live, true
}

func (r *reconciler) create(ctx context.Context, name string, vm instanceSpec, volumes map[string]map[string]bool) error {
	var changes []volumeChange
	for _, device := range sortedKeys(vm.Disks) {
		if device == "root" {
			continue
		}
		disk := vm.Disks[device]
		change, safe, err := r.planVolume(ctx, name, device, disk, volumes[disk.Pool][disk.volumeName(name, device)], true)
		if err != nil || !safe {
			return err
		}
		if change.method != "" {
			changes = append(changes, change)
		}
	}
	// Verify every preserved disk before creating or growing any volume for this instance.
	for _, change := range changes {
		if err := r.mutate(ctx, change.method, change.path, change.etag, change.body); err != nil {
			return err
		}
	}
	body := struct {
		instancePut
		Name   string            `json:"name"`
		Type   string            `json:"type"`
		Source map[string]string `json:"source"`
	}{vm.writable(name), name, vm.incusType(), map[string]string{"type": "none"}}
	return r.mutate(ctx, http.MethodPost, "/1.0/instances", "", body)
}

func (r *reconciler) update(ctx context.Context, name string, vm instanceSpec, volumes map[string]map[string]bool) error {
	path := instancePath(name)
	var live instance
	etag, err := r.client.get(ctx, path, &live)
	if err != nil {
		return err
	}
	// Ownership might have changed since the list request.
	if live.Config[ownerKey] != "nix" {
		r.result.drift(name, "unmanaged_collision")
		return nil
	}

	desired := vm.writable(name)
	typeMatches := live.Type == vm.incusType()
	if !typeMatches {
		r.result.drift(name, "type")
	}
	if !slices.Equal(live.Profiles, desired.Profiles) || live.Description != desired.Description || live.Ephemeral {
		r.result.drift(name, "config")
	}
	for k, want := range desired.Config {
		if live.Config[k] != want {
			r.reportConfig(name, k)
		}
	}
	for k, current := range live.Config {
		if _, declared := desired.Config[k]; !declared && current != "" && k != pendingRunKey &&
			!strings.HasPrefix(k, "volatile.") && !strings.HasPrefix(k, "image.") {
			r.reportConfig(name, k)
		}
	}
	for device, want := range desired.Devices {
		if want["type"] != "nic" {
			continue
		}
		dev := live.Devices[device]
		if dev["type"] != "nic" || !strings.EqualFold(dev["hwaddr"], want["hwaddr"]) ||
			dev["parent"] != want["parent"] || dev["nictype"] != want["nictype"] {
			r.result.drift(name, "mac")
		}
		for k, v := range dev {
			if _, declared := want[k]; (!declared && v != "") || (k == "name" && v != device) {
				r.result.drift(name, "devices")
			}
		}
	}
	for _, devices := range []map[string]map[string]string{live.Devices, live.ExpandedDevices} {
		for d := range devices {
			if _, declared := desired.Devices[d]; !declared {
				r.result.drift(name, "devices")
			}
		}
	}

	// GET decoded an owned copy of the complete writable state. Change only
	// the approved keys in that copy; PUT replaces, rather than merges, maps.
	changed := false
	if typeMatches {
		if changed, err = r.updateLimits(ctx, name, path, &live, desired.Config); err != nil {
			return err
		}
	}
	for _, device := range sortedKeys(vm.Disks) {
		disk := vm.Disks[device]
		dev, want := live.Devices[device], desired.Devices[device]
		if dev["boot.priority"] != want["boot.priority"] {
			r.result.drift(name, "boot")
		}
		if !sameDisk(dev, want) {
			r.result.drift(name, "devices")
			continue // Name alone does not identify a safe resize or I/O target.
		}
		limits := disk.IOLimits.values()
		for k, v := range dev {
			_, mutable := limits[k]
			if !mutable && k != "boot.priority" && !(device == "root" && k == "size") && want[k] != v {
				r.result.drift(name, "devices")
			}
		}
		if !typeMatches {
			continue
		}
		if device == "root" {
			if grow, _ := r.compareSize(name, dev["size"], disk.Size); grow {
				dev["size"] = disk.Size
				changed = true
			}
		} else {
			change, safe, err := r.planVolume(ctx, name, device, disk, volumes[disk.Pool][disk.volumeName(name, device)], false)
			if err != nil {
				return err
			}
			if !safe {
				continue
			}
			if change.method != "" {
				if err := r.mutate(ctx, change.method, change.path, change.etag, change.body); err != nil {
					return err
				}
			}
		}
		// Incus gives limits.max* precedence and rejects a burst duration
		// without its burst. These are operator-owned keys, not ours to clear.
		if dev["limits.max"] != "" || dev["limits.max.burst"] != "" || dev["limits.max.burst.length"] != "" ||
			(dev["limits.read.burst.length"] != "" && limits["limits.read.burst"] == "") ||
			(dev["limits.write.burst.length"] != "" && limits["limits.write.burst"] == "") {
			continue
		}
		for k, v := range limits {
			if dev[k] == v {
				continue
			}
			if v == "" {
				delete(dev, k)
			} else {
				dev[k] = v
			}
			changed = true
		}
	}
	if !changed {
		return nil
	}
	return r.mutate(ctx, http.MethodPut, path, etag, live.instancePut)
}

// pendingRunKey records the QEMU run during which CPU/memory increases were
// written to a running VM. Incus applies them when it next starts QEMU, which
// includes a reboot from inside the guest.
const pendingRunKey = "user.nix.limits-pending-run"

// updateLimits changes CPU and memory in live.Config. A stopped VM gets every
// change. A running VM gets increases now, effective at its next restart, and
// is reported as cpu_memory_pending_restart until that run has ended.
// Decreases (and limits that aren't plain numbers) wait for a stop, because
// Incus would try to remove CPUs or memory from the running guest.
// docs/manual.md "Incus CPU and memory changes".
func (r *reconciler) updateLimits(ctx context.Context, name, path string, live *instance, desired map[string]string) (bool, error) {
	keys := []string{"limits.cpu", "limits.memory"}
	stopped := live.Status == "Stopped"
	pending := live.Config[pendingRunKey]
	differs := slices.ContainsFunc(keys, func(k string) bool { return live.Config[k] != desired[k] })
	run := ""
	if !stopped && (pending != "" || differs) {
		var state struct {
			PID       int64  `json:"pid"`
			StartedAt string `json:"started_at"`
		}
		if _, err := r.client.get(ctx, path+"/state", &state); err != nil {
			return false, err
		}
		if state.PID > 0 && state.StartedAt != "" {
			run = fmt.Sprintf("%s pid %d", state.StartedAt, state.PID)
		}
	}

	changed := false
	// Without a known run, keep the marker rather than lose the pending restart.
	if pending != "" && (stopped || (run != "" && pending != run)) {
		delete(live.Config, pendingRunKey)
		pending = ""
		changed = true
	}
	for _, k := range keys {
		current, want := live.Config[k], desired[k]
		switch {
		case current == want:
		case stopped:
			live.Config[k] = want
			changed = true
		case run != "" && increases(k, current, want):
			live.Config[k] = want
			live.Config[pendingRunKey] = run
			pending = run
			changed = true
		default:
			r.result.drift(name, "cpu_memory_pending_stop")
		}
	}
	if pending != "" {
		r.result.drift(name, "cpu_memory_pending_restart")
	}
	return changed, nil
}

// increases reports whether want is a strictly larger plain CPU count or byte
// size than current. Anything else, such as a CPU pinning range, isn't.
func increases(key, current, want string) bool {
	if key == "limits.cpu" {
		c, errC := strconv.ParseUint(current, 10, 64)
		w, errW := strconv.ParseUint(want, 10, 64)
		return errC == nil && errW == nil && w > c
	}
	c, errC := parseSize(current)
	w, errW := parseSize(want)
	return errC == nil && errW == nil && w > c
}

func sameDisk(live, want map[string]string) bool {
	for _, k := range []string{"type", "pool", "path", "source", "source.project"} {
		if live[k] != want[k] {
			return false
		}
	}
	return true
}

func (r *reconciler) reportConfig(name, key string) {
	switch {
	case key == "limits.cpu" || key == "limits.memory":
		// These keys are handled separately, based on the actual run state.
	case strings.HasPrefix(key, "boot.") || key == "security.secureboot":
		r.result.drift(name, "boot")
	case key == "raw.qemu" || key == "raw.qemu.conf":
		r.result.drift(name, "devices")
	default:
		r.result.drift(name, "config")
	}
}
