package main

import (
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"syscall"
)

type TrustedProof struct {
	TaskID int64 `json:"task_id"`
	RunID  int64 `json:"run_id"`
}

type ActiveState struct {
	Handle       string        `json:"handle"`
	Name         string        `json:"name"`
	Runner       *RunnerID     `json:"runner"`
	Phase        string        `json:"phase"`
	QueuedAt     *float64      `json:"queued_at"`
	PickedUpAt   *float64      `json:"picked_up_at,omitempty"`
	Trusted      *TrustedProof `json:"trusted,omitempty"`
	RevalidateBy *float64      `json:"revalidate_by,omitempty"`
}

func (a *ActiveState) clone() *ActiveState {
	if a == nil {
		return nil
	}
	cp := *a
	if a.Runner != nil {
		r := *a.Runner
		cp.Runner = &r
	}
	if a.QueuedAt != nil {
		q := *a.QueuedAt
		cp.QueuedAt = &q
	}
	if a.PickedUpAt != nil {
		p := *a.PickedUpAt
		cp.PickedUpAt = &p
	}
	if a.Trusted != nil {
		t := *a.Trusted
		cp.Trusted = &t
	}
	if a.RevalidateBy != nil {
		rv := *a.RevalidateBy
		cp.RevalidateBy = &rv
	}
	return &cp
}

type AmbiguousIntent struct {
	Name        string      `json:"name"`
	Runners     *[]RunnerID `json:"runners"`
	AbsentSince *int64      `json:"absent_since,omitempty"`
}

func (ai AmbiguousIntent) clone() AmbiguousIntent {
	cp := ai
	if ai.Runners != nil {
		rs := slices.Clone(*ai.Runners)
		cp.Runners = &rs
	}
	if ai.AbsentSince != nil {
		as := *ai.AbsentSince
		cp.AbsentSince = &as
	}
	return cp
}

type RefusalBudget struct {
	Count   int64   `json:"count"`
	FirstAt float64 `json:"first_at"`
}

type UnpickedEntry struct {
	Count   int64   `json:"count"`
	RetryAt float64 `json:"retry_at"`
}

type StateData struct {
	Version   int64                      `json:"version"`
	Slot      string                     `json:"slot"`
	OwnerID   *int64                     `json:"owner_id"`
	Active    *ActiveState               `json:"active"`
	Ambiguous map[string]AmbiguousIntent `json:"ambiguous"`
	Retired   []string                   `json:"retired"`
	Refusals  map[string]RefusalBudget   `json:"refusals"`
	TrustIDs  map[string]int64           `json:"-"`
	Unpicked  map[string]UnpickedEntry   `json:"-"`
}

func (d StateData) clone() StateData {
	cp := StateData{
		Version:   d.Version,
		Slot:      d.Slot,
		Active:    d.Active.clone(),
		Ambiguous: make(map[string]AmbiguousIntent, len(d.Ambiguous)),
		Retired:   slices.Clone(d.Retired),
		Refusals:  make(map[string]RefusalBudget, len(d.Refusals)),
	}
	if cp.Retired == nil {
		cp.Retired = []string{}
	}
	if d.OwnerID != nil {
		o := *d.OwnerID
		cp.OwnerID = &o
	}
	for k, v := range d.Ambiguous {
		cp.Ambiguous[k] = v.clone()
	}
	for k, v := range d.Refusals {
		cp.Refusals[k] = v
	}
	if d.TrustIDs != nil {
		cp.TrustIDs = make(map[string]int64, len(d.TrustIDs))
		for k, v := range d.TrustIDs {
			cp.TrustIDs[k] = v
		}
	}
	if len(d.Unpicked) > 0 {
		cp.Unpicked = make(map[string]UnpickedEntry, len(d.Unpicked))
		for k, v := range d.Unpicked {
			cp.Unpicked[k] = v
		}
	}
	return cp
}

func marshalStateData(d StateData) ([]byte, error) {
	out := map[string]any{
		"version":   d.Version,
		"slot":      d.Slot,
		"owner_id":  d.OwnerID,
		"active":    d.Active,
		"ambiguous": d.Ambiguous,
		"retired":   d.Retired,
		"refusals":  d.Refusals,
	}
	if d.Ambiguous == nil {
		out["ambiguous"] = map[string]AmbiguousIntent{}
	}
	if d.Retired == nil {
		out["retired"] = []string{}
	}
	if d.Refusals == nil {
		out["refusals"] = map[string]RefusalBudget{}
	}
	if d.TrustIDs != nil {
		out["trust_ids"] = d.TrustIDs
	}
	if len(d.Unpicked) > 0 {
		out["unpicked"] = d.Unpicked
	}
	// Go's json.Marshal uses compact separators (",", ":") matching Python's json.dump(..., separators=(",", ":")).
	return json.Marshal(out)
}

type StorePatch struct {
	SetOwnerID   bool
	OwnerID      int64
	SetActive    bool
	Active       *ActiveState
	SetAmbiguous bool
	Ambiguous    map[string]AmbiguousIntent
	SetRetired   bool
	Retired      []string
	SetRefusals  bool
	Refusals     map[string]RefusalBudget
	SetTrustIDs  bool
	TrustIDs     map[string]int64
	SetUnpicked  bool
	Unpicked     map[string]UnpickedEntry
}

type Store struct {
	Directory string
	StateFile string
	Data      StateData
	SaveHook  func(patch StorePatch) error
}

func loadStore(directory, stateFile, slot string) (*Store, error) {
	if slot == "" {
		slot = currentSlot.Slot
	}
	fullPath := filepath.Join(directory, stateFile)
	raw, err := os.ReadFile(fullPath)
	if err != nil {
		if errors.Is(err, syscall.ENOENT) {
			return &Store{
				Directory: directory,
				StateFile: stateFile,
				Data: StateData{
					Version:   2,
					Slot:      slot,
					OwnerID:   nil,
					Active:    nil,
					Ambiguous: map[string]AmbiguousIntent{},
					Retired:   []string{},
					Refusals:  map[string]RefusalBudget{},
				},
			}, nil
		}
		return nil, newStateError(fmt.Sprintf("cannot read %s; reconcile persisted state before restarting", stateFile))
	}
	decoded, err := decodeStrictJSON(raw)
	if err != nil {
		return nil, newStateError(fmt.Sprintf("cannot read %s; reconcile persisted state before restarting", stateFile))
	}
	parsed, ok := parseAndValidateState(decoded, slot)
	if !ok {
		return nil, newStateError(fmt.Sprintf("invalid %s; reconcile persisted state before restarting", stateFile))
	}
	return &Store{
		Directory: directory,
		StateFile: stateFile,
		Data:      parsed,
	}, nil
}

func parseAndValidateState(decoded any, slot string) (StateData, bool) {
	data, ok := decoded.(map[string]any)
	if !ok {
		return StateData{}, false
	}
	required := []string{"version", "slot", "owner_id", "active", "ambiguous", "retired", "refusals"}
	for k := range data {
		if k != "trust_ids" && k != "unpicked" && !slices.Contains(required, k) {
			return StateData{}, false
		}
	}
	for _, k := range required {
		if _, exists := data[k]; !exists {
			return StateData{}, false
		}
	}

	version, okVer := positiveInt(data["version"])
	slotStr, okSlot := data["slot"].(string)
	ownerID, okOwner := positiveInt(data["owner_id"])
	retiredRaw, okRet := data["retired"].([]any)
	ambiguousRaw, okAmb := data["ambiguous"].(map[string]any)
	refusalsRaw, okRef := data["refusals"].(map[string]any)
	if !okVer || version != 2 || !okSlot || slotStr != slot || !okOwner || !okRet || !okAmb || !okRef {
		return StateData{}, false
	}

	retired := make([]string, len(retiredRaw))
	for i, item := range retiredRaw {
		h, ok := handleOKAny(item)
		if !ok {
			return StateData{}, false
		}
		retired[i] = h
	}

	var trustIDs map[string]int64
	if rawTrust, present := data["trust_ids"]; present {
		tMap, ok := rawTrust.(map[string]any)
		if !ok {
			return StateData{}, false
		}
		trustIDs = make(map[string]int64, len(tMap))
		for login, rawVal := range tMap {
			id, okID := positiveInt(rawVal)
			if !matches(loginNameRe, login) || login != asciiLower(login) || !okID {
				return StateData{}, false
			}
			trustIDs[login] = id
		}
	}

	refusals := make(map[string]RefusalBudget, len(refusalsRaw))
	for handle, rawBudget := range refusalsRaw {
		if !handleOK(handle) {
			return StateData{}, false
		}
		bMap, ok := rawBudget.(map[string]any)
		if !ok || len(bMap) != 2 {
			return StateData{}, false
		}
		cnt, okCnt := positiveInt(bMap["count"])
		firstAt, okFirst := validTimestamp(bMap["first_at"])
		if !okCnt || cnt > refusalLimit || !okFirst {
			return StateData{}, false
		}
		refusals[handle] = RefusalBudget{Count: cnt, FirstAt: firstAt}
	}

	var unpicked map[string]UnpickedEntry
	if rawUnpicked, present := data["unpicked"]; present {
		uMap, ok := rawUnpicked.(map[string]any)
		if !ok {
			return StateData{}, false
		}
		if len(uMap) > 0 {
			unpicked = make(map[string]UnpickedEntry, len(uMap))
		}
		for handle, rawEntry := range uMap {
			if !handleOK(handle) {
				return StateData{}, false
			}
			// Older dispatchers stored only the count and kept the backoff in memory.
			if legacyCount, okLegacy := positiveInt(rawEntry); okLegacy {
				unpicked[handle] = UnpickedEntry{Count: legacyCount, RetryAt: 0}
				continue
			}
			eMap, ok := rawEntry.(map[string]any)
			if !ok || len(eMap) != 2 {
				return StateData{}, false
			}
			cnt, okCnt := positiveInt(eMap["count"])
			if !okCnt {
				return StateData{}, false
			}
			// 0 is a migrated count: due now.
			var retryAt float64
			if zeroInt, okZero := exactInt(eMap["retry_at"]); okZero && zeroInt == 0 {
				retryAt = 0
			} else if ts, okTS := validTimestamp(eMap["retry_at"]); okTS {
				retryAt = ts
			} else {
				return StateData{}, false
			}
			unpicked[handle] = UnpickedEntry{Count: cnt, RetryAt: retryAt}
		}
	}

	nameRe := runnerPattern(slot)
	ambiguous := make(map[string]AmbiguousIntent, len(ambiguousRaw))
	for handle, rawIntent := range ambiguousRaw {
		if !handleOK(handle) {
			return StateData{}, false
		}
		iMap, ok := rawIntent.(map[string]any)
		if !ok {
			return StateData{}, false
		}
		_, hasName := iMap["name"]
		rawRunners, hasRunners := iMap["runners"]
		rawAbsent, hasAbsent := iMap["absent_since"]
		expectedLen := 2
		if hasAbsent {
			expectedLen = 3
		}
		if !hasName || !hasRunners || len(iMap) != expectedLen {
			return StateData{}, false
		}
		rName, okName := matchesAny(nameRe, iMap["name"])
		if !okName {
			return StateData{}, false
		}
		var absentPtr *int64
		if hasAbsent {
			as, okAS := positiveInt(rawAbsent)
			if rawRunners != nil || !okAS {
				return StateData{}, false
			}
			absentPtr = &as
		}
		var runnersPtr *[]RunnerID
		if rawRunners != nil {
			rList, ok := rawRunners.([]any)
			if !ok || len(rList) == 0 {
				return StateData{}, false
			}
			parsedRunners := make([]RunnerID, len(rList))
			for i, item := range rList {
				rid, ok := parseRunnerID(item)
				if !ok {
					return StateData{}, false
				}
				parsedRunners[i] = rid
			}
			runnersPtr = &parsedRunners
		}
		ambiguous[handle] = AmbiguousIntent{
			Name:        rName,
			Runners:     runnersPtr,
			AbsentSince: absentPtr,
		}
	}

	var activePtr *ActiveState
	if data["active"] != nil {
		aMap, ok := data["active"].(map[string]any)
		if !ok {
			return StateData{}, false
		}
		reqActive := []string{"handle", "name", "runner", "phase", "queued_at"}
		for k := range aMap {
			if k != "picked_up_at" && k != "trusted" && k != "revalidate_by" && !slices.Contains(reqActive, k) {
				return StateData{}, false
			}
		}
		for _, k := range reqActive {
			if _, exists := aMap[k]; !exists {
				return StateData{}, false
			}
		}
		aHandle, okH := handleOKAny(aMap["handle"])
		aName, okN := matchesAny(nameRe, aMap["name"])
		aPhase, okP := aMap["phase"].(string)
		if !okH || !okN || !okP || !slices.Contains([]string{"intent", "registered", "start", "cleanup", "release"}, aPhase) {
			return StateData{}, false
		}

		var pickedUpPtr *float64
		if rawPicked, hasPicked := aMap["picked_up_at"]; hasPicked {
			ts, okTS := validTimestamp(rawPicked)
			if aPhase != "start" || !okTS {
				return StateData{}, false
			}
			pickedUpPtr = &ts
		}

		var trustedPtr *TrustedProof
		if rawTrusted, hasTrusted := aMap["trusted"]; hasTrusted {
			if pickedUpPtr == nil {
				return StateData{}, false
			}
			tMap, ok := rawTrusted.(map[string]any)
			if !ok || len(tMap) != 2 {
				return StateData{}, false
			}
			taskID, okT := positiveInt(tMap["task_id"])
			runID, okR := positiveInt(tMap["run_id"])
			if !okT || !okR {
				return StateData{}, false
			}
			trustedPtr = &TrustedProof{TaskID: taskID, RunID: runID}
		}

		var revalidatePtr *float64
		if rawRev, hasRev := aMap["revalidate_by"]; hasRev {
			ts, okTS := validTimestamp(rawRev)
			if trustedPtr == nil || !okTS {
				return StateData{}, false
			}
			revalidatePtr = &ts
		}

		var runnerPtr *RunnerID
		var queuedPtr *float64
		if aPhase == "intent" {
			if aMap["runner"] != nil || aMap["queued_at"] != nil {
				return StateData{}, false
			}
		} else {
			rid, okRID := parseRunnerID(aMap["runner"])
			if !okRID {
				return StateData{}, false
			}
			runnerPtr = &rid
			if aPhase == "start" {
				ts, okTS := validTimestamp(aMap["queued_at"])
				if !okTS {
					return StateData{}, false
				}
				queuedPtr = &ts
			} else if aMap["queued_at"] != nil {
				return StateData{}, false
			}
		}

		activePtr = &ActiveState{
			Handle:       aHandle,
			Name:         aName,
			Runner:       runnerPtr,
			Phase:        aPhase,
			QueuedAt:     queuedPtr,
			PickedUpAt:   pickedUpPtr,
			Trusted:      trustedPtr,
			RevalidateBy: revalidatePtr,
		}
	}

	return StateData{
		Version:   version,
		Slot:      slot,
		OwnerID:   &ownerID,
		Active:    activePtr,
		Ambiguous: ambiguous,
		Retired:   retired,
		Refusals:  refusals,
		TrustIDs:  trustIDs,
		Unpicked:  unpicked,
	}, true
}

func writeAllFD(fd int, data []byte) error {
	for len(data) > 0 {
		n, err := syscall.Write(fd, data)
		if err != nil {
			if errors.Is(err, syscall.EINTR) {
				continue
			}
			return err
		}
		data = data[n:]
	}
	return nil
}

func (s *Store) Save(patch StorePatch) error {
	if s.SaveHook != nil {
		if err := s.SaveHook(patch); err != nil {
			return err
		}
	}
	next := s.Data.clone()
	if patch.SetOwnerID {
		o := patch.OwnerID
		next.OwnerID = &o
	}
	if patch.SetActive {
		next.Active = patch.Active.clone()
	}
	if patch.SetAmbiguous {
		next.Ambiguous = make(map[string]AmbiguousIntent, len(patch.Ambiguous))
		for k, v := range patch.Ambiguous {
			next.Ambiguous[k] = v.clone()
		}
	}
	if patch.SetRetired {
		next.Retired = slices.Clone(patch.Retired)
		if next.Retired == nil {
			next.Retired = []string{}
		}
	}
	if patch.SetRefusals {
		next.Refusals = make(map[string]RefusalBudget, len(patch.Refusals))
		for k, v := range patch.Refusals {
			next.Refusals[k] = v
		}
	}
	if patch.SetTrustIDs {
		if patch.TrustIDs == nil {
			next.TrustIDs = nil
		} else {
			next.TrustIDs = make(map[string]int64, len(patch.TrustIDs))
			for k, v := range patch.TrustIDs {
				next.TrustIDs[k] = v
			}
		}
	}
	if patch.SetUnpicked {
		if len(patch.Unpicked) == 0 {
			next.Unpicked = nil
		} else {
			next.Unpicked = make(map[string]UnpickedEntry, len(patch.Unpicked))
			for k, v := range patch.Unpicked {
				next.Unpicked[k] = v
			}
		}
	}
	if len(next.Unpicked) == 0 {
		next.Unpicked = nil
	}

	encoded, err := marshalStateData(next)
	if err != nil {
		return newStateError(fmt.Sprintf("cannot persist %s; check the dispatcher state directory", s.StateFile))
	}

	persist := func() error {
		dirFD, err := syscall.Open(s.Directory, dirFlags, 0)
		if err != nil {
			return err
		}
		defer syscall.Close(dirFD)

		tmp := s.StateFile + ".tmp"
		fd, err := syscall.Openat(dirFD, tmp, syscall.O_WRONLY|syscall.O_CREAT|syscall.O_TRUNC|syscall.O_NOFOLLOW|syscall.O_CLOEXEC, 0o600)
		if err != nil {
			return err
		}
		writeErr := writeAllFD(fd, encoded)
		syncErr := syscall.Fsync(fd)
		closeErr := syscall.Close(fd)
		if writeErr != nil || syncErr != nil || closeErr != nil {
			return errors.New("write or fsync failed")
		}
		if err := syscall.Renameat(dirFD, tmp, dirFD, s.StateFile); err != nil {
			return err
		}
		return syscall.Fsync(dirFD)
	}
	if err := persist(); err != nil {
		return newStateError(fmt.Sprintf("cannot persist %s; check the dispatcher state directory", s.StateFile))
	}
	s.Data = next
	return nil
}

// Claims implements pool-wide arbitration. The durable state, not a PID or the age of a file, owns a claim.
type Claims struct {
	Directory string
	States    map[string]string
	Pool      *Pool
	Slot      string
}

func newClaims(root string, states map[string]string, pool *Pool, slot string) *Claims {
	if slot == "" {
		slot = currentSlot.Slot
	}
	return &Claims{
		Directory: filepath.Join(root, pool.Key),
		States:    states,
		Pool:      pool,
		Slot:      slot,
	}
}

func (c *Claims) withLock(fn func(fd int) error) error {
	if err := syscall.Mkdir(c.Directory, 0o700); err != nil && !errors.Is(err, syscall.EEXIST) {
		return newStateError("cannot update the dispatcher claim directory; refusing dispatch")
	}
	fd, err := syscall.Open(c.Directory, dirFlags, 0)
	if err != nil {
		return newStateError("cannot update the dispatcher claim directory; refusing dispatch")
	}
	defer syscall.Close(fd)
	for {
		err = syscall.Flock(fd, syscall.LOCK_EX)
		if !errors.Is(err, syscall.EINTR) {
			break
		}
	}
	if err != nil {
		return newStateError("cannot update the dispatcher claim directory; refusing dispatch")
	}
	return fn(fd)
}

func (c *Claims) ledger(store *Store) (map[string]bool, map[string]bool, map[string]UnpickedEntry, error) {
	claims := make(map[string]bool)
	blocked := make(map[string]bool)
	missed := make(map[string]UnpickedEntry)

	slots := make([]string, 0, len(c.States))
	for s := range c.States {
		slots = append(slots, s)
	}
	slices.Sort(slots)

	for _, slot := range slots {
		directory := c.States[slot]
		var data StateData
		if slot == c.Slot {
			data = store.Data
		} else {
			peerStore, err := loadStore(directory, c.Pool.StateFile, slot)
			if err != nil {
				return nil, nil, nil, err
			}
			data = peerStore.Data
		}
		handles := make([]string, 0, len(data.Ambiguous)+1)
		for h := range data.Ambiguous {
			handles = append(handles, h)
		}
		if data.Active != nil {
			handles = append(handles, data.Active.Handle)
		}
		for _, handle := range handles {
			digest := handleDigest(handle)
			if claims[digest] {
				return nil, nil, nil, newStateError("conflicting durable claims; reconcile dispatcher state before polling")
			}
			claims[digest] = true
		}
		for _, h := range data.Retired {
			blocked[h] = true
		}
		// The slot that saw a definite refusal owns that handle's budget.
		if slot != c.Slot {
			for h := range data.Refusals {
				blocked[h] = true
			}
		}
		// Missed pickups are shared: any slot may retry once every slot's backoff has passed.
		for handle, entry := range data.Unpicked {
			seen := missed[handle]
			missed[handle] = UnpickedEntry{
				Count:   max(seen.Count, entry.Count),
				RetryAt: max(seen.RetryAt, entry.RetryAt),
			}
		}
	}
	return claims, blocked, missed, nil
}

func createClaimFile(dirFD int, digest string) (bool, error) {
	fd, err := syscall.Openat(dirFD, digest, syscall.O_WRONLY|syscall.O_CREAT|syscall.O_EXCL|syscall.O_NOFOLLOW|syscall.O_CLOEXEC, 0o600)
	if err != nil {
		if errors.Is(err, syscall.EEXIST) {
			return false, nil
		}
		return false, newStateError("cannot update the dispatcher claim directory; refusing dispatch")
	}
	_ = syscall.Close(fd)
	return true, nil
}

func (c *Claims) Recover(store *Store) error {
	// Rebuild before polling, even after a host reboot where /run is empty and
	// a peer with an active or ambiguous registration has not started yet.
	return c.withLock(func(fd int) error {
		claims, _, _, err := c.ledger(store)
		if err != nil {
			return err
		}
		dupFD, _, errno := syscall.Syscall(syscall.SYS_FCNTL, uintptr(fd), syscall.F_DUPFD_CLOEXEC, 0)
		if errno != 0 {
			return newStateError("cannot update the dispatcher claim directory; refusing dispatch")
		}
		dirFile := os.NewFile(dupFD, c.Directory)
		names, readErr := dirFile.Readdirnames(-1)
		_ = dirFile.Close()
		if readErr != nil {
			return newStateError("cannot update the dispatcher claim directory; refusing dispatch")
		}
		for _, digest := range names {
			if matches(claimNameRe, digest) && !claims[digest] {
				if err := syscall.Unlinkat(fd, digest); err != nil && !errors.Is(err, syscall.ENOENT) {
					return newStateError("cannot update the dispatcher claim directory; refusing dispatch")
				}
			}
		}
		for digest := range claims {
			if _, err := createClaimFile(fd, digest); err != nil {
				return err
			}
		}
		return nil
	})
}

func (c *Claims) PinUser(store *Store, login string, lookup func() (int64, error)) (int64, error) {
	reconcile := func(candidate *int64) (*int64, error) {
		var result *int64
		err := c.withLock(func(_ int) error {
			ids := make(map[int64]bool)
			_, localPinned := store.Data.TrustIDs[login]
			if localPinned {
				ids[store.Data.TrustIDs[login]] = true
			}
			for slot, directory := range c.States {
				if slot == c.Slot {
					continue
				}
				peerStore, err := loadStore(directory, c.Pool.StateFile, slot)
				if err != nil {
					return err
				}
				if id, ok := peerStore.Data.TrustIDs[login]; ok {
					ids[id] = true
				}
			}
			if len(ids) > 1 {
				return newAPIError(fmt.Sprintf("slots pinned trust user %s to different accounts; reconcile the account", login))
			}
			var account *int64
			for id := range ids {
				v := id
				account = &v
			}
			if account == nil {
				account = candidate
			}
			if account != nil && !localPinned {
				nextPins := make(map[string]int64, len(store.Data.TrustIDs)+1)
				for k, v := range store.Data.TrustIDs {
					nextPins[k] = v
				}
				nextPins[login] = *account
				if err := store.Save(StorePatch{SetTrustIDs: true, TrustIDs: nextPins}); err != nil {
					return err
				}
				logMsg(c.Slot, c.Pool, fmt.Sprintf("pinned trust user %s to account %d", login, *account))
			}
			result = account
			return nil
		})
		return result, err
	}

	// No forge requests under the pool claim lock. Re-read peer pins before
	// publishing, so concurrent startup cannot write conflicting first IDs.
	account, err := reconcile(nil)
	if err != nil {
		return 0, err
	}
	if account != nil {
		return *account, nil
	}
	lookedUp, err := lookup()
	if err != nil {
		return 0, err
	}
	account, err = reconcile(&lookedUp)
	if err != nil {
		return 0, err
	}
	return *account, nil
}

// Deferred returns handles some slot booted without pickup whose shared retry time is still ahead.
func (c *Claims) Deferred(store *Store, now float64) (map[string]bool, error) {
	var shared map[string]UnpickedEntry
	err := c.withLock(func(_ int) error {
		var lerr error
		_, _, shared, lerr = c.ledger(store)
		return lerr
	})
	if err != nil {
		return nil, err
	}
	out := make(map[string]bool)
	for handle, entry := range shared {
		if deferring(entry.RetryAt, now) {
			out[handle] = true
		}
	}
	return out, nil
}

// Missed records a boot without pickup and drops the claim; returns the shared count and delay.
func (c *Claims) Missed(store *Store, handle string, now float64) (int64, int64, error) {
	var count, delay int64
	err := c.withLock(func(fd int) error {
		_, _, shared, err := c.ledger(store)
		if err != nil {
			return err
		}
		count = shared[handle].Count + 1
		delay = unpickedDelay(count)
		nextUnpicked := make(map[string]UnpickedEntry, len(store.Data.Unpicked)+1)
		for k, v := range store.Data.Unpicked {
			nextUnpicked[k] = v
		}
		nextUnpicked[handle] = UnpickedEntry{
			Count:   count,
			RetryAt: now + float64(delay),
		}
		if err := store.Save(StorePatch{
			SetActive:   true,
			Active:      nil,
			SetUnpicked: true,
			Unpicked:    nextUnpicked,
		}); err != nil {
			return err
		}
		if err := syscall.Unlinkat(fd, handleDigest(handle)); err != nil && !errors.Is(err, syscall.ENOENT) {
			return newStateError("cannot update the dispatcher claim directory; refusing dispatch")
		}
		return nil
	})
	return count, delay, err
}

type ReservedJob struct {
	Job    JobRow
	Digest string
	Active *ActiveState
}

func randomHex16() (string, error) {
	var buf [16]byte
	if _, err := rand.Read(buf[:]); err != nil {
		return "", err
	}
	return hex.EncodeToString(buf[:]), nil
}

func (c *Claims) Reserve(store *Store, jobs []JobRow, now float64) (*ReservedJob, error) {
	var reserved *ReservedJob
	err := c.withLock(func(fd int) error {
		claims, blocked, missed, err := c.ledger(store)
		if err != nil {
			return err
		}
		// Count durable claims under the same lock as O_EXCL. Stale marker files do not
		// consume capacity; unresolved registrations do, even before a peer restarts.
		if int64(len(claims)) >= c.Pool.MaxSlots {
			return nil
		}
		for _, job := range jobs {
			handle := job.Handle
			digest := handleDigest(handle)
			if blocked[handle] || claims[digest] {
				continue
			}
			if m, hasM := missed[handle]; hasM && deferring(m.RetryAt, now) {
				continue
			}
			created, err := createClaimFile(fd, digest)
			if err != nil {
				return err
			}
			if !created {
				// A process may have died after O_EXCL but before saving
				// its intent. The locked ledger proves there was no POST.
				if err := syscall.Unlinkat(fd, digest); err != nil {
					return newStateError("cannot update the dispatcher claim directory; refusing dispatch")
				}
				recreated, err := createClaimFile(fd, digest)
				if err != nil {
					return err
				}
				if !recreated {
					return newStateError("claim changed outside the dispatcher lock")
				}
			}
			randPart, err := randomHex16()
			if err != nil {
				return newStateError("cannot update the dispatcher claim directory; refusing dispatch")
			}
			active := &ActiveState{
				Handle:   handle,
				Name:     fmt.Sprintf("eph-%s-%s-%s", digest, runnerNamespace(c.Slot), randPart),
				Runner:   nil,
				Phase:    "intent",
				QueuedAt: nil,
			}
			if err := store.Save(StorePatch{SetActive: true, Active: active}); err != nil {
				return err
			}
			reserved = &ReservedJob{
				Job:    job,
				Digest: digest,
				Active: active.clone(),
			}
			return nil
		}
		return nil
	})
	return reserved, err
}

func (c *Claims) Finish(store *Store, handles []string, patch StorePatch) error {
	return c.withLock(func(fd int) error {
		// Persist the proof of cleanup before dropping the claim; a crash
		// between the two only leaves a stale, reclaimable marker.
		if err := store.Save(patch); err != nil {
			return err
		}
		for _, handle := range handles {
			if err := syscall.Unlinkat(fd, handleDigest(handle)); err != nil && !errors.Is(err, syscall.ENOENT) {
				return newStateError("cannot update the dispatcher claim directory; refusing dispatch")
			}
		}
		return nil
	})
}
