package main

import (
	"bufio"
	"fmt"
	"log"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"
)

const successMetric = "incus_reconcile_last_success_timestamp_seconds"

type observation struct {
	drifts    map[string]map[string]bool
	unmanaged int
	pools     map[string]poolSpace
}

func (o *observation) drift(instance, category string) {
	if o.drifts == nil {
		o.drifts = make(map[string]map[string]bool)
	}
	if o.drifts[instance] == nil {
		o.drifts[instance] = make(map[string]bool)
	}
	if !o.drifts[instance][category] {
		o.drifts[instance][category] = true
		log.Printf("instance %s: drift: %s", instance, category)
	}
}

func writeMetrics(path string, s spec, o observation, start time.Time, status int) error {
	now := time.Now()
	var b strings.Builder
	header := func(name, help string) {
		fmt.Fprintf(&b, "# HELP %s %s\n# TYPE %s gauge\n", name, help, name)
	}
	if status == 0 {
		header("incus_reconcile_instance_drifted", "Whether a declared instance has unacted-on drift.")
		for _, name := range sortedKeys(s.Instances) {
			value := 0
			if len(o.drifts[name]) != 0 {
				value = 1
			}
			fmt.Fprintf(&b, "incus_reconcile_instance_drifted{instance=%s} %d\n", label(name), value)
		}
		header("incus_reconcile_drift_info", "Active report-only drift by instance and category.")
		for _, name := range sortedKeys(o.drifts) {
			for _, category := range sortedKeys(o.drifts[name]) {
				fmt.Fprintf(&b, "incus_reconcile_drift_info{instance=%s,category=%s} 1\n", label(name), label(category))
			}
		}
		header("incus_reconcile_managed_instances", "Number of declared Nix-managed instances.")
		fmt.Fprintf(&b, "incus_reconcile_managed_instances %d\n", len(s.Instances))
		header("incus_reconcile_unmanaged_instances", "Number of live instances not owned by Nix.")
		fmt.Fprintf(&b, "incus_reconcile_unmanaged_instances %d\n", o.unmanaged)
		header("incus_reconcile_pool_total_bytes", "Total bytes in referenced Incus storage pool.")
		for _, pool := range sortedKeys(o.pools) {
			fmt.Fprintf(&b, "incus_reconcile_pool_total_bytes{pool=%s} %d\n", label(pool), o.pools[pool].Total)
		}
		header("incus_reconcile_pool_used_bytes", "Used bytes in referenced Incus storage pool.")
		for _, pool := range sortedKeys(o.pools) {
			fmt.Fprintf(&b, "incus_reconcile_pool_used_bytes{pool=%s} %d\n", label(pool), o.pools[pool].Used)
		}
	}
	success := now.Unix()
	if status != 0 {
		var err error
		success, err = previousSuccess(path)
		if err != nil {
			return err
		}
	}
	header("incus_reconcile_last_run_timestamp_seconds", "Unix timestamp when the last reconcile finished.")
	fmt.Fprintf(&b, "incus_reconcile_last_run_timestamp_seconds %d\n", now.Unix())
	header(successMetric, "Unix timestamp of the last successful reconcile (0 if none).")
	fmt.Fprintf(&b, "%s %d\n", successMetric, success)
	header("incus_reconcile_last_exit_status", "Exit status of the last reconcile (0 means success).")
	fmt.Fprintf(&b, "incus_reconcile_last_exit_status %d\n", status)
	header("incus_reconcile_duration_seconds", "Wall-clock duration of the last reconcile.")
	fmt.Fprintf(&b, "incus_reconcile_duration_seconds %.6f\n", now.Sub(start).Seconds())

	f, err := os.CreateTemp(filepath.Dir(path), ".incus-reconcile-*.tmp")
	if err != nil {
		return err
	}
	defer os.Remove(f.Name())
	if err := f.Chmod(0644); err != nil {
		f.Close()
		return err
	}
	_, err = f.WriteString(b.String())
	closeErr := f.Close()
	if err != nil {
		return err
	}
	if closeErr != nil {
		return closeErr
	}
	return os.Rename(f.Name(), path)
}

func previousSuccess(path string) (int64, error) {
	f, err := os.Open(path)
	if os.IsNotExist(err) {
		return 0, nil
	}
	if err != nil {
		return 0, err
	}
	defer f.Close()
	lines := bufio.NewScanner(f)
	for lines.Scan() {
		if value, ok := strings.CutPrefix(lines.Text(), successMetric+" "); ok {
			return strconv.ParseInt(value, 10, 64)
		}
	}
	return 0, lines.Err()
}

// Prometheus label escaping is narrower than Go's quoted strings.
var labelEscapes = strings.NewReplacer(`\`, `\\`, `"`, `\"`, "\n", `\n`)

func label(s string) string { return `"` + labelEscapes.Replace(s) + `"` }
