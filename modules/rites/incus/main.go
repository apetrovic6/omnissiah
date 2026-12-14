package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"os"
	"syscall"
	"time"
)

func main() {
	log.SetFlags(0)
	os.Exit(run(os.Args[1:]))
}

func run(args []string) int {
	flags := flag.NewFlagSet("incus-reconcile", flag.ContinueOnError)
	specPath := flags.String("spec", "", "path to the declarative JSON spec (required)")
	socket := flags.String("socket", "/var/lib/incus/unix.socket", "absolute Unix socket path")
	lockPath := flags.String("lock", "/run/incus-reconcile.lock", "flock file")
	metricsPath := flags.String("metrics-file", "/var/lib/node-exporter-textfile/incus-reconcile.prom", "Prometheus textfile path")
	dryRun := flags.Bool("dry-run", false, "report drift and planned writes without changing Incus or publishing metrics")
	if err := flags.Parse(args); err != nil {
		if errors.Is(err, flag.ErrHelp) {
			return 0
		}
		return 1
	}
	if *specPath == "" || flags.NArg() != 0 {
		flags.Usage()
		return 1
	}

	lock, err := os.OpenFile(*lockPath, os.O_CREATE|os.O_RDWR, 0600)
	if err != nil {
		log.Print(err)
		return 1
	}
	defer lock.Close() // Closing this descriptor releases the lock, including on failure.
	for {
		err = syscall.Flock(int(lock.Fd()), syscall.LOCK_EX)
		if err != syscall.EINTR {
			break
		}
	}
	if err != nil {
		log.Printf("lock %s: %v", *lockPath, err)
		return 1
	}

	start := time.Now()
	ctx, cancel := context.WithTimeout(context.Background(), 4*time.Minute+30*time.Second)
	defer cancel()
	s, err := readSpec(*specPath)
	r := reconciler{dryRun: *dryRun}
	if err == nil {
		r.client, err = newClient(*socket)
		if err == nil {
			defer r.client.http.CloseIdleConnections()
			err = r.reconcile(ctx, s)
		}
	}
	if err != nil {
		log.Print(err)
	}
	status := 0
	if err != nil {
		status = 1
	}
	if !*dryRun {
		if err := writeMetrics(*metricsPath, s, r.result, start, status); err != nil {
			log.Printf("write metrics: %v", err)
			return 1
		}
	}
	return status
}

func readSpec(path string) (spec, error) {
	f, err := os.Open(path)
	if err != nil {
		return spec{}, err
	}
	defer f.Close()
	var s spec
	d := json.NewDecoder(f)
	d.DisallowUnknownFields()
	if err := d.Decode(&s); err != nil {
		return spec{}, fmt.Errorf("read spec %s: %w", path, err)
	}
	if err := d.Decode(new(json.RawMessage)); err != io.EOF {
		return spec{}, fmt.Errorf("read spec %s: expected one JSON object", path)
	}
	return s, s.validate()
}
