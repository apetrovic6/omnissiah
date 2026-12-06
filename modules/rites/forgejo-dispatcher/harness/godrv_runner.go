//go:build harness

package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"syscall"
)

type harnessStep struct {
	Action       string          `json:"action"`
	Advance      float64         `json:"advance"`
	Pause        *bool           `json:"pause"`
	HostPause    *bool           `json:"host_pause"`
	Pat          *string         `json:"pat"`
	SlotState    map[string]any  `json:"slot_state"`
	ForgePatches map[string]any  `json:"forge_patches"`
	PoolsRewrite json.RawMessage `json:"pools_rewrite"`
}

type harnessScenario struct {
	Slot           string                    `json:"slot"`
	Machine        string                    `json:"machine"`
	VMDeadline     int64                     `json:"vm_deadline"`
	UntrustedLimit int64                     `json:"untrusted_limit"`
	Remote         bool                      `json:"remote"`
	TrustedJobs    bool                      `json:"trusted_jobs"`
	TrustedEgress  bool                      `json:"trusted_egress"`
	Pools          json.RawMessage           `json:"pools"`
	Pat            *string                   `json:"pat"`
	TrustSources   map[string]string         `json:"trust_sources"`
	InitialStates  map[string]any            `json:"initial_states"`
	PeerStates     map[string]map[string]any `json:"peer_states"`
	Steps          []harnessStep             `json:"steps"`
}

type stepResult struct {
	Outcome string   `json:"outcome"`
	Sleep   float64  `json:"sleep"`
	Logs    []string `json:"logs"`
}

func runScenarioMain() int {
	if os.Getenv("HARNESS_UNICODE_SWEEP") == "1" {
		runUnicodeSweep()
		return 0
	}

	scenFile := os.Getenv("HARNESS_SCENARIO_FILE")
	workDir := os.Getenv("HARNESS_WORK_DIR")
	fakeSlotctl := os.Getenv("HARNESS_FAKE_SLOTCTL")
	slotctlStateFile := os.Getenv("HARNESS_SLOTCTL_STATE")
	forgeControlURL := os.Getenv("HARNESS_FORGE_URLS")
	controlEndpoint := os.Getenv("HARNESS_CONTROL_URL")

	rawScen, err := os.ReadFile(scenFile)
	if err != nil {
		panic(err)
	}
	var scen harnessScenario
	if err := json.Unmarshal(rawScen, &scen); err != nil {
		panic(err)
	}
	var forgeURLs map[string]string
	if err := json.Unmarshal([]byte(forgeControlURL), &forgeURLs); err != nil {
		panic(err)
	}

	slot := scen.Slot
	if slot == "" {
		slot = defaultSlot
	}
	machine := scen.Machine
	if machine == "" {
		machine = defaultMachine
	}
	if err := configure(slot, machine); err != nil {
		panic(err)
	}
	id := currentSlot

	stateDir := filepath.Join(workDir, "state")
	claimRoot := filepath.Join(workDir, "claims")
	sourcesDir := filepath.Join(workDir, "sources")
	pauseFile := filepath.Join(workDir, "pause")
	hostPauseFile := filepath.Join(workDir, "host-pause")
	poolsFile := filepath.Join(workDir, "pools.json")
	for _, d := range []string{stateDir, claimRoot, sourcesDir} {
		_ = os.MkdirAll(d, 0o700)
	}

	writePools := func(p json.RawMessage) {
		_ = os.WriteFile(poolsFile, p, 0o600)
	}
	writePools(scen.Pools)

	for name, val := range scen.TrustSources {
		_ = os.WriteFile(filepath.Join(sourcesDir, name), []byte(val), 0o600)
	}
	patFile := filepath.Join(workDir, "pat")
	if scen.Pat != nil {
		_ = os.WriteFile(patFile, []byte(*scen.Pat), 0o600)
	}

	for fname, obj := range scen.InitialStates {
		if _, err := os.Stat(filepath.Join(stateDir, fname)); err == nil {
			continue
		}
		b, _ := json.Marshal(obj)
		_ = os.WriteFile(filepath.Join(stateDir, fname), b, 0o600)
	}

	stateDirs := map[string]string{slot: stateDir}
	for peerSlot, files := range scen.PeerStates {
		pdir := filepath.Join(workDir, "peer-"+peerSlot)
		_ = os.MkdirAll(pdir, 0o700)
		stateDirs[peerSlot] = pdir
		for fname, obj := range files {
			b, _ := json.Marshal(obj)
			_ = os.WriteFile(filepath.Join(pdir, fname), b, 0o600)
		}
	}

	lockPath := filepath.Join(stateDir, "state.lock")
	lockFD, err := syscall.Open(lockPath, syscall.O_CREAT|syscall.O_RDWR|syscall.O_NOFOLLOW|syscall.O_CLOEXEC, 0o600)
	if err != nil {
		panic(err)
	}
	defer syscall.Close(lockFD)
	_ = syscall.Flock(lockFD, syscall.LOCK_EX|syscall.LOCK_NB)

	var logs bytes.Buffer
	logWriter = &logs

	now := 0.0
	monoFn := func() float64 { return now }
	wallFn := func() float64 { return 1_800_000_000 + now }

	var disp *Dispatcher
	buildDispatcher := func() error {
		pools, err := loadPools(poolsFile)
		if err != nil {
			return err
		}
		var holdPtr *int
		if !scen.Remote {
			holdPtr = &lockFD
		}
		cmdSlot := &CommandSlot{
			Command:  []string{fakeSlotctl},
			Identity: &id,
			LockFD:   holdPtr,
			Remote:   scen.Remote,
		}
		var tr *Trust
		if scen.TrustedJobs {
			tr = &Trust{Sources: sourcesDir}
		}
		vmd := scen.VMDeadline
		if vmd == 0 {
			vmd = 11820
		}
		ul := scen.UntrustedLimit
		if ul == 0 {
			ul = 5400
		}
		var qs []*Queue
		for _, pool := range pools {
			st, err := loadStore(stateDir, pool.StateFile, slot)
			if err != nil {
				return err
			}
			q, err := newQueue(
				&Forgejo{
					Pool:     pool,
					PatFile:  patFile,
					SlotName: slot,
					BaseURL:  forgeURLs[pool.Forge],
				},
				cmdSlot,
				st,
				newClaims(claimRoot, stateDirs, pool, slot),
				QueueOptions{
					Monotonic:      monoFn,
					Wall:           wallFn,
					VMDeadline:     vmd,
					UntrustedLimit: ul,
					Trust:          tr,
					TrustedEgress:  scen.TrustedEgress,
				},
			)
			if err != nil {
				return err
			}
			qs = append(qs, q)
		}
		d, err := newDispatcher(qs, DispatcherOptions{
			Monotonic: monoFn,
			Pause:     pauseFile,
			HostPause: hostPauseFile,
		})
		if err != nil {
			return err
		}
		disp = d
		return nil
	}

	classifyErr := func(err error) string {
		if err == nil {
			return "ok"
		}
		var stErr *StateError
		if errors.As(err, &stErr) {
			return "error:StateError:" + stErr.Error()
		}
		var slErr *SlotError
		if errors.As(err, &slErr) {
			return "error:SlotError:" + slErr.Error()
		}
		var apiErr *APIError
		if errors.As(err, &apiErr) {
			return "error:ApiError:" + apiErr.Error()
		}
		return "error:Other:" + err.Error()
	}

	notifyStep := func(stepIdx int, patches map[string]any) {
		body, _ := json.Marshal(map[string]any{"step": stepIdx, "patches": patches})
		resp, err := http.Post(controlEndpoint+"/__step", "application/json", bytes.NewReader(body))
		if err != nil {
			panic(err)
		}
		_ = resp.Body.Close()
	}

	var results []stepResult
	notifyStep(-1, nil)
	if err := buildDispatcher(); err != nil {
		results = append(results, stepResult{
			Outcome: classifyErr(err),
			Logs:    splitLogLines(logs.String()),
		})
		out, _ := json.Marshal(results)
		_, _ = os.Stdout.Write(out)
		return 0
	}

	for idx, step := range scen.Steps {
		notifyStep(idx, step.ForgePatches)
		logs.Reset()
		now += step.Advance
		if step.Pause != nil {
			if *step.Pause {
				_ = os.WriteFile(pauseFile, nil, 0o600)
			} else {
				_ = os.Remove(pauseFile)
			}
		}
		if step.HostPause != nil {
			if *step.HostPause {
				_ = os.WriteFile(hostPauseFile, nil, 0o600)
			} else {
				_ = os.Remove(hostPauseFile)
			}
		}
		if step.Pat != nil {
			if *step.Pat == "__DELETE__" {
				_ = os.Remove(patFile)
			} else {
				_ = os.WriteFile(patFile, []byte(*step.Pat), 0o600)
			}
		}
		if len(step.PoolsRewrite) > 0 {
			writePools(step.PoolsRewrite)
		}
		if step.SlotState != nil {
			curBytes, _ := os.ReadFile(slotctlStateFile)
			var cur map[string]any
			_ = json.Unmarshal(curBytes, &cur)
			for k, v := range step.SlotState {
				cur[k] = v
			}
			nb, _ := json.Marshal(cur)
			_ = os.WriteFile(slotctlStateFile, nb, 0o600)
		}

		res := stepResult{Outcome: "ok"}
		switch step.Action {
		case "withdraw":
			err := disp.Withdraw()
			res.Outcome = classifyErr(err)
		case "tick":
			w, err := disp.Tick()
			res.Sleep = w
			res.Outcome = classifyErr(err)
		case "restart":
			err := buildDispatcher()
			res.Outcome = classifyErr(err)
		case "check_removed_pools":
			pools, err := loadPools(poolsFile)
			if err == nil {
				err = checkRemovedPools(stateDir, pools, slot)
			}
			res.Outcome = classifyErr(err)
		}
		res.Logs = splitLogLines(logs.String())
		results = append(results, res)
	}

	out, _ := json.Marshal(results)
	_, _ = os.Stdout.Write(out)
	return 0
}

func runUnicodeSweep() {
	var ranges [][2]int
	inRange := false
	start := 0
	for cp := 0; cp <= 0x10FFFF; cp++ {
		if cp >= 0xD800 && cp <= 0xDFFF {
			if inRange {
				ranges = append(ranges, [2]int{start, cp - 1})
				inRange = false
			}
			continue
		}
		ok := handleOK(string(rune(cp)))
		if ok && !inRange {
			start = cp
			inRange = true
		} else if !ok && inRange {
			ranges = append(ranges, [2]int{start, cp - 1})
			inRange = false
		}
	}
	if inRange {
		ranges = append(ranges, [2]int{start, 0x10FFFF})
	}
	b, _ := json.Marshal(ranges)
	_, _ = os.Stdout.Write(b)
}

func splitLogLines(s string) []string {
	s = strings.TrimSuffix(s, "\n")
	if s == "" {
		return []string{}
	}
	return strings.Split(s, "\n")
}
