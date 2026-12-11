package main

import (
	"cmp"
	"errors"
	"fmt"
	"math"
	"slices"
	"strings"
	"syscall"
	"time"
)

var processStart = time.Now()

func defaultMonotonic() float64 {
	return time.Since(processStart).Seconds()
}

func defaultWall() float64 {
	return float64(time.Now().UnixNano()) / 1e9
}

type trustVerdict struct {
	Name        string
	State       string // "pending", "delivered", "untrusted"
	Since       *float64
	Pickup      bool
	Unconfirmed bool
	PullRequest bool // delivered run is an owner PR: no trusted egress (ncps + RO sccache use the untrusted source)
}

type egressTracker struct {
	Name  string
	State string // "open", "refused", "pending"
	Error string
}

type stopRecord struct {
	Name string
	At   float64
}

type preStartRetry struct {
	Delay float64
	After float64
}

type preClaimKey struct {
	jobID int64
	runID int64
}

type policyGapEntry struct {
	gap   string
	until float64
}

// Queue manages one pool's API and durable registration lifecycle on this slot.
type Queue struct {
	API            *Forgejo
	Slot           *CommandSlot
	Store          *Store
	Claims         *Claims
	Pool           *Pool
	Monotonic      func() float64
	Wall           func() float64
	Trust          *Trust
	CredentialDir  string
	TrustedEgress  bool
	TrustedOnly    bool
	VMDeadline     int64
	UntrustedLimit int64

	egress           *egressTracker
	pinsAfter        float64
	pinsReady        bool
	pinsError        string
	lastOwner        int64
	lastAccount      int64
	hasIdentity      bool
	apiAfter         float64
	apiDelay         float64
	inventoryAfter   float64
	busyAfter        float64
	busyMisses       int
	wrongJobMisses   int
	observed         *string
	lastWaitingAt    float64
	stopQueued       *stopRecord
	resetPending     bool
	identityVerified bool
	deadlineLogged   bool
	verdict          *trustVerdict
	preStartRetries  map[string]preStartRetry
	// pushClasses maps a job id to "its run is a push to the default branch", probed once
	// per job through RunByID and cached for the job's lifetime. In-memory only: ordering
	// never outlives the process and never touches state.json.
	pushClasses  map[int64]bool
	pushProbeErr string
	// preClaimUntrusted caches immutable run-level rejections for --trusted-only slots so
	// queued untrusted PRs are not re-probed every tick. preClaimPolicyGaps caches failed live
	// repo policy checks for preClaimPolicyTTL seconds so broken repos neither spam the API nor
	// burn the per-tick probe budget and starve healthy repos.
	preClaimUntrusted  map[preClaimKey]bool
	preClaimPolicyGaps map[int64]policyGapEntry
	preClaimErrors     map[string]bool
}

type QueueOptions struct {
	Monotonic      func() float64
	Wall           func() float64
	VMDeadline     int64
	UntrustedLimit int64
	Trust          *Trust
	CredentialDir  string
	TrustedEgress  bool
	TrustedOnly    bool
}

func newQueue(api *Forgejo, slot *CommandSlot, store *Store, claims *Claims, opts QueueOptions) (*Queue, error) {
	if opts.TrustedOnly && opts.Trust == nil {
		return nil, newStateError("trusted-only slot requires --trusted-jobs")
	}
	mono := opts.Monotonic
	if mono == nil {
		mono = defaultMonotonic
	}
	wall := opts.Wall
	if wall == nil {
		wall = defaultWall
	}
	api.Monotonic = mono
	id := slot.identity()
	api.SlotName = id.Slot

	credDir := opts.CredentialDir
	if credDir == "" && opts.Trust != nil {
		credDir = opts.Trust.Sources
	}
	q := &Queue{
		API:                api,
		Slot:               slot,
		Store:              store,
		Claims:             claims,
		Pool:               api.Pool,
		Monotonic:          mono,
		Wall:               wall,
		Trust:              opts.Trust,
		CredentialDir:      credDir,
		TrustedEgress:      opts.TrustedEgress,
		TrustedOnly:        opts.TrustedOnly,
		VMDeadline:         opts.VMDeadline,
		UntrustedLimit:     opts.UntrustedLimit,
		preStartRetries:    make(map[string]preStartRetry),
		pushClasses:        make(map[int64]bool),
		preClaimUntrusted:  make(map[preClaimKey]bool),
		preClaimPolicyGaps: make(map[int64]policyGapEntry),
		preClaimErrors:     make(map[string]bool),
	}

	if err := q.Claims.Recover(store); err != nil {
		return nil, err
	}

	if store.Data.TrustIDs != nil {
		keep := make(map[string]int64)
		changed := false
		for login, account := range store.Data.TrustIDs {
			if q.Pool.TrustUsers[login] {
				keep[login] = account
			} else {
				changed = true
			}
		}
		if changed {
			if err := store.Save(StorePatch{SetTrustIDs: true, TrustIDs: keep}); err != nil {
				return nil, err
			}
		}
	}

	if q.Trust == nil && (len(q.Pool.TrustRepos) > 0 || len(q.Pool.TrustUsers) > 0) {
		q.log("trust allowlist configured but trusted jobs are off; no run gets CI upload credentials")
	}
	return q, nil
}

func (q *Queue) slotName() string {
	return q.Slot.identity().Slot
}

func (q *Queue) vmUnit() string {
	return q.Slot.identity().VM
}

func (q *Queue) log(message string) {
	logMsg(q.slotName(), q.Pool, message)
}

func (q *Queue) apiFailed(err error) {
	q.apiDelay = min(60, max(poll, 2*q.apiDelay))
	q.apiAfter = q.Monotonic() + q.apiDelay
	q.log(err.Error())
}

func (q *Queue) apiOK() {
	q.apiAfter = 0
	q.apiDelay = 0
}

func isAPIError(err error) bool {
	var apiErr *APIError
	var httpErr *HTTPError
	return errors.As(err, &apiErr) || errors.As(err, &httpErr)
}

func unknownRun(snapshot Snapshot, active *ActiveState) bool {
	return snapshot.Run != nil && (active == nil || *snapshot.Run != active.Name)
}

func (q *Queue) Withdraw() error {
	// A previous delivery is not this dispatcher's verdict.
	snapshot, err := q.Slot.Observe()
	if err != nil {
		return err
	}
	if unknownRun(snapshot, q.Store.Data.Active) {
		if snapshot.VMIdle && snapshot.AgainIdle {
			return nil // The idle reconciliation pass will scrub this run.
		}
		return newSlotError("live or pending VM has an unknown slot run; refusing slot reuse")
	}
	if !snapshot.VMIdle {
		if err := q.beginRevalidation(); err != nil {
			return err
		}
	}
	return q.Slot.Withdraw(snapshot.Run)
}

func (q *Queue) Monitor() (float64, error) {
	now := q.Monotonic()
	active := q.Store.Data.Active
	if active != nil && q.verdict != nil && q.verdict.State == "untrusted" {
		if active.Trusted != nil {
			if err := q.stop("previously trusted job failed revalidation"); err != nil {
				return 0, err
			}
			return poll, nil
		}
		if q.TrustedOnly {
			if err := q.stop("trusted-only slot resolved job as untrusted"); err != nil {
				return 0, err
			}
			return poll, nil
		}
	}
	if err := q.beginRevalidation(); err != nil {
		return 0, err
	}
	remaining := q.untilUntrustedLimit()
	if remaining <= 0 {
		reason := fmt.Sprintf("untrusted job reached its %d min limit", q.UntrustedLimit/60)
		if q.revalidating() {
			reason = "trust revalidation timed out"
		}
		if err := q.stop(reason); err != nil {
			return 0, err
		}
		return poll, nil
	}
	if now >= q.busyAfter {
		queuedAt := *q.Store.Data.Active.QueuedAt
		interval := float64(busyPoll)
		if q.Wall()-queuedAt < busyFastWindow {
			interval = busyPollFast
		}
		if q.resolving() {
			interval = poll // Deliver soon after pickup: builds before delivery aren't uploaded.
		}
		q.busyAfter = now + interval
		err := q.API.Within(remaining, func() error {
			_, rerr := q.remote(false)
			return rerr
		})
		if err != nil {
			if isAPIError(err) {
				q.busyMisses = 0
				q.log(err.Error())
			} else {
				return 0, err
			}
		}
	}
	active = q.Store.Data.Active
	if q.verdict != nil && q.verdict.State == "untrusted" && active != nil {
		if active.Trusted != nil {
			// Do not grant another recovery window if the dispatcher dies while stopping the VM.
			nowWall := q.Wall()
			if active.RevalidateBy != nil && *active.RevalidateBy > nowWall {
				updated := active.clone()
				updated.RevalidateBy = &nowWall
				if err := q.Store.Save(StorePatch{SetActive: true, Active: updated}); err != nil {
					return 0, err
				}
			}
			if err := q.stop("previously trusted job failed revalidation"); err != nil {
				return 0, err
			}
			return poll, nil
		}
		if q.TrustedOnly {
			if err := q.stop("trusted-only slot resolved job as untrusted"); err != nil {
				return 0, err
			}
			return poll, nil
		}
	}
	wait := min(float64(poll), q.busyAfter-q.Monotonic(), q.untilUntrustedLimit())
	return max(0, wait), nil
}

func (q *Queue) beginRevalidation() error {
	active := q.Store.Data.Active
	if q.revalidating() && active.RevalidateBy == nil {
		updated := active.clone()
		deadline := q.Wall() + trustDeadline
		updated.RevalidateBy = &deadline
		return q.Store.Save(StorePatch{SetActive: true, Active: updated})
	}
	return nil
}

func (q *Queue) revalidating() bool {
	active := q.Store.Data.Active
	return q.Trust != nil && active != nil && active.Trusted != nil &&
		(q.verdict == nil || q.verdict.State == "pending")
}

func (q *Queue) untilUntrustedLimit() float64 {
	active := q.Store.Data.Active
	if q.verdict != nil && q.verdict.Name == active.Name && q.verdict.State == "delivered" {
		return math.Inf(1)
	}
	if q.revalidating() {
		return *active.RevalidateBy - q.Wall()
	}
	// If the forge never reports pickup, the start time is the safe
	// fallback; a broken API must not grant the longer trusted budget.
	base := *active.QueuedAt
	if active.PickedUpAt != nil {
		base = *active.PickedUpAt
	}
	return base + float64(q.UntrustedLimit) - q.Wall()
}

func (q *Queue) IdleJobs() ([]JobRow, bool, error) {
	if q.Monotonic() >= q.apiAfter {
		jobs, err := q.remote(true)
		if err != nil {
			if isAPIError(err) {
				q.apiFailed(err)
				return nil, false, nil
			}
			return nil, false, err
		}
		return jobs, true, nil
	}
	return nil, false, nil
}

func (q *Queue) local() (bool, error) {
	idle, _, err := q.localState()
	return idle, err
}

func (q *Queue) localState() (bool, bool, error) {
	active := q.Store.Data.Active
	// One slotctl call reads the VM, each support unit, then the VM again.
	snapshot, err := q.Slot.Observe()
	if err != nil {
		return false, false, err
	}
	if !snapshot.VMIdle {
		if unknownRun(snapshot, active) {
			return false, snapshot.Paused, newSlotError("live or pending VM has an unknown slot run; refusing slot reuse")
		}
		if active == nil || active.Phase != "start" {
			return false, snapshot.Paused, newSlotError("VM is live or has a pending job without a recorded start; refusing slot reuse")
		}
		if snapshot.Run == nil || *snapshot.Run != active.Name {
			return false, snapshot.Paused, newSlotError("live VM has no matching slot run; refusing slot reuse")
		}
		if q.observed == nil || *q.observed != active.Name {
			obs := active.Name
			q.observed = &obs
			q.deadlineLogged = false
			q.busyAfter = 0
			q.busyMisses = 0
			q.wrongJobMisses = 0
			q.lastWaitingAt = *active.QueuedAt
			q.log(fmt.Sprintf("monitoring VM for runner %d; systemd owns its deadline", active.Runner.ID))
		}
		if q.Wall() >= *active.QueuedAt+float64(q.VMDeadline) && !q.deadlineLogged {
			q.deadlineLogged = true
			q.log("VM is still busy past its recorded deadline estimate; inspect the systemd unit")
		}
		return false, snapshot.Paused, nil
	}

	residual := snapshot.Residual()
	if len(residual) > 0 {
		if snapshot.AgainIdle {
			if err := q.Slot.StopSupport(residual); err != nil {
				return false, snapshot.Paused, err
			}
		}
		return false, snapshot.Paused, newSlotError("waiting for slot support units to stop")
	}

	// Re-observed after inspecting support units, also before any destructive cleanup
	// (and slotctl's scrub checks the VM once more).
	idle, result := snapshot.AgainIdle, snapshot.AgainResult
	if !idle {
		return false, snapshot.Paused, newSlotError("VM state changed during reconciliation; waiting before slot cleanup")
	}
	if unknownRun(snapshot, active) {
		q.log("scrubbing idle slot with unknown run marker")
	}
	if err := q.Slot.Scrub(snapshot.Run); err != nil {
		return false, snapshot.Paused, err
	}
	q.verdict = nil
	q.egress = nil
	q.wrongJobMisses = 0

	if result == "success" {
		q.resetPending = false
	} else {
		if active != nil && active.Phase == "start" {
			// First idle pass for this slot run. Only the expected outcome of OUR cancellation stop
			// is cleared: a guest cancelled mid-boot ignores the ACPI powerdown and ends failed/timeout
			// once TimeoutStopSec escalates. Anything else (preflight refusals, signals, OOM,
			// RuntimeMaxSec), and anything after a dispatcher restart (stopQueued is in memory only),
			// stays failed for inspection and alerting.
			q.resetPending = result == "timeout" && q.stopQueued != nil && q.stopQueued.Name == active.Name
			if !q.resetPending {
				q.log(fmt.Sprintf("slot ended %s; left failed for inspection", result))
			}
		}
		if q.resetPending {
			// Not fatal: retried on the next idle pass until Result is success again.
			if err := q.Slot.ResetFailed(); err != nil {
				var slotErr *SlotError
				if errors.As(err, &slotErr) {
					q.log(slotErr.Error())
				} else {
					return false, snapshot.Paused, err
				}
			} else {
				q.resetPending = false
				q.log(fmt.Sprintf("reset %s after its cancellation stop timed out", q.vmUnit()))
			}
		}
	}

	if active == nil || active.Phase == "cleanup" || active.Phase == "release" {
		return true, snapshot.Paused, nil
	}
	if active.Phase == "intent" {
		nextAmb := make(map[string]AmbiguousIntent, len(q.Store.Data.Ambiguous)+1)
		for k, v := range q.Store.Data.Ambiguous {
			nextAmb[k] = v.clone()
		}
		nextAmb[active.Handle] = AmbiguousIntent{Name: active.Name, Runners: nil}
		if err := q.Store.Save(StorePatch{
			SetActive:    true,
			Active:       nil,
			SetAmbiguous: true,
			Ambiguous:    nextAmb,
		}); err != nil {
			return false, snapshot.Paused, err
		}
		q.log(fmt.Sprintf("registration outcome unresolved for %s; searching owned runners by exact name", active.Name))
	} else if active.Phase == "registered" {
		rel := active.clone()
		rel.Phase = "release"
		if err := q.Store.Save(StorePatch{SetActive: true, Active: rel}); err != nil {
			return false, snapshot.Paused, err
		}
		q.log(fmt.Sprintf("VM start not submitted; local files scrubbed for unused runner %d", active.Runner.ID))
	} else {
		cleanup := &ActiveState{
			Handle:   active.Handle,
			Name:     active.Name,
			Runner:   active.clone().Runner,
			Phase:    "cleanup",
			QueuedAt: nil,
		}
		if err := q.Store.Save(StorePatch{SetActive: true, Active: cleanup}); err != nil {
			return false, snapshot.Paused, err
		}
		q.log(fmt.Sprintf("VM idle (%s); local files scrubbed for runner %d", result, active.Runner.ID))
	}
	return true, snapshot.Paused, nil
}

func (q *Queue) remote(idle bool) ([]JobRow, error) {
	data := q.Store.Data
	owner, account, err := q.API.Identify(data.OwnerID)
	if err != nil {
		return nil, err
	}
	q.lastOwner = owner
	q.lastAccount = account
	q.hasIdentity = true
	if !q.identityVerified {
		q.log(fmt.Sprintf("Forgejo PAT identity verified as %s", q.Pool.Login))
		q.identityVerified = true
	}
	if data.OwnerID == nil {
		if q.Monotonic() < q.inventoryAfter {
			return []JobRow{}, nil
		}
		inv, err := q.inventory()
		if err != nil {
			return nil, err
		}
		nameRe := q.Slot.identity().NameRe
		for _, row := range inv {
			if row.OwnerID == owner && matches(nameRe, row.Name) {
				return nil, newAPIError(fmt.Sprintf("%s absent but a dispatcher-named runner exists; reconcile before enabling dispatch", q.Pool.StateFile))
			}
		}
		if err := q.Store.Save(StorePatch{SetOwnerID: true, OwnerID: owner}); err != nil {
			return nil, err
		}
	}

	if idle && q.Trust != nil && !q.pinsReady && q.Monotonic() >= q.pinsAfter {
		q.pinsAfter = q.Monotonic() + busyPoll
		err := q.API.Within(q.API.reqTimeout(), func() error {
			_, perr := q.pinTrustUsers(account, true)
			return perr
		})
		if err != nil {
			if isAPIError(err) {
				if err.Error() != q.pinsError {
					q.log(fmt.Sprintf("startup trust pins incomplete: %s", err.Error()))
				}
				q.pinsError = err.Error()
			} else {
				return nil, err
			}
		}
	}

	active := q.Store.Data.Active
	if idle && active != nil {
		if err := q.API.Delete(*active.Runner); err != nil {
			return nil, err
		}
		if active.Phase == "release" {
			handle := active.Handle
			if err := q.Claims.Finish(q.Store, []string{handle}, StorePatch{SetActive: true, Active: nil}); err != nil {
				return nil, err
			}
			delay := q.backOffStart(handle)
			q.log(fmt.Sprintf("released job after unused runner %d was deleted; retry in %ds", active.Runner.ID, int64(delay)))
			active = nil
		}
	}

	inventoryOK := false
	if idle {
		if err := q.deleteRecovered(); err != nil {
			return nil, err
		}
		hasUnresolved := false
		for _, intent := range q.Store.Data.Ambiguous {
			if intent.Runners == nil {
				hasUnresolved = true
				break
			}
		}
		if q.Monotonic() >= q.inventoryAfter && hasUnresolved {
			if err := q.recoverByName(owner); err != nil {
				if isAPIError(err) {
					// Inventory has its own cooldown; keep checking jobs and servicing known IDs.
					q.log(err.Error())
				} else {
					return nil, err
				}
			} else {
				inventoryOK = true
				if err := q.deleteRecovered(); err != nil {
					return nil, err
				}
			}
		}
	}

	jobs, err := q.API.Jobs(owner)
	if err != nil {
		return nil, err
	}
	if idle && active != nil {
		if err := q.finishStarted(active, jobs); err != nil {
			return nil, err
		}
	}
	seen := make(map[string]bool, len(jobs))
	for _, j := range jobs {
		seen[j.Handle] = true
	}
	if err := q.observeQueue(seen, inventoryOK); err != nil {
		return nil, err
	}

	if !idle {
		if err := q.checkCancelled(seen); err != nil {
			return nil, err
		}
		active = q.Store.Data.Active
		var target *JobRow
		for i := range jobs {
			if jobs[i].Handle == active.Handle {
				target = &jobs[i]
				break
			}
		}
		if target != nil && target.Status == "waiting" && target.TaskID == 0 {
			q.lastWaitingAt = q.Wall()
			// Defense-in-depth for --trusted-only: if the runner is actively reporting task
			// execution across consecutive polls while our target job is still waiting, the
			// runner took a different job on the same label; stop the VM immediately.
			if q.TrustedOnly && active != nil && active.Runner != nil {
				status, rerr := q.API.RunnerStatus(*active.Runner)
				if rerr != nil {
					return nil, rerr
				}
				if status == "active" {
					q.wrongJobMisses++
					if q.wrongJobMisses >= 2 {
						if serr := q.stop("trusted-only runner active while target job is still waiting; stopping VM"); serr != nil {
							return nil, serr
						}
					}
				} else {
					q.wrongJobMisses = 0
				}
			}
		} else {
			q.wrongJobMisses = 0
			if isPickedUp(target) {
				if active.PickedUpAt == nil {
					now := q.Wall()
					timely := now-q.lastWaitingAt <= busyPoll+3*q.API.reqTimeout()
					// A poll after an outage must not give an already-running job a fresh untrusted limit.
					pickedUpAt := q.lastWaitingAt
					if timely {
						pickedUpAt = now
					}
					updated := active.clone()
					updated.PickedUpAt = &pickedUpAt
					if err := q.Store.Save(StorePatch{SetActive: true, Active: updated}); err != nil {
						return nil, err
					}
					delete(q.preStartRetries, active.Handle)
				}
				if q.Trust != nil && q.untilUntrustedLimit() > 0 {
					if err := q.settleTrust(*target, owner, account); err != nil {
						return nil, err
					}
				}
			}
		}
		return nil, nil
	}

	data = q.Store.Data
	blocked := make(map[string]bool, len(data.Retired)+len(data.Ambiguous))
	for _, h := range data.Retired {
		blocked[h] = true
	}
	for h := range data.Ambiguous {
		blocked[h] = true
	}
	now := q.Monotonic()
	var eligible []JobRow
	for _, j := range jobs {
		retry := q.preStartRetries[j.Handle]
		if j.Status == "waiting" && j.TaskID == 0 &&
			len(j.RunsOn) == 1 && q.Pool.Labels[j.RunsOn[0]] &&
			!blocked[j.Handle] && now >= retry.After {
			eligible = append(eligible, j)
		}
	}
	if len(eligible) == 0 {
		return eligible, nil
	}
	// Keep jobs every slot is backing off from out of the queue, so they don't trigger slot checks.
	deferred, err := q.Claims.Deferred(q.Store, q.Wall())
	if err != nil {
		return nil, err
	}
	filtered := make([]JobRow, 0, len(eligible))
	for _, j := range eligible {
		if !deferred[j.Handle] {
			filtered = append(filtered, j)
		}
	}
	return filtered, nil
}

func (q *Queue) backOffStart(handle string) float64 {
	prev := q.preStartRetries[handle]
	delay := min(float64(preStartMaxBackoff), max(float64(poll), prev.Delay*2))
	q.preStartRetries[handle] = preStartRetry{
		Delay: delay,
		After: q.Monotonic() + delay,
	}
	return delay
}

func (q *Queue) finishStarted(active *ActiveState, jobs []JobRow) error {
	handle := active.Handle
	waiting := false
	for _, j := range jobs {
		if j.Handle == handle && j.Status == "waiting" && j.TaskID == 0 {
			waiting = true
			break
		}
	}
	if waiting {
		// The jobs API can't tell a job held by a concurrency group from one that can run
		// (Forgejo 15 applies the group only at pickup), so never retire it; back off instead.
		count, delay, err := q.Claims.Missed(q.Store, handle, q.Wall())
		if err != nil {
			return err
		}
		q.log(fmt.Sprintf("VM ended without pickup (%d); job still waiting, maybe held by a concurrency group; retry in %ds", count, delay))
		if delay == unpickedMaxBackoff && (count == 1 || unpickedDelay(count-1) < delay) {
			// Once per handle: from here on a broken guest or egress looks the same as a long hold.
			var sumSec int64
			for prev := int64(1); prev < count; prev++ {
				sumSec += unpickedDelay(prev)
			}
			waited := sumSec / 60
			q.log(fmt.Sprintf(
				"job %s held %d boots over at least %dm; retrying every %dm until pickup, cancel or Forgejo abandons it",
				handleDigest(handle), count, waited, unpickedMaxBackoff/60,
			))
		}
		return nil
	}

	data := q.Store.Data
	nextUnpicked := make(map[string]UnpickedEntry, len(data.Unpicked))
	for k, v := range data.Unpicked {
		if k != handle {
			nextUnpicked[k] = v
		}
	}
	nextRetired := append(slices.Clone(data.Retired), handle)
	return q.Claims.Finish(q.Store, []string{handle}, StorePatch{
		SetActive:   true,
		Active:      nil,
		SetRetired:  true,
		Retired:     nextRetired,
		SetUnpicked: true,
		Unpicked:    nextUnpicked,
	})
}

func (q *Queue) checkCancelled(seen map[string]bool) error {
	if seen[q.Store.Data.Active.Handle] {
		q.busyMisses = 0
		return nil
	}
	q.busyMisses++
	if q.busyMisses >= 2 {
		return q.stop("target absent from consecutive job polls")
	}
	return nil
}

func (q *Queue) stop(reason string) error {
	active := q.Store.Data.Active
	// Don't log and queue the same stop while systemd is still deactivating.
	if q.stopQueued != nil && q.stopQueued.Name == active.Name && q.Monotonic()-q.stopQueued.At < stopRetry {
		return nil
	}
	obs, err := q.Slot.Observe()
	if err != nil {
		return err
	}
	if !obs.VMIdle {
		if err := q.Slot.Stop(active.Name); err != nil {
			return err
		}
		q.stopQueued = &stopRecord{Name: active.Name, At: q.Monotonic()}
		q.log(fmt.Sprintf("queued VM stop: runner %d %s", active.Runner.ID, reason))
	}
	return nil
}

func (q *Queue) resolving() bool {
	if q.Trust == nil {
		return false
	}
	if q.revalidating() {
		return true
	}
	verdict := q.verdict
	if verdict == nil || verdict.Name != q.Store.Data.Active.Name {
		return true
	}
	return verdict.State == "pending" &&
		(verdict.Since == nil || q.Monotonic()-*verdict.Since < trustDeadline)
}

// settleTrust delivers the CI upload credentials only to a slot whose exact run is trusted.
//
// Every boot is untrusted. Resolution waits for the job to run (status running, task_id set) and for
// this slot's runner to be "active", the only proof that the task runs here rather than on another
// runner serving the label. Then it follows task_id -> task -> run_number -> run, cross-checks task
// and run, and rechecks job and run just before writing. Errors retry until trustDeadline after
// pickup, then give up.
func (q *Queue) settleTrust(job JobRow, owner int64, account int64) error {
	active := q.Store.Data.Active
	if q.verdict == nil || q.verdict.Name != active.Name {
		q.verdict = &trustVerdict{Name: active.Name, State: "pending"}
	}
	verdict := q.verdict
	if verdict.State == "delivered" && !verdict.PullRequest {
		q.openEgress(active.Name) // Retries a pending egress on later polls (master runs only; PR runs skip it).
	}
	if verdict.State != "pending" {
		return nil
	}

	repoID := job.RepoID
	repo, allowlisted := q.Pool.TrustRepos[repoID]
	if !allowlisted {
		verdict.State = "untrusted"
		q.log("untrusted: repository not in the trust allowlist; CI upload credentials withheld")
		return nil
	}

	proof := active.Trusted
	if proof != nil && job.TaskID != proof.TaskID {
		verdict.State = "untrusted"
		q.log("untrusted: task changed since delivery; CI upload credentials withheld")
		return nil
	}

	path := fmt.Sprintf("/repos/%s/%s", repo.Owner, repo.Name)
	if verdict.Since == nil {
		s := q.Monotonic()
		verdict.Since = &s
	}
	remaining := *verdict.Since + trustDeadline - q.Monotonic()

	if !verdict.Pickup {
		// A label shared with other runners (`nix` on the node host runners until HOM-32
		// PR 14) lets one of them take the claimed job: it is running, but not here. Then
		// this VM runs nothing until the bounded pickup ends; deliver nothing and open no
		// egress for it.
		var status string
		err := func() error {
			if remaining <= 0 {
				return newAPIError("trust lookup deadline reached")
			}
			return q.API.Within(remaining, func() error {
				var serr error
				status, serr = q.API.RunnerStatus(*active.Runner)
				return serr
			})
		}()
		if err != nil {
			if isAPIError(err) {
				q.deferVerdict(verdict, fmt.Sprintf("trust lookup pending: %s", err.Error()), err)
				return nil
			}
			return err
		}
		if status != "active" {
			// Retried each poll; at trustDeadline the deadline check above gives up untrusted.
			if !verdict.Unconfirmed {
				verdict.Unconfirmed = true
				displayStatus := status
				if displayStatus == "" {
					displayStatus = "gone"
				}
				q.log(fmt.Sprintf("target running; this slot's pickup unconfirmed (runner %d %s); nothing delivered", active.Runner.ID, displayStatus))
			}
			return nil
		}
		verdict.Pickup = true
	}

	var reason string
	var run map[string]any
	err := func() error {
		if remaining <= 0 {
			return newAPIError("trust lookup deadline reached")
		}
		return q.API.Within(remaining, func() error {
			trustIDs, err := q.pinTrustUsers(account, false)
			if err != nil {
				return err
			}
			reason, run, err = q.resolve(job, path, owner, trustIDs)
			if err != nil {
				return err
			}
			runID, _ := exactInt(run["id"])
			if proof != nil && runID != proof.RunID {
				reason = "run changed since delivery"
			}
			if reason == "" {
				// Still the same attempt, running on the same task, and the same trusted run.
				jobsAgain, err := q.API.Jobs(owner)
				if err != nil {
					return err
				}
				var again *JobRow
				for i := range jobsAgain {
					if jobsAgain[i].Handle == active.Handle {
						again = &jobsAgain[i]
						break
					}
				}
				if !isPickedUp(again) ||
					again.ID != job.ID ||
					again.RepoID != job.RepoID ||
					again.Attempt != job.Attempt ||
					again.TaskID != job.TaskID {
					return newAPIError("job changed before delivery")
				}
				runIndex, _ := exactInt(run["index_in_repo"])
				rerun, err := q.API.RunByNumber(path, runIndex)
				if err != nil {
					return err
				}
				rerunID, _ := exactInt(rerun["id"])
				if rerunID != runID {
					return newAPIError("run changed before delivery")
				}
				reason = trustedRun(rerun, repoID, owner, q.Pool, trustIDs)
				if reason == "" && isPullRequestRun(rerun) {
					repoMeta, _ := rerun["repository"].(map[string]any)
					defaultBranch, _ := repoMeta["default_branch"].(string)
					prReason, perr := q.verifyPullRequestLive(rerun, path, repoID, defaultBranch, trustIDs)
					if perr != nil {
						return perr
					}
					reason = prReason
				}
				// Decide delivery (sccache RO/RW, egress) from the same revalidated object trust was decided on.
				run = rerun
				if q.Monotonic()-*verdict.Since >= trustDeadline || q.untilUntrustedLimit() <= 0 {
					return newAPIError("trust lookup deadline reached")
				}
			}
			return nil
		})
	}()
	if err != nil {
		if isAPIError(err) {
			q.deferVerdict(verdict, fmt.Sprintf("trust lookup pending: %s", err.Error()), err)
			return nil
		}
		return err
	}

	runIndex, _ := exactInt(run["index_in_repo"])
	if reason != "" {
		verdict.State = "untrusted"
		q.log(fmt.Sprintf("untrusted: run #%d (%s); CI upload credentials withheld", runIndex, reason))
		return nil
	}

	// Per-run sccache choice: a trusted PR run never receives the RW sccache key (unreviewed code could
	// write the shared bucket); it uses the boot-staged read-only credential when the pool provisions it.
	// Master push/schedule/dispatch runs keep the RW delivery unchanged.
	prRun := isPullRequestRun(run)
	sccacheRW := q.Pool.Sccache && !prRun
	secrets, err := q.Trust.Secrets(sccacheRW)
	if err != nil {
		var credErr *TrustCredentialError
		if errors.As(err, &credErr) {
			verdict.State = "untrusted"
			q.log(fmt.Sprintf("untrusted: %s credential missing or malformed; withheld", credErr.Error()))
			return nil
		}
		return err
	}

	obs, err := q.Slot.Observe()
	if err != nil {
		var slotErr *SlotError
		if errors.As(err, &slotErr) {
			q.deferVerdict(verdict, fmt.Sprintf("delivery pending: %s", slotErr.Error()), slotErr)
			return nil
		}
		return err
	}
	if obs.VMIdle {
		return nil // The next tick reconciles the stopped slot; never write into a directory being scrubbed.
	}
	if q.untilUntrustedLimit() <= 0 {
		return nil
	}
	if err := q.Slot.Deliver(active.Name, secrets); err != nil {
		var slotErr *SlotError
		if errors.As(err, &slotErr) {
			q.deferVerdict(verdict, fmt.Sprintf("delivery pending: %s", slotErr.Error()), slotErr)
			return nil
		}
		return err
	}

	runID, _ := exactInt(run["id"])
	updated := active.clone()
	updated.Trusted = &TrustedProof{TaskID: job.TaskID, RunID: runID}
	updated.RevalidateBy = nil
	if err := q.Store.Save(StorePatch{SetActive: true, Active: updated}); err != nil {
		return err
	}
	verdict.State = "delivered"
	verdict.PullRequest = prRun
	triggerEvent, _ := run["trigger_event"].(string)
	extra := ""
	if sccacheRW {
		extra = " and sccache credentials"
	} else if prRun && q.Pool.SccacheRO {
		extra = " (read-only sccache staged at boot)"
	}
	q.log(fmt.Sprintf("trusted: run #%d (%s); delivered CI upload credentials%s", runIndex, triggerEvent, extra))
	// Owner PR runs need only ncps (upload) and, when provisioned, RO sccache; both are reachable from the
	// untrusted slot source (Caddy @blockedEphemeral allows ncps, and Garage S3 GET/HEAD with the RO key when
	// sccacheCiRo is on). They never need the trusted source (Harbor/ntfy/RW Garage), so skip trusted egress.
	if !prRun {
		q.openEgress(updated.Name)
	}
	return nil
}

// openEgress moves a delivered run to the slot host's trusted source. Withdraw, scrub and the VM's stop end it.
//
// Only reached after a successful deliver, which needs trusted jobs on. A failure leaves the run on the
// untrusted source: it keeps its credentials but can reach only the forges and ncps.
func (q *Queue) openEgress(name string) {
	if !q.TrustedEgress || q.Trust == nil {
		return
	}
	var current *egressTracker
	if q.egress != nil && q.egress.Name == name {
		current = q.egress
	}
	if current != nil && (current.State == "open" || current.State == "refused") {
		return
	}
	if err := q.Slot.EgressTrusted(name); err != nil {
		var refusedErr *EgressRefusedError
		if errors.As(err, &refusedErr) {
			q.egress = &egressTracker{Name: name, State: "refused", Error: refusedErr.Error()}
			q.log(fmt.Sprintf("trusted egress refused for this run: %s; it stays on the untrusted source", refusedErr.Error()))
			return
		}
		var slotErr *SlotError
		if errors.As(err, &slotErr) {
			if current == nil || current.Error != slotErr.Error() {
				q.log(fmt.Sprintf("trusted egress pending: %s", slotErr.Error()))
			}
			q.egress = &egressTracker{Name: name, State: "pending", Error: slotErr.Error()}
			return
		}
		return
	}
	q.egress = &egressTracker{Name: name, State: "open"}
	q.log("trusted egress: the run now leaves from the slot host's trusted source")
}

func (q *Queue) deferVerdict(verdict *trustVerdict, message string, err error) {
	if q.Monotonic()-*verdict.Since >= trustDeadline {
		verdict.State = "untrusted"
		q.log(fmt.Sprintf("untrusted: trust lookup gave up after %d min (%s); CI upload credentials withheld", trustDeadline/60, err.Error()))
	} else {
		q.log(message)
	}
}

func isPickedUp(job *JobRow) bool {
	return job != nil && job.Status == "running" && job.TaskID > 0
}

// pushRunPriority reports whether a run is a push to the repository's default branch.
//
// This is the field condition of trustedRun's push branch minus its identity, allowlist and repository
// checks, and it only ever orders claims: a job sorted first still goes through the normal trust path
// after pickup, so ordering can never bypass or loosen trust. The run comes from the runs API (RunByID)
// and carries the same server-set fields trustedRun reads: event, trigger_event, prettyref,
// event_payload and repository.default_branch. Schedules carry trigger_event "schedule" and dispatches
// event "" (see trustedRun), so neither is prioritised.
func pushRunPriority(run map[string]any) bool {
	event, okEvent := run["event"].(string)
	triggerEvent, okTrigger := run["trigger_event"].(string)
	if !okEvent || !okTrigger || event != "push" || triggerEvent != "push" {
		return false
	}
	repository, okRepo := run["repository"].(map[string]any)
	if !okRepo {
		return false
	}
	defaultBranch, okBranch := repository["default_branch"].(string)
	prettyref, okPretty := run["prettyref"].(string)
	if !okBranch || !okPretty || defaultBranch == "" || prettyref != defaultBranch {
		return false
	}
	return onDefaultBranchRef(run, defaultBranch)
}

// pushPriority reports whether a job is cached as belonging to a default-branch push run.
func (q *Queue) pushPriority(job JobRow) bool {
	return q.pushClasses[job.ID]
}

// classifyPushJobs probes the run of each uncached job that can be prioritised and caches the verdict.
//
// Only jobs the API labels with a run_id (Forgejo v16.0.0+; v15.0.12 leaves it 0, and then this makes
// zero extra calls and the order stays oldest-first) in a pool trust.repos entry are probed: other
// repositories can never be trusted, so prioritising them would be pointless. At most pushProbeMax
// probes run per tick per pool, oldest job first. A probe error never fails the poll: the job stays
// unclassified (oldest-first) until a later tick, and the first error ends the pass. A 404 is a
// settled verdict (the run is gone or foreign) and caches as not-a-push.
func (q *Queue) classifyPushJobs(jobs []JobRow) {
	probes := 0
	for _, job := range jobs {
		if job.RunID <= 0 || probes >= pushProbeMax {
			continue
		}
		if _, cached := q.pushClasses[job.ID]; cached {
			continue
		}
		repo, allowlisted := q.Pool.TrustRepos[job.RepoID]
		if !allowlisted {
			continue
		}
		probes++
		run, err := q.API.RunByID(fmt.Sprintf("/repos/%s/%s", repo.Owner, repo.Name), job.RunID)
		if err != nil {
			var httpErr *HTTPError
			if errors.As(err, &httpErr) && httpErr.Status == 404 {
				q.pushClasses[job.ID] = false
				continue
			}
			if err.Error() != q.pushProbeErr {
				q.pushProbeErr = err.Error()
				q.log(fmt.Sprintf("push ordering: run lookup failed; jobs keep the oldest-first order (%s)", err.Error()))
			}
			return
		}
		q.pushClasses[job.ID] = pushRunPriority(run)
	}
	if len(q.pushClasses) > pushClassMax {
		ids := make([]int64, 0, len(q.pushClasses))
		for id := range q.pushClasses {
			ids = append(ids, id)
		}
		slices.Sort(ids)
		for _, id := range ids[:len(ids)/2] {
			delete(q.pushClasses, id)
		}
	}
}

func (q *Queue) pinTrustUsers(account int64, resolve bool) (map[string]int64, error) {
	if !q.pinsReady {
		users := make([]string, 0, len(q.Pool.TrustUsers))
		for u := range q.Pool.TrustUsers {
			users = append(users, u)
		}
		slices.Sort(users)

		var lastAPIErr error
		for _, login := range users {
			lookup := func() (int64, error) {
				if !resolve {
					msg := q.pinsError
					if msg == "" {
						msg = "trust user has no idle-poll pin"
					}
					return 0, newAPIError(msg)
				}
				if login == q.Pool.Login {
					return account, nil
				}
				return q.API.User(login)
			}
			pinned, err := q.Claims.PinUser(q.Store, login, lookup)
			if err == nil && login == q.Pool.Login && pinned != account {
				err = newAPIError("PAT account ID differs from the pinned trust user; reconcile the account")
			}
			if err != nil {
				if isAPIError(err) {
					lastAPIErr = err
				} else {
					return nil, err
				}
			}
		}
		if lastAPIErr != nil {
			return nil, lastAPIErr
		}
		q.pinsReady = true
	}

	pins := q.Store.Data.TrustIDs
	if pins == nil {
		pins = map[string]int64{}
	}
	if pinned, ok := pins[q.Pool.Login]; ok && pinned != account {
		return nil, newAPIError("PAT account ID differs from the pinned trust user; reconcile the account")
	}
	return pins, nil
}

func (q *Queue) verifyRepoPolicy(repository map[string]any, branch string, path string, owner int64, trustIDs map[string]int64) (string, error) {
	// A pull mirror's sync pushes as the repository owner (services/mirror/mirror_pull.go SyncPushCommits).
	if mirror, _ := repository["mirror"].(bool); mirror {
		return "repository is a pull mirror", nil
	}
	readOnly, err := q.API.DeployKeysReadOnly(path)
	if err != nil {
		return "", err
	}
	if !readOnly {
		return "repository has a write deploy key", nil
	}
	if q.Pool.Kind == "user" && trustIDs[q.Pool.Owner] != owner {
		return "repository owner is outside trust.users", nil
	}
	gap, err := q.API.WriterGap(path, trustIDs)
	if err != nil {
		return "", err
	}
	if gap != "" {
		return gap, nil
	}
	rules, err := q.API.BranchProtections(path)
	if err != nil {
		return "", err
	}
	return protectionGap(rules, branch, q.Pool.TrustUsers)
}

// verifyPullRequestLive re-reads the PR just before credential delivery and returns "" when it still
// matches the trusted run, else a fixed reason; an API failure returns an error (retried until the
// trust deadline, then untrusted). This guards against trusting the parsed event_payload snapshot
// alone: the PR must still be open, posted by the pinned trust user, the same flow, and pointing at
// the exact head commit this run builds. A newer push advances the head and fails this older run
// closed (the newer run is trusted). read:repository already covers the call.
func (q *Queue) verifyPullRequestLive(run map[string]any, path string, repoID int64, defaultBranch string, trustIDs map[string]int64) (string, error) {
	raw, _ := run["event_payload"].(string)
	parsed, err := decodeStrictJSON([]byte(raw))
	if err != nil {
		return "invalid pull request payload", nil
	}
	payload, ok := parsed.(map[string]any)
	if !ok {
		return "invalid pull request payload", nil
	}
	number, ok := exactInt(payload["number"])
	if !ok || number <= 0 {
		return "invalid pull request payload", nil
	}
	pr, err := q.API.PullRequest(path, number)
	if err != nil {
		return "", err
	}
	if state, ok := pr["state"].(string); !ok || state != "open" {
		return "pull request is not open", nil
	}
	poster, ok := pr["user"].(map[string]any)
	if !ok {
		return "invalid pull request metadata", nil
	}
	if reason := trustUserDenial(poster, trustIDs); reason != "" {
		return "pull request poster " + reason, nil
	}
	flow, ok := exactInt(pr["flow"])
	isFork, _ := run["is_fork_pull_request"].(bool)
	if !ok || !((flow == 0 && !isFork) || (flow == 1 && isFork)) {
		return "pull request flow changed since the run", nil
	}
	head, okHead := pr["head"].(map[string]any)
	base, okBase := pr["base"].(map[string]any)
	if !okHead || !okBase {
		return "invalid pull request metadata", nil
	}
	headRepoID, ok1 := exactInt(head["repo_id"])
	baseRepoID, ok2 := exactInt(base["repo_id"])
	if !ok1 || !ok2 || headRepoID != repoID || baseRepoID != repoID {
		return "pull request repository mismatch", nil
	}
	if baseRef, ok := base["ref"].(string); !ok || baseRef != defaultBranch {
		return "pull request base is not the default branch", nil
	}
	commitSHA, _ := run["commit_sha"].(string)
	if headSHA, ok := head["sha"].(string); !ok || headSHA != commitSHA {
		return "pull request head changed since the run", nil
	}
	return "", nil
}

func (q *Queue) resolve(job JobRow, path string, owner int64, trustIDs map[string]int64) (string, map[string]any, error) {
	repository, err := q.API.Repository(path, job.RepoID, owner)
	if err != nil {
		return "", nil, err
	}
	task, err := q.API.Task(path, job.TaskID)
	if err != nil {
		return "", nil, err
	}
	run, err := q.API.RunByNumber(path, task.RunNumber)
	if err != nil {
		return "", nil, err
	}
	commitSHA, okSHA := run["commit_sha"].(string)
	wfID, okWF := run["workflow_id"].(string)
	if !okSHA || commitSHA != task.HeadSHA || !okWF || wfID != task.WorkflowID {
		return "task and run disagree", run, nil
	}
	if reason := trustedRun(run, job.RepoID, owner, q.Pool, trustIDs); reason != "" {
		return reason, run, nil
	}
	repoMeta := run["repository"].(map[string]any)
	branch := repoMeta["default_branch"].(string)
	protGap, err := q.verifyRepoPolicy(repository, branch, path, owner, trustIDs)
	if err != nil {
		return "", nil, err
	}
	return protGap, run, nil
}

// filterTrustedPreClaim filters waiting jobs to only those whose run and repository pass full
// trust verification before Claims.Reserve. Fail closed on every error, missing run_id (Forgejo < 16),
// unallowlisted repository, incomplete trust pins, or policy gap.
func (q *Queue) filterTrustedPreClaim(jobs []JobRow) []JobRow {
	seenErrors := make(map[string]bool)
	logPreClaimError := func(key, msg string) {
		if !seenErrors[key] && !q.preClaimErrors[key] {
			q.log(msg)
		}
		seenErrors[key] = true
	}
	defer func() {
		q.preClaimErrors = seenErrors
	}()

	if !q.hasIdentity || !q.pinsReady || len(q.Pool.TrustRepos) == 0 {
		return nil
	}
	trustIDs, err := q.pinTrustUsers(q.lastAccount, false)
	if err != nil {
		logPreClaimError("pins:"+err.Error(), fmt.Sprintf("trusted-only pre-claim: %s; refusing claims", err.Error()))
		return nil
	}

	type repoPolicyKey struct {
		repoID int64
		branch string
	}
	now := q.Monotonic()
	deadline := now + preClaimTickBudget
	// Checked live when passing (never cached across ticks), deduplicated within one pass.
	// Failed policies are cached per repo for preClaimPolicyTTL so gapped repos neither spam
	// the API nor burn the probe budget and starve healthy repos.
	repoPolicyGap := make(map[repoPolicyKey]string)
	var trusted []JobRow
	probes := 0

	for _, job := range jobs {
		repo, allowlisted := q.Pool.TrustRepos[job.RepoID]
		if !allowlisted {
			continue
		}
		if job.RunID <= 0 {
			logPreClaimError("no-run-id", "trusted-only pre-claim: waiting job has no run_id (Forgejo < 16); refusing claim")
			continue
		}

		key := preClaimKey{jobID: job.ID, runID: job.RunID}
		if q.preClaimUntrusted[key] {
			continue
		}
		if cached, ok := q.preClaimPolicyGaps[job.RepoID]; ok && now < cached.until {
			msg := fmt.Sprintf("repo %s/%s failed policy (%s)", repo.Owner, repo.Name, cached.gap)
			logPreClaimError(fmt.Sprintf("policy:%d:%s", job.RepoID, cached.gap), fmt.Sprintf("trusted-only pre-claim: %s; refusing claim", msg))
			continue
		}
		remaining := deadline - q.Monotonic()
		if probes >= pushProbeMax || remaining <= 0 {
			break
		}
		probes++

		path := fmt.Sprintf("/repos/%s/%s", repo.Owner, repo.Name)
		var run map[string]any
		err := q.API.Within(remaining, func() error {
			var rerr error
			run, rerr = q.API.RunByID(path, job.RunID)
			return rerr
		})
		if err != nil {
			var httpErr *HTTPError
			if errors.As(err, &httpErr) && httpErr.Status == 404 {
				q.preClaimUntrusted[key] = true
				continue
			}
			logPreClaimError("run-lookup:"+err.Error(), fmt.Sprintf("trusted-only pre-claim: run lookup failed; refusing claim (%s)", err.Error()))
			break
		}
		runID, okID := exactInt(run["id"])
		if !okID || runID != job.RunID {
			q.preClaimUntrusted[key] = true
			continue
		}
		// Owner PR runs must run on std slots, never on a trusted-only workstation slot: exclude them from
		// trusted-only pre-claim entirely (they are still trusted on std slots via settleTrust).
		if isPullRequestRun(run) {
			q.preClaimUntrusted[key] = true
			continue
		}
		if reason := trustedRun(run, job.RepoID, q.lastOwner, q.Pool, trustIDs); reason != "" {
			q.preClaimUntrusted[key] = true
			continue
		}
		repoMeta := run["repository"].(map[string]any)
		branch := repoMeta["default_branch"].(string)
		pk := repoPolicyKey{repoID: job.RepoID, branch: branch}
		gap, checked := repoPolicyGap[pk]
		if !checked {
			remaining = deadline - q.Monotonic()
			if remaining <= 0 {
				break
			}
			var repository map[string]any
			err := q.API.Within(remaining, func() error {
				var rerr error
				repository, rerr = q.API.Repository(path, job.RepoID, q.lastOwner)
				return rerr
			})
			if err != nil {
				logPreClaimError("repo-check:"+err.Error(), fmt.Sprintf("trusted-only pre-claim: repository check failed; refusing claim (%s)", err.Error()))
				break
			}
			remaining = deadline - q.Monotonic()
			if remaining <= 0 {
				break
			}
			err = q.API.Within(remaining, func() error {
				var perr error
				gap, perr = q.verifyRepoPolicy(repository, branch, path, q.lastOwner, trustIDs)
				return perr
			})
			if err != nil {
				logPreClaimError("policy-check:"+err.Error(), fmt.Sprintf("trusted-only pre-claim: policy check failed; refusing claim (%s)", err.Error()))
				break
			}
			repoPolicyGap[pk] = gap
		}
		if gap != "" {
			q.preClaimPolicyGaps[job.RepoID] = policyGapEntry{
				gap:   gap,
				until: q.Monotonic() + preClaimPolicyTTL,
			}
			msg := fmt.Sprintf("repo %s/%s failed policy (%s)", repo.Owner, repo.Name, gap)
			logPreClaimError(fmt.Sprintf("policy:%d:%s", job.RepoID, gap), fmt.Sprintf("trusted-only pre-claim: %s; refusing claim", msg))
			continue
		}
		delete(q.preClaimPolicyGaps, job.RepoID)
		q.pushClasses[job.ID] = pushRunPriority(run)
		trusted = append(trusted, job)
	}

	if len(q.preClaimUntrusted) > pushClassMax {
		keys := make([]preClaimKey, 0, len(q.preClaimUntrusted))
		for k := range q.preClaimUntrusted {
			keys = append(keys, k)
		}
		slices.SortFunc(keys, func(a, b preClaimKey) int {
			if c := cmp.Compare(a.jobID, b.jobID); c != 0 {
				return c
			}
			return cmp.Compare(a.runID, b.runID)
		})
		for _, k := range keys[:len(keys)/2] {
			delete(q.preClaimUntrusted, k)
		}
	}
	return trusted
}

func (q *Queue) observeQueue(seen map[string]bool, inventoryOK bool) error {
	for handle := range q.preStartRetries {
		if !seen[handle] {
			delete(q.preStartRetries, handle)
		}
	}

	data := q.Store.Data
	var patch StorePatch
	changed := false

	retired := make([]string, 0, len(data.Retired))
	for _, h := range data.Retired {
		if seen[h] {
			retired = append(retired, h)
		}
	}
	if !slices.Equal(retired, data.Retired) {
		patch.SetRetired = true
		patch.Retired = retired
		changed = true
	}

	for h := range data.Refusals {
		if !seen[h] {
			nextRef := make(map[string]RefusalBudget, len(data.Refusals))
			for rk, rv := range data.Refusals {
				if seen[rk] {
					nextRef[rk] = rv
				}
			}
			patch.SetRefusals = true
			patch.Refusals = nextRef
			changed = true
			break
		}
	}

	for h := range data.Unpicked {
		if !seen[h] {
			nextUnp := make(map[string]UnpickedEntry, len(data.Unpicked))
			for uk, uv := range data.Unpicked {
				if seen[uk] {
					nextUnp[uk] = uv
				}
			}
			patch.SetUnpicked = true
			patch.Unpicked = nextUnp
			changed = true
			break
		}
	}

	// A complete inventory plus a fresh jobs response brackets the window;
	// observed reappearance invalidates earlier evidence.
	now := int64(q.Wall())
	ambHandles := make([]string, 0, len(data.Ambiguous))
	for h := range data.Ambiguous {
		ambHandles = append(ambHandles, h)
	}
	slices.Sort(ambHandles)

	var remaining map[string]AmbiguousIntent
	var expired []string
	for _, handle := range ambHandles {
		intent := data.Ambiguous[handle]
		if intent.Runners != nil {
			continue
		}
		since := intent.AbsentSince
		var replacement *AmbiguousIntent
		if seen[handle] {
			if since == nil {
				continue
			}
			replacement = &AmbiguousIntent{Name: intent.Name, Runners: nil}
		} else if !inventoryOK {
			continue
		} else if since == nil || now < *since {
			nowCopy := now
			replacement = &AmbiguousIntent{Name: intent.Name, Runners: nil, AbsentSince: &nowCopy}
		} else if now-*since >= intentExpiry {
			replacement = nil
			q.log(fmt.Sprintf("expired registration intent for %s: no queued handle or exact runner match", intent.Name))
		} else {
			continue
		}
		if remaining == nil {
			remaining = make(map[string]AmbiguousIntent, len(data.Ambiguous))
			for k, v := range data.Ambiguous {
				remaining[k] = v.clone()
			}
		}
		if replacement == nil {
			delete(remaining, handle)
			expired = append(expired, handle)
		} else {
			remaining[handle] = *replacement
		}
	}

	if remaining != nil {
		patch.SetAmbiguous = true
		patch.Ambiguous = remaining
		changed = true
		if len(expired) > 0 {
			return q.Claims.Finish(q.Store, expired, patch)
		}
	}
	if changed {
		return q.Store.Save(patch)
	}
	return nil
}

func (q *Queue) inventory() ([]RunnerRow, error) {
	defer func() {
		q.inventoryAfter = q.Monotonic() + inventoryPoll
	}()
	return q.API.Runners()
}

func (q *Queue) recoverByName(owner int64) error {
	ambiguous := q.Store.Data.Ambiguous
	unresolved := make(map[string]string)
	var unresolvedNames []string
	for handle, intent := range ambiguous {
		if intent.Runners == nil {
			unresolved[intent.Name] = handle
			unresolvedNames = append(unresolvedNames, intent.Name)
		}
	}
	slices.Sort(unresolvedNames)

	rows, err := q.inventory()
	if err != nil {
		return err
	}

	found := make(map[string][]RunnerID)
	for _, row := range rows {
		if _, ok := unresolved[row.Name]; ok && row.Ephemeral && row.OwnerID == owner && row.RepoID == 0 {
			found[row.Name] = append(found[row.Name], RunnerID{ID: row.ID, UUID: row.UUID})
		}
	}

	if len(found) > 0 {
		// Save recovered IDs before DELETE so a crash can replay cleanup by ID.
		nextAmb := make(map[string]AmbiguousIntent, len(ambiguous))
		for k, v := range ambiguous {
			nextAmb[k] = v.clone()
		}
		recoveredHandles := make(map[string]bool, len(found))
		for name, runners := range found {
			handle := unresolved[name]
			rs := slices.Clone(runners)
			nextAmb[handle] = AmbiguousIntent{Name: name, Runners: &rs}
			recoveredHandles[handle] = true
		}
		nextRef := make(map[string]RefusalBudget, len(q.Store.Data.Refusals))
		for handle, budget := range q.Store.Data.Refusals {
			if !recoveredHandles[handle] {
				nextRef[handle] = budget
			}
		}
		if err := q.Store.Save(StorePatch{
			SetAmbiguous: true,
			Ambiguous:    nextAmb,
			SetRefusals:  true,
			Refusals:     nextRef,
		}); err != nil {
			return err
		}
	}

	var unmatched []string
	for _, name := range unresolvedNames {
		if _, ok := found[name]; !ok {
			unmatched = append(unmatched, name)
		}
	}
	if len(unmatched) > 0 {
		sample := unmatched
		if len(sample) > 3 {
			sample = sample[:3]
		}
		q.log(fmt.Sprintf("%d unresolved registration(s); no exact runner match for %s", len(unmatched), strings.Join(sample, ", ")))
	}
	return nil
}

func (q *Queue) deleteRecovered() error {
	handles := make([]string, 0, len(q.Store.Data.Ambiguous))
	for h, intent := range q.Store.Data.Ambiguous {
		if intent.Runners != nil {
			handles = append(handles, h)
		}
	}
	slices.Sort(handles)

	for _, handle := range handles {
		intent, ok := q.Store.Data.Ambiguous[handle]
		if !ok || intent.Runners == nil {
			continue
		}
		for _, runner := range *intent.Runners {
			if err := q.API.Delete(runner); err != nil {
				return err
			}
		}
		data := q.Store.Data
		remaining := make(map[string]AmbiguousIntent, len(data.Ambiguous))
		for k, v := range data.Ambiguous {
			if k != handle {
				remaining[k] = v.clone()
			}
		}
		nextRetired := append(slices.Clone(data.Retired), handle)
		if err := q.Claims.Finish(q.Store, []string{handle}, StorePatch{
			SetAmbiguous: true,
			Ambiguous:    remaining,
			SetRetired:   true,
			Retired:      nextRetired,
		}); err != nil {
			return err
		}
	}
	return nil
}

func (q *Queue) Submit(reserved *ReservedJob) error {
	job := reserved.Job
	digest := reserved.Digest
	active := reserved.Active
	handle := active.Handle

	q.log(fmt.Sprintf("registering runner for job %d attempt %d (%s)", job.ID, job.Attempt, digest))
	runner, token, err := q.API.Register(active.Name)
	if err != nil {
		var httpErr *HTTPError
		if errors.As(err, &httpErr) && httpErr.Status >= 300 && httpErr.Status < 500 {
			// An explicit refusal is not a lost result. Transport failures,
			// 5xx and unreadable success replies may hide a new runner.
			if rerr := q.recordRefusal(handle); rerr != nil {
				return rerr
			}
		}
		return err
	}

	registered := active.clone()
	registered.Runner = &runner
	registered.Phase = "registered"
	nextRef := make(map[string]RefusalBudget, len(q.Store.Data.Refusals))
	for k, v := range q.Store.Data.Refusals {
		if k != handle {
			nextRef[k] = v
		}
	}
	if err := q.Store.Save(StorePatch{
		SetActive:   true,
		Active:      registered,
		SetRefusals: true,
		Refusals:    nextRef,
	}); err != nil {
		return err
	}

	snapshot, err := q.Slot.Observe()
	if err != nil {
		return err
	}
	if snapshot.Paused {
		return newSlotError("slot host paused during registration; refusing to stage or start")
	}
	if snapshot.Run != nil || !snapshot.VMIdle || len(snapshot.Residual()) > 0 || !snapshot.AgainIdle {
		return newSlotError("slot changed during registration; refusing to stage or start")
	}
	roCred := ""
	if q.Pool.SccacheRO {
		var reason string
		roCred, reason = loadSccacheRO(q.CredentialDir)
		if reason != "" {
			q.log(reason)
		}
	}
	if err := q.Slot.StageWithSccacheRO(registered.Name, runner.UUID, token, handle, q.Pool.URL, job.RunsOn[0], roCred); err != nil {
		return err
	}

	// Queuing is one-way. Even if the client dies or loses the systemd reply,
	// recovery only monitors this intent and never issues its start a second time.
	started := registered.clone()
	started.Phase = "start"
	queuedAt := q.Wall()
	started.QueuedAt = &queuedAt
	if err := q.Store.Save(StorePatch{SetActive: true, Active: started}); err != nil {
		return err
	}

	if err := q.Slot.Start(started.Name); err != nil {
		var refusedErr *StartRefusedError
		if errors.As(err, &refusedErr) {
			// A known early refusal proves no start was submitted. Record it
			// before cleanup so a restart releases instead of retiring.
			if serr := q.Store.Save(StorePatch{SetActive: true, Active: registered}); serr != nil {
				return serr
			}
		}
		return err
	}
	q.log(fmt.Sprintf("queued VM start for runner %d", runner.ID))
	return nil
}

func (q *Queue) recordRefusal(handle string) error {
	data := q.Store.Data
	nextRef := make(map[string]RefusalBudget, len(data.Refusals)+1)
	for k, v := range data.Refusals {
		nextRef[k] = v
	}
	retired := slices.Clone(data.Retired)
	now := q.Wall()

	var count int64 = 1
	firstAt := now
	if prev, exists := nextRef[handle]; exists {
		count = min(prev.Count+1, refusalLimit)
		firstAt = prev.FirstAt
	}
	retire := count == refusalLimit && now-firstAt >= refusalSpan
	if retire {
		delete(nextRef, handle)
		retired = append(retired, handle)
	} else {
		nextRef[handle] = RefusalBudget{Count: count, FirstAt: firstAt}
	}
	if err := q.Claims.Finish(q.Store, []string{handle}, StorePatch{
		SetActive:   true,
		Active:      nil,
		SetRetired:  true,
		Retired:     retired,
		SetRefusals: true,
		Refusals:    nextRef,
	}); err != nil {
		return err
	}
	if retire {
		q.log("retiring handle after repeated registration refusals spanning at least one hour")
	}
	return nil
}

// Dispatcher runs one slot, rotating through queues and taking the oldest eligible job within each queue.
type Dispatcher struct {
	Queues       []*Queue
	Monotonic    func() float64
	Pause        string
	HostPause    string
	AllowOffline bool

	LocalQueue     *Queue
	nextPool       int
	startRefusals  int
	startDelay     float64
	startAfter     float64
	spaceError     *string
	needsWithdraw  bool
	offline        bool
	offlineDelay   float64
	offlineSince   float64
	offlineLastLog float64
	hostPaused     bool
}

type DispatcherOptions struct {
	Monotonic    func() float64
	Pause        string
	HostPause    string
	AllowOffline bool
}

func newDispatcher(queues []*Queue, opts DispatcherOptions) (*Dispatcher, error) {
	mono := opts.Monotonic
	if mono == nil {
		mono = defaultMonotonic
	}
	pause := opts.Pause
	if pause == "" {
		pause = defaultPauseFile
	}
	hostPause := opts.HostPause
	if hostPause == "" {
		hostPause = defaultHostPauseFile
	}

	var activeIndices []int
	for i, q := range queues {
		if q.Store.Data.Active != nil {
			activeIndices = append(activeIndices, i)
		}
	}
	if len(activeIndices) > 1 {
		return nil, newStateError("multiple pools own the slot; reconcile dispatcher state before polling")
	}
	localIdx := 0
	nextPool := 0
	if len(activeIndices) == 1 {
		localIdx = activeIndices[0]
		nextPool = (activeIndices[0] + 1) % len(queues)
	}

	return &Dispatcher{
		Queues:       slices.Clone(queues),
		Monotonic:    mono,
		Pause:        pause,
		HostPause:    hostPause,
		AllowOffline: opts.AllowOffline,
		LocalQueue:   queues[localIdx],
		nextPool:     nextPool,
	}, nil
}

func (d *Dispatcher) slotName() string {
	return d.LocalQueue.slotName()
}

func (d *Dispatcher) Withdraw() error {
	return d.LocalQueue.Withdraw()
}

func (d *Dispatcher) deferWithdraw(reason string) {
	d.needsWithdraw = true
	d.noteOffline(reason)
}

func (d *Dispatcher) noteOffline(reason string) float64 {
	now := d.Monotonic()
	if !d.offline {
		d.offline = true
		d.offlineDelay = offlineInitialBackoff
		d.offlineSince = now
		d.offlineLastLog = now
		logMsg(d.slotName(), nil, fmt.Sprintf("slot host unreachable; treating as offline (no capacity): %s", reason))
		return d.offlineDelay
	}
	if now-d.offlineLastLog >= offlineReminderInterval {
		d.offlineLastLog = now
		logMsg(d.slotName(), nil, fmt.Sprintf("slot host still unreachable (offline for %dm): %s", int64((now-d.offlineSince)/60), reason))
	}
	d.offlineDelay = min(float64(offlineMaxBackoff), max(float64(offlineInitialBackoff), d.offlineDelay*2))
	return d.offlineDelay
}

func (d *Dispatcher) noteOnline() {
	if d.offline {
		d.offline = false
		d.offlineDelay = 0
		d.offlineSince = 0
		d.offlineLastLog = 0
		logMsg(d.slotName(), nil, "slot host reachable again")
	}
}

func (d *Dispatcher) noteHostPaused(paused bool) {
	if paused && !d.hostPaused {
		d.hostPaused = true
		logMsg(d.slotName(), nil, "slot host paused; skipping new claims")
	} else if !paused && d.hostPaused {
		d.hostPaused = false
		logMsg(d.slotName(), nil, "slot host resumed; accepting new claims")
	}
}

func (d *Dispatcher) handleSlotError(err error) (float64, error) {
	if d.AllowOffline {
		var transportErr *TransportError
		if errors.As(err, &transportErr) {
			return d.noteOffline(transportErr.Error()), nil
		}
	}
	var slotErr *SlotError
	if errors.As(err, &slotErr) {
		logMsg(d.slotName(), d.LocalQueue.Pool, slotErr.Error())
		return poll, nil
	}
	return 0, err
}

func (d *Dispatcher) paused() (bool, error) {
	for _, flag := range []string{d.Pause, d.HostPause} {
		var st syscall.Stat_t
		err := syscall.Lstat(flag, &st)
		if err != nil {
			if errors.Is(err, syscall.ENOENT) {
				continue
			}
			return false, newSlotError("cannot check the dispatch pause flag; refusing new dispatch")
		}
		return true, nil
	}
	return false, nil
}

func (d *Dispatcher) spaceReady(slot *CommandSlot) (bool, error) {
	if err := slot.CheckSpace(); err != nil {
		if d.AllowOffline {
			var transportErr *TransportError
			if errors.As(err, &transportErr) {
				return false, err
			}
		}
		var slotErr *SlotError
		if !errors.As(err, &slotErr) {
			return false, err
		}
		msg := slotErr.Error()
		if d.spaceError == nil || *d.spaceError != msg {
			logMsg(d.slotName(), nil, fmt.Sprintf("pre-claim check-space failed: %s", msg))
			d.spaceError = &msg
		}
		return false, nil
	}
	if d.spaceError != nil {
		logMsg(d.slotName(), nil, "pre-claim check-space recovered")
		d.spaceError = nil
	}
	return true, nil
}

func (d *Dispatcher) idle(hostPaused bool) error {
	local := d.LocalQueue
	// Finish any known runner cleanup before selecting new work. Reuse the
	// same queue snapshot if its turn comes up later in this tick.
	cleaning := local.Store.Data.Active != nil
	var jobsAfterCleanup []JobRow
	var cleanupOK bool
	if cleaning {
		var err error
		jobsAfterCleanup, cleanupOK, err = local.IdleJobs()
		if err != nil {
			return err
		}
	}
	if local.Store.Data.Active != nil {
		return nil
	}

	canStart := d.Monotonic() >= d.startAfter
	var spaceChecked bool
	var spaceOK bool

	for offset := 0; offset < len(d.Queues); offset++ {
		index := (d.nextPool + offset) % len(d.Queues)
		queue := d.Queues[index]
		var jobs []JobRow
		var ok bool
		if cleaning && queue == local {
			jobs, ok = jobsAfterCleanup, cleanupOK
		} else {
			var err error
			jobs, ok, err = queue.IdleJobs()
			if err != nil {
				return err
			}
		}
		if !ok {
			continue // API cooldown or failure in this pool, not its peers.
		}

		if canStart && len(jobs) > 0 {
			isPaused := hostPaused
			if !isPaused {
				var err error
				isPaused, err = d.paused()
				if err != nil {
					return err
				}
			}
			if !isPaused {
				if queue.TrustedOnly {
					jobs = queue.filterTrustedPreClaim(jobs)
				}
				if len(jobs) > 0 {
					if !spaceChecked {
						spaceChecked = true
						var err error
						spaceOK, err = d.spaceReady(queue.Slot)
						if err != nil {
							return err
						}
					}
					if spaceOK {
						// Classify only when this pool is about to claim: no probes while paused, out of
						// space, or when the API is cooling down. Failures leave jobs unclassified, i.e.
						// oldest-first, and never error the tick.
						queue.classifyPushJobs(jobs)
						sortedJobs := slices.Clone(jobs)
						slices.SortStableFunc(sortedJobs, func(a, b JobRow) int {
							pa, pb := queue.pushPriority(a), queue.pushPriority(b)
							if pa != pb {
								if pa {
									return -1
								}
								return 1
							}
							return cmp.Compare(a.ID, b.ID)
						})
						reserved, err := queue.Claims.Reserve(queue.Store, sortedJobs, queue.Wall())
						if err != nil {
							return err
						}
						if reserved != nil {
							d.nextPool = (index + 1) % len(d.Queues)
							d.LocalQueue = queue
							err := queue.Submit(reserved)
							if err != nil {
								var refusedErr *StartRefusedError
								if errors.As(err, &refusedErr) {
									d.startRefusals++
									d.startDelay = min(float64(startMaxBackoff), max(float64(poll), d.startDelay*2))
									d.startAfter = d.Monotonic() + d.startDelay
									logMsg(d.slotName(), queue.Pool, fmt.Sprintf("start refused; slot dispatch backs off for %ds: %s", int64(d.startDelay), refusedErr.Error()))
									if d.startRefusals == startEscalate {
										logMsg(d.slotName(), nil, fmt.Sprintf("%d consecutive start refusals; inspect slotctl and the slot host", startEscalate))
									}
									return nil
								}
								if isAPIError(err) {
									queue.apiFailed(err)
									return nil
								}
								return err
							}
							d.startRefusals = 0
							d.startDelay = 0
							d.startAfter = 0
							queue.apiOK()
							return nil
						}
					}
				}
			}
		}
		queue.apiOK()
	}
	return nil
}

func (d *Dispatcher) Tick() (float64, error) {
	if d.needsWithdraw {
		if err := d.Withdraw(); err != nil {
			return d.handleSlotError(err)
		}
		d.needsWithdraw = false
		d.noteOnline()
	}
	isIdle, hostPaused, err := d.LocalQueue.localState()
	if err == nil {
		d.noteOnline()
		d.noteHostPaused(hostPaused)
		if !isIdle {
			// This is also proof of submission when systemd's reply was lost.
			d.startRefusals = 0
			d.startDelay = 0
			d.startAfter = 0
			wait, merr := d.LocalQueue.Monitor()
			if merr == nil {
				return wait, nil
			}
			err = merr
		} else {
			err = d.idle(hostPaused)
		}
	}
	if err != nil {
		return d.handleSlotError(err)
	}
	return poll, nil
}
