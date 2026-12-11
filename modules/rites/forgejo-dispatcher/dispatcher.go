// Dispatch one targeted Forgejo job at a time to one fixed disposable slot (--slot).
//
// Every boot is untrusted. With --trusted-jobs, a picked-up job in a pool's trust allowlist is mapped exactly:
// job task_id -> repository task -> run_number -> run. Only then can the dispatcher deliver the CI signing key
// and ncps netrc to the slot's root-only trust share. Any doubt means nothing is delivered. With --trusted-egress,
// only after a successful delivery, the slot host also moves the run's HTTPS to the guard onto its second SNAT
// source (slotctl `egress trusted`); withdraw, scrub and the VM's stop end it.
//
// The dispatcher only decides. Every slot side effect (systemd units, staged credentials, disk images, the trust
// share) goes through forgejo-slotctl (--slotctl), one validated verb per call.
package main

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"syscall"
	"unicode"
	"unicode/utf8"
)

const (
	defaultSlot    = "ryza-eph-1"
	defaultMachine = "ryza"

	poll               = 7
	busyPollFast       = 15
	busyFastWindow     = 5 * 60
	busyPoll           = 60
	stopRetry          = 90 // Longer than the slot's TimeoutStopSec (30 s) plus SIGKILL.
	inventoryPoll      = 5 * 60
	intentExpiry       = 24 * 60 * 60
	refusalLimit       = 3
	refusalSpan        = 60 * 60
	preStartMaxBackoff = 60
	// A boot without pickup while the job still waits. Forgejo 15 lists a job held behind a
	// concurrency group as plain waiting, so back off (shared by all slots) and never retire it.
	unpickedBackoff         = 60
	unpickedMaxBackoff      = 30 * 60
	startMaxBackoff         = 10 * 60
	startEscalate           = 5
	offlineInitialBackoff   = 15
	offlineMaxBackoff       = 60
	offlineReminderInterval = 60 * 60
	preClaimPolicyTTL       = 60
	preClaimTickBudget      = 10

	defaultPauseFile     = "/run/forgejo-ephemeral-dispatcher/pause"
	defaultHostPauseFile = "/run/forgejo-ephemeral/pause"
	defaultClaimRoot     = "/run/forgejo-ephemeral/claims"

	requestTimeout = 10.0
	maxResponse    = 2 * 1024 * 1024
	dirFlags       = syscall.O_RDONLY | syscall.O_DIRECTORY | syscall.O_NOFOLLOW | syscall.O_CLOEXEC

	// Trusted-job credential delivery (HOM-31).
	actionsUser   = -2 // Forgejo's "forgejo-actions" user, the trigger user of every scheduled run.
	sccacheFile   = "sccache-credentials"
	sccacheROFile = "sccache-ro-credentials"

	trustDeadline  = 10 * 60
	taskPages      = 5
	noRun          = "none"
	maxRunResponse = 8 * 1024 * 1024 // One run, but its event_payload carries PR bodies and commit lists.

	// Push-first claim ordering. Within a pool, jobs whose run is a push to the default branch are
	// claimed before other jobs; each group keeps the current oldest-first order. Only ordering changes:
	// trust, claims, the space check, pauses, backoff and the untrusted limit are untouched.
	pushProbeMax = 16   // Run probes per tick per pool; the rest stay unclassified (oldest-first) until next tick.
	pushClassMax = 4096 // Cached job classifications; halved (oldest first) when exceeded.
)

var (
	supportUnits = []string{"tap-interfaces", "macvtap-interfaces", "pci-devices", "virtiofsd", "set-booted"}
	forges       = map[string]string{
		"ugalabugala": "forge.ugalabugala.org",
		"noosphere":   "forge.noosphere.uk",
	}

	// Go's regexp limits {min,max} repeat counts to 1000; 1000*4 + 96 = 4096.
	printable1To4096 = `[!-~]{1,1000}[!-~]{0,1000}[!-~]{0,1000}[!-~]{0,1000}[!-~]{0,96}`

	claimNameRe = regexp.MustCompile(`\A[0-9a-f]{12}\z`)
	tokenRe     = regexp.MustCompile(`\A` + printable1To4096 + `\z`)
	uuidRe      = regexp.MustCompile(`\A[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\z`)
	repoNameRe  = regexp.MustCompile(`\A[A-Za-z0-9._-]{1,100}\z`)

	trustFiles   = []string{"ncps-netrc", "ci-signing-key"} // The upload pair; slotctl writes it in this order.
	trustSources = map[string]string{
		"ncps-netrc":     "trusted-ncps-netrc",
		"ci-signing-key": "trusted-ci-signing-key",
	}

	// What slotctl observe may report as a unit's last result (slotctl folds anything else into "other result").
	results = []string{"success", "timeout", "exit-code", "signal", "core-dump", "resources", "start-limit-hit", "other result"}

	trustShapes = map[string]*regexp.Regexp{
		"ci-signing-key": regexp.MustCompile(`\A[A-Za-z0-9._-]{1,255}:[A-Za-z0-9+/]{20,400}={0,2}\n?\z`),
		"ncps-netrc":     regexp.MustCompile(`\Amachine ncps\.noosphere\.uk\nlogin [!-~]{1,255}\npassword ` + printable1To4096 + `\n?\z`),
		sccacheFile:      regexp.MustCompile(`\A\[default\]\naws_access_key_id = GK[0-9a-f]{24}\naws_secret_access_key = [0-9a-f]{64}\n\z`),
	}

	runnerStatuses = []string{"offline", "idle", "active"}

	// All configured names used in paths, runner names or query strings must be plain components.
	slotNameRe    = regexp.MustCompile(`\A[a-z][a-z0-9-]{0,62}\z`)
	loginNameRe   = regexp.MustCompile(`\A[A-Za-z0-9][A-Za-z0-9._-]{0,39}\z`)
	labelNameRe   = regexp.MustCompile(`\A[A-Za-z0-9][A-Za-z0-9._-]{0,63}\z`)
	positiveDecRe = regexp.MustCompile(`\A[1-9][0-9]*\z`)
)

// One process serves one slot. The forge and queue belong to each pool, not to the process.
type SlotIdentity struct {
	Slot    string
	Machine string
	VM      string
	Support []string
	NameRe  *regexp.Regexp
}

var currentSlot = mustConfigure(defaultSlot, defaultMachine)

func runnerNamespace(slot string) string {
	// Keep recognizing the Ryza pilot's durable registrations after the unit rename.
	if slot == "ryza-eph-1" {
		return "ryza"
	}
	return slot
}

func runnerPattern(slot string) *regexp.Regexp {
	return regexp.MustCompile(`\Aeph-[0-9a-f]{12}-` + regexp.QuoteMeta(runnerNamespace(slot)) + `-[0-9a-f]{32}\z`)
}

func buildSlotIdentity(slot, machine string) (SlotIdentity, error) {
	if !matches(slotNameRe, slot) {
		return SlotIdentity{}, errors.New("invalid slot")
	}
	if !matches(slotNameRe, machine) {
		return SlotIdentity{}, errors.New("invalid machine")
	}
	support := make([]string, len(supportUnits))
	for i, name := range supportUnits {
		support[i] = fmt.Sprintf("microvm-%s@%s.service", name, slot)
	}
	return SlotIdentity{
		Slot:    slot,
		Machine: machine,
		VM:      fmt.Sprintf("microvm@%s.service", slot),
		Support: support,
		NameRe:  runnerPattern(slot),
	}, nil
}

func mustConfigure(slot, machine string) SlotIdentity {
	id, err := buildSlotIdentity(slot, machine)
	if err != nil {
		panic(err)
	}
	return id
}

// configure points the process-wide default identity at one slot on one machine.
func configure(slot, machine string) error {
	id, err := buildSlotIdentity(slot, machine)
	if err != nil {
		return err
	}
	currentSlot = id
	return nil
}

// APIError carries only fixed labels and HTTP status in API diagnostics.
type APIError struct {
	Message string
}

func newAPIError(msg string) *APIError {
	return &APIError{Message: msg}
}

func (e *APIError) Error() string {
	return e.Message
}

type HTTPError struct {
	APIError
	Status int
}

func newHTTPError(operation string, status int) *HTTPError {
	hint := ""
	if status == 401 || status == 403 {
		hint = "; verify the PAT and its write:user, write:organization (org pools), and read:repository (trust) scopes"
	}
	return &HTTPError{
		APIError: APIError{Message: fmt.Sprintf("Forgejo %s: HTTP %d%s", operation, status, hint)},
		Status:   status,
	}
}

// SlotError is a safe diagnostic for a slot that cannot be reused yet.
type SlotError struct {
	Message string
}

func newSlotError(msg string) *SlotError {
	return &SlotError{Message: msg}
}

func (e *SlotError) Error() string {
	return e.Message
}

// TransportError means SSH could not reach the remote slot host (OpenSSH exit 255 or timeout).
// Unwrap exposes the underlying SlotError so callers without --allow-offline treat it identically
// to any other non-fatal slot error.
type TransportError struct {
	SlotError
}

func newTransportError(msg string) *TransportError {
	return &TransportError{SlotError: SlotError{Message: msg}}
}

func (e *TransportError) Unwrap() error {
	return &e.SlotError
}

// StartRefusedError means slotctl explicitly refused before asking systemd to queue a start.
type StartRefusedError struct {
	SlotError
}

func newStartRefusedError(msg string) *StartRefusedError {
	return &StartRefusedError{SlotError: SlotError{Message: msg}}
}

// EgressRefusedError means the slot host will not use its trusted source for this run (it may belong to another host).
type EgressRefusedError struct {
	SlotError
}

func newEgressRefusedError(msg string) *EgressRefusedError {
	return &EgressRefusedError{SlotError: SlotError{Message: msg}}
}

// StateError means durable state could not be trusted or updated; restart without more side effects.
type StateError struct {
	Message string
}

func newStateError(msg string) *StateError {
	return &StateError{Message: msg}
}

func (e *StateError) Error() string {
	return e.Message
}

// TrustCredentialError carries only a fixed systemd credential name in the log.
type TrustCredentialError struct {
	Source string
}

func (e *TrustCredentialError) Error() string {
	return e.Source
}

type UsageError struct {
	Message string
}

func (e *UsageError) Error() string {
	return e.Message
}

// jsonNumber preserves whether a JSON number token had an integer or floating-point lexical form,
// matching Python's json.loads distinction between int and float.
type jsonNumber struct {
	raw   string
	isInt bool
}

func positiveInt(v any) (int64, bool) {
	switch n := v.(type) {
	case jsonNumber:
		if !n.isInt {
			return 0, false
		}
		val, err := strconv.ParseInt(n.raw, 10, 64)
		return val, err == nil && val > 0
	case int64:
		return n, n > 0
	case int:
		return int64(n), n > 0
	default:
		return 0, false
	}
}

func nonnegInt(v any) (int64, bool) {
	switch n := v.(type) {
	case jsonNumber:
		if !n.isInt {
			return 0, false
		}
		val, err := strconv.ParseInt(n.raw, 10, 64)
		return val, err == nil && val >= 0
	case int64:
		return n, n >= 0
	case int:
		return int64(n), n >= 0
	default:
		return 0, false
	}
}

func exactInt(v any) (int64, bool) {
	switch n := v.(type) {
	case jsonNumber:
		if !n.isInt {
			return 0, false
		}
		val, err := strconv.ParseInt(n.raw, 10, 64)
		return val, err == nil
	case int64:
		return n, true
	case int:
		return int64(n), true
	default:
		return 0, false
	}
}

func validTimestamp(v any) (float64, bool) {
	switch n := v.(type) {
	case jsonNumber:
		val, err := strconv.ParseFloat(n.raw, 64)
		if err != nil || math.IsNaN(val) || math.IsInf(val, 0) || val <= 0 || val > math.MaxFloat64 {
			return 0, false
		}
		return val, true
	case float64:
		if math.IsNaN(n) || math.IsInf(n, 0) || n <= 0 || n > math.MaxFloat64 {
			return 0, false
		}
		return n, true
	case int64:
		if n <= 0 {
			return 0, false
		}
		return float64(n), true
	default:
		return 0, false
	}
}

func unpickedDelay(count int64) int64 {
	shift := min(count-1, 16)
	if shift < 0 {
		shift = 0
	}
	return min(unpickedMaxBackoff, int64(unpickedBackoff)*(int64(1)<<shift))
}

func deferring(retryAt, now float64) bool {
	// A retry time beyond the cap is a clock step (or a file written under a bad clock):
	// don't let it hold the job, a backwards step then costs at most one cap interval.
	return now < retryAt && retryAt <= now+unpickedMaxBackoff
}

func matches(pattern *regexp.Regexp, value string) bool {
	return pattern.MatchString(value)
}

func matchesAny(pattern *regexp.Regexp, value any) (string, bool) {
	s, ok := value.(string)
	if !ok || !pattern.MatchString(s) {
		return "", false
	}
	return s, true
}

func handleOK(value string) bool {
	if !utf8.ValidString(value) {
		return false
	}
	n := 0
	for _, r := range value {
		n++
		if n > 1024 {
			return false
		}
		// Use Go's Unicode printability tables, matching Go slotctl's handleOK.
		if !unicode.IsPrint(r) {
			return false
		}
	}
	return n > 0
}

func handleOKAny(value any) (string, bool) {
	s, ok := value.(string)
	if !ok || !handleOK(s) {
		return "", false
	}
	return s, true
}

func handleDigest(handle string) string {
	sum := sha256.Sum256([]byte(handle))
	return hex.EncodeToString(sum[:])[:12]
}

type RunnerID struct {
	ID   int64  `json:"id"`
	UUID string `json:"uuid"`
}

func parseRunnerID(value any) (RunnerID, bool) {
	obj, ok := value.(map[string]any)
	if !ok || len(obj) != 2 {
		return RunnerID{}, false
	}
	id, ok1 := positiveInt(obj["id"])
	uuid, ok2 := matchesAny(uuidRe, obj["uuid"])
	if !ok1 || !ok2 {
		return RunnerID{}, false
	}
	return RunnerID{ID: id, UUID: uuid}, true
}

var logWriter io.Writer = os.Stderr

func logMsg(slot string, pool *Pool, message string) {
	prefix := ""
	if pool != nil {
		prefix = "[" + pool.Name + "] "
	}
	_, _ = fmt.Fprintf(logWriter, "%s: %s%s\n", slot, prefix, message)
}

func parseHex4(b []byte) (uint16, bool) {
	if len(b) < 4 {
		return 0, false
	}
	var v uint16
	for i := range 4 {
		v <<= 4
		c := b[i]
		switch {
		case '0' <= c && c <= '9':
			v |= uint16(c - '0')
		case 'a' <= c && c <= 'f':
			v |= uint16(c - 'a' + 10)
		case 'A' <= c && c <= 'F':
			v |= uint16(c - 'A' + 10)
		default:
			return 0, false
		}
	}
	return v, true
}

// hasLoneSurrogateEscape scans JSON string literals for unpaired UTF-16 surrogate
// escapes (\uD800..\uDFFF). Go's encoding/json replaces lone surrogates with U+FFFD,
// whereas Python keeps the surrogate code point (non-printable and invalid UTF-8).
func hasLoneSurrogateEscape(data []byte) bool {
	inString := false
	for i := 0; i < len(data); i++ {
		c := data[i]
		if !inString {
			if c == '"' {
				inString = true
			}
			continue
		}
		if c == '"' {
			inString = false
			continue
		}
		if c != '\\' {
			continue
		}
		if i+1 >= len(data) {
			return false
		}
		if data[i+1] != 'u' {
			i++
			continue
		}
		u1, ok := parseHex4(data[i+2:])
		if !ok {
			return false
		}
		if u1 >= 0xDC00 && u1 <= 0xDFFF {
			return true
		}
		if u1 > 0xDBFF {
			i += 5
			continue
		}
		if u1 >= 0xD800 {
			if i+11 >= len(data) || data[i+6] != '\\' || data[i+7] != 'u' {
				return true
			}
			u2, ok := parseHex4(data[i+8:])
			if !ok || u2 < 0xDC00 || u2 > 0xDFFF {
				return true
			}
			i += 11
			continue
		}
		i += 5
	}
	return false
}

type orderedEntry struct {
	Key   string
	Value any
}

func parseJSONValue(dec *json.Decoder, preserveTopOrder bool) (any, []orderedEntry, error) {
	tok, err := dec.Token()
	if err != nil {
		return nil, nil, err
	}
	switch t := tok.(type) {
	case json.Delim:
		switch t {
		case '{':
			obj := make(map[string]any)
			var ordered []orderedEntry
			indexByKey := make(map[string]int)
			for dec.More() {
				kTok, err := dec.Token()
				if err != nil {
					return nil, nil, err
				}
				key, ok := kTok.(string)
				if !ok {
					return nil, nil, errors.New("expected string key")
				}
				val, _, err := parseJSONValue(dec, false)
				if err != nil {
					return nil, nil, err
				}
				obj[key] = val
				if preserveTopOrder {
					if idx, exists := indexByKey[key]; exists {
						ordered[idx].Value = val
					} else {
						indexByKey[key] = len(ordered)
						ordered = append(ordered, orderedEntry{Key: key, Value: val})
					}
				}
			}
			endTok, err := dec.Token()
			if err != nil || endTok != json.Delim('}') {
				return nil, nil, errors.New("unclosed object")
			}
			return obj, ordered, nil
		case '[':
			arr := make([]any, 0)
			for dec.More() {
				val, _, err := parseJSONValue(dec, false)
				if err != nil {
					return nil, nil, err
				}
				arr = append(arr, val)
			}
			endTok, err := dec.Token()
			if err != nil || endTok != json.Delim(']') {
				return nil, nil, errors.New("unclosed array")
			}
			return arr, nil, nil
		default:
			return nil, nil, errors.New("unexpected delimiter")
		}
	case json.Number:
		raw := string(t)
		return jsonNumber{
			raw:   raw,
			isInt: !strings.ContainsAny(raw, ".eE"),
		}, nil, nil
	case string, bool, nil:
		return t, nil, nil
	default:
		return nil, nil, errors.New("unexpected token")
	}
}

func decodeStrictJSON(data []byte) (any, error) {
	// Accept only UTF-8 without a BOM and without lone UTF-16 surrogates.
	if !utf8.Valid(data) || hasLoneSurrogateEscape(data) {
		return nil, errors.New("invalid UTF-8 or surrogate escape")
	}
	dec := json.NewDecoder(bytes.NewReader(data))
	dec.UseNumber()
	val, _, err := parseJSONValue(dec, false)
	if err != nil {
		return nil, err
	}
	var extra any
	if err := dec.Decode(&extra); !errors.Is(err, io.EOF) {
		return nil, errors.New("trailing JSON data")
	}
	return val, nil
}

func decodeStrictOrderedObject(data []byte) ([]orderedEntry, error) {
	if !utf8.Valid(data) || hasLoneSurrogateEscape(data) {
		return nil, errors.New("invalid UTF-8 or surrogate escape")
	}
	dec := json.NewDecoder(bytes.NewReader(data))
	dec.UseNumber()
	val, ordered, err := parseJSONValue(dec, true)
	if err != nil {
		return nil, err
	}
	if _, ok := val.(map[string]any); !ok {
		return nil, errors.New("expected JSON object")
	}
	var extra any
	if err := dec.Decode(&extra); !errors.Is(err, io.EOF) {
		return nil, errors.New("trailing JSON data")
	}
	return ordered, nil
}

type TrustRepo struct {
	Owner        string
	Name         string
	Schedules    bool
	PullRequests bool
}

// Pool holds trusted local config for one Forgejo owner queue.
// Queue identity does not depend on its display name.
type Pool struct {
	Name        string
	Forge       string
	Host        string
	Login       string
	Owner       string
	Kind        string
	Labels      map[string]bool
	Repos       map[int64]bool // nil when dispatch == "owner"
	MaxSlots    int64
	Sccache     bool
	SccacheRO   bool
	TrustRepos  map[int64]TrustRepo
	TrustUsers  map[string]bool
	RunnersPath string
	JobsPath    string
	URL         string
	Key         string
	StateFile   string
}

func isASCII(s string) bool {
	for i := 0; i < len(s); i++ {
		if s[i] >= 0x80 {
			return false
		}
	}
	return true
}

// asciiLower folds A-Z to a-z without touching non-ASCII runes (such as U+0130),
// matching Python's lower()/casefold() on ASCII login and branch names.
func asciiLower(s string) string {
	var b strings.Builder
	for i := 0; i < len(s); i++ {
		c := s[i]
		if c >= 'A' && c <= 'Z' {
			if b.Len() == 0 {
				b.Grow(len(s))
				_, _ = b.WriteString(s[:i])
			}
			_ = b.WriteByte(c + ('a' - 'A'))
		} else if b.Len() > 0 {
			_ = b.WriteByte(c)
		}
	}
	if b.Len() == 0 {
		return s
	}
	return b.String()
}

func newPoolFromMap(name string, entry map[string]any) (*Pool, error) {
	required := []string{"forge", "host", "login", "scope", "labels", "dispatch", "maxSlots", "trust"}
	for k := range entry {
		if k != "sccache" && k != "sccacheReadOnly" && !slices.Contains(required, k) {
			return nil, errors.New("unexpected pool field")
		}
	}
	for _, k := range required {
		if _, ok := entry[k]; !ok {
			return nil, errors.New("missing pool field")
		}
	}

	sccache := false
	if rawSccache, hasSccache := entry["sccache"]; hasSccache {
		b, ok := rawSccache.(bool)
		if !ok {
			return nil, errors.New("invalid sccache flag")
		}
		sccache = b
	}

	sccacheRO := false
	if rawSccacheRO, hasSccacheRO := entry["sccacheReadOnly"]; hasSccacheRO {
		b, ok := rawSccacheRO.(bool)
		if !ok {
			return nil, errors.New("invalid sccacheReadOnly flag")
		}
		sccacheRO = b
	}

	forge, okForge := entry["forge"].(string)
	host, okHost := entry["host"].(string)
	login, okLogin := matchesAny(loginNameRe, entry["login"])
	scopeMap, okScope := entry["scope"].(map[string]any)
	labelsRaw, okLabels := entry["labels"].([]any)
	maxSlots, okMaxSlots := positiveInt(entry["maxSlots"])
	trustMap, okTrust := entry["trust"].(map[string]any)

	if !matches(slotNameRe, name) || !okForge || !okHost || forges[forge] != host ||
		!okLogin || !okScope || len(scopeMap) != 1 ||
		!okLabels || len(labelsRaw) == 0 ||
		!okMaxSlots || !okTrust || len(trustMap) != 2 {
		return nil, errors.New("invalid pool configuration")
	}

	labelList := make([]string, 0, len(labelsRaw))
	labelSet := make(map[string]bool, len(labelsRaw))
	for _, rawLabel := range labelsRaw {
		lbl, ok := matchesAny(labelNameRe, rawLabel)
		if !ok || labelSet[lbl] {
			return nil, errors.New("invalid or duplicate label")
		}
		labelSet[lbl] = true
		labelList = append(labelList, lbl)
	}

	var dispatchRepos map[int64]bool
	dispatchOwner := false
	switch d := entry["dispatch"].(type) {
	case string:
		if d != "owner" {
			return nil, errors.New("invalid dispatch mode")
		}
		dispatchOwner = true
	case []any:
		if len(d) == 0 {
			return nil, errors.New("empty dispatch list")
		}
		dispatchRepos = make(map[int64]bool, len(d))
		for _, item := range d {
			repoID, ok := positiveInt(item)
			if !ok {
				return nil, errors.New("invalid dispatch repo id")
			}
			dispatchRepos[repoID] = true
		}
	default:
		return nil, errors.New("invalid dispatch field")
	}

	trustReposRaw, okTR := trustMap["repos"].(map[string]any)
	trustUsersRaw, okTU := trustMap["users"].([]any)
	if !okTR || !okTU {
		return nil, errors.New("invalid trust configuration")
	}
	trustUsers := make(map[string]bool, len(trustUsersRaw))
	for _, rawUser := range trustUsersRaw {
		u, ok := matchesAny(loginNameRe, rawUser)
		if !ok {
			return nil, errors.New("invalid trust user")
		}
		trustUsers[asciiLower(u)] = true
	}

	var kind, owner string
	for k, v := range scopeMap {
		kind = k
		o, ok := matchesAny(loginNameRe, v)
		if !ok {
			return nil, errors.New("invalid scope owner")
		}
		owner = o
	}
	if (kind != "user" && kind != "org") || (kind == "user" && asciiLower(owner) != asciiLower(login)) {
		return nil, errors.New("invalid scope kind or user mismatch")
	}

	trustRepos := make(map[int64]TrustRepo, len(trustReposRaw))
	for repoIDStr, rawRepo := range trustReposRaw {
		if !matches(positiveDecRe, repoIDStr) {
			return nil, errors.New("invalid trust repo id")
		}
		repoID, err := strconv.ParseInt(repoIDStr, 10, 64)
		if err != nil || repoID <= 0 {
			return nil, errors.New("invalid trust repo id")
		}
		repoMap, ok := rawRepo.(map[string]any)
		if !ok || len(repoMap) != 4 {
			return nil, errors.New("invalid trust repo entry")
		}
		rOwner, ok1 := matchesAny(loginNameRe, repoMap["owner"])
		rName, ok2 := matchesAny(repoNameRe, repoMap["name"])
		rSched, ok3 := repoMap["schedules"].(bool)
		rPR, ok4 := repoMap["pullRequests"].(bool)
		if !ok1 || !ok2 || !ok3 || !ok4 ||
			asciiLower(rOwner) != asciiLower(owner) ||
			rName == "." || rName == ".." ||
			(!dispatchOwner && !dispatchRepos[repoID]) {
			return nil, errors.New("invalid trust repo metadata")
		}
		trustRepos[repoID] = TrustRepo{
			Owner:        rOwner,
			Name:         rName,
			Schedules:    rSched,
			PullRequests: rPR,
		}
	}

	// An allowlisted repo with nobody allowed would still trust every writer through its schedules.
	if (len(trustRepos) > 0 && len(trustUsersRaw) == 0) || (sccache && len(trustRepos) == 0) {
		return nil, errors.New("invalid trust/sccache combination")
	}

	lowerLogin := asciiLower(login)
	lowerOwner := asciiLower(owner)
	scopePath := "/user"
	if kind != "user" {
		scopePath = "/orgs/" + lowerOwner
	}
	runnersPath := scopePath + "/actions/runners"
	jobsPath := runnersPath + "/jobs?labels=" + strings.Join(labelList, ",")
	pilot := forge == "ugalabugala" && kind == "user" && lowerOwner == "manjo"
	key := host + ":" + kind + ":" + lowerOwner
	stateFile := "pool-" + key + ".json"
	if pilot {
		key = host + ":" + lowerOwner
		stateFile = "state.json"
	}

	return &Pool{
		Name:        name,
		Forge:       forge,
		Host:        host,
		Login:       lowerLogin,
		Owner:       lowerOwner,
		Kind:        kind,
		Labels:      labelSet,
		Repos:       dispatchRepos,
		MaxSlots:    maxSlots,
		Sccache:     sccache,
		SccacheRO:   sccacheRO,
		TrustRepos:  trustRepos,
		TrustUsers:  trustUsers,
		RunnersPath: runnersPath,
		JobsPath:    jobsPath,
		URL:         "https://" + host,
		Key:         key,
		StateFile:   stateFile,
	}, nil
}

func loadPools(path string) ([]*Pool, error) {
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil, newStateError("invalid dispatcher pool configuration; refusing dispatch")
	}
	entries, err := decodeStrictOrderedObject(raw)
	if err != nil || len(entries) == 0 {
		return nil, newStateError("invalid dispatcher pool configuration; refusing dispatch")
	}
	pools := make([]*Pool, 0, len(entries))
	keys := make(map[string]bool, len(entries))
	forgeLogins := make(map[string]string, len(entries))
	for _, item := range entries {
		entryMap, ok := item.Value.(map[string]any)
		if !ok {
			return nil, newStateError("invalid dispatcher pool configuration; refusing dispatch")
		}
		pool, err := newPoolFromMap(item.Key, entryMap)
		if err != nil {
			return nil, newStateError("invalid dispatcher pool configuration; refusing dispatch")
		}
		if keys[pool.Key] {
			return nil, newStateError("invalid dispatcher pool configuration; refusing dispatch")
		}
		keys[pool.Key] = true
		if prevLogin, exists := forgeLogins[pool.Forge]; exists && prevLogin != pool.Login {
			return nil, newStateError("invalid dispatcher pool configuration; refusing dispatch")
		}
		forgeLogins[pool.Forge] = pool.Login
		pools = append(pools, pool)
	}
	return pools, nil
}

func checkRemovedPools(directory string, pools []*Pool, slot string) error {
	configured := make(map[string]bool, len(pools))
	for _, p := range pools {
		configured[p.StateFile] = true
	}
	dirEntries, err := os.ReadDir(directory)
	if err != nil {
		return newStateError("cannot read dispatcher state directory; reconcile persisted state before restarting")
	}
	var candidates []string
	for _, entry := range dirEntries {
		name := entry.Name()
		if strings.HasPrefix(name, "pool-") && strings.HasSuffix(name, ".json") {
			candidates = append(candidates, name)
		}
	}
	slices.Sort(candidates)
	candidates = append(candidates, "state.json")

	for _, name := range candidates {
		if configured[name] {
			continue
		}
		st, err := loadStore(directory, name, slot)
		if err != nil {
			return err
		}
		if st.Data.Active != nil || len(st.Data.Ambiguous) > 0 {
			return newStateError("a removed pool still owns registrations; restore its configuration and drain it")
		}
	}
	return nil
}

func isAbsCleanPath(p string) bool {
	return strings.HasPrefix(p, "/") && !strings.ContainsRune(p, 0)
}

func loadClaimStates(path string, directory string, slot string) (map[string]string, error) {
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil, newStateError("invalid dispatcher claim state map; refusing dispatch")
	}
	decoded, err := decodeStrictJSON(raw)
	if err != nil {
		return nil, newStateError("invalid dispatcher claim state map; refusing dispatch")
	}
	statesMap, ok := decoded.(map[string]any)
	if !ok {
		return nil, newStateError("invalid dispatcher claim state map; refusing dispatch")
	}
	cleanDir := filepath.Clean(directory)
	out := make(map[string]string, len(statesMap))
	seenDirs := make(map[string]bool, len(statesMap))
	for s, rawVal := range statesMap {
		valStr, ok := rawVal.(string)
		if !ok || !matches(slotNameRe, s) || !isAbsCleanPath(valStr) {
			return nil, newStateError("invalid dispatcher claim state map; refusing dispatch")
		}
		cleanVal := filepath.Clean(valStr)
		if seenDirs[cleanVal] {
			return nil, newStateError("invalid dispatcher claim state map; refusing dispatch")
		}
		seenDirs[cleanVal] = true
		out[s] = cleanVal
	}
	if got, ok := out[slot]; !ok || got != cleanDir {
		return nil, newStateError("invalid dispatcher claim state map; refusing dispatch")
	}
	return out, nil
}

// Trust reads systemd credential sources for trusted delivery.
type Trust struct {
	Sources string // empty when CREDENTIALS_DIRECTORY is unset
}

func (t *Trust) Secrets(sccache bool) (map[string][]byte, error) {
	sources := make(map[string]string, len(trustSources)+1)
	for k, v := range trustSources {
		sources[k] = v
	}
	if sccache {
		sources[sccacheFile] = sccacheFile
	}
	// Deterministic check order: ncps-netrc, ci-signing-key, then optional sccache-credentials.
	order := make([]string, 0, len(trustFiles)+1)
	order = append(order, trustFiles...)
	if sccache {
		order = append(order, sccacheFile)
	}
	secrets := make(map[string][]byte, len(order))
	for _, name := range order {
		source := sources[name]
		if t.Sources == "" {
			return nil, &TrustCredentialError{Source: source}
		}
		f, err := os.Open(filepath.Join(t.Sources, source))
		if err != nil {
			return nil, &TrustCredentialError{Source: source}
		}
		val, readErr := io.ReadAll(io.LimitReader(f, 8193))
		_ = f.Close()
		if readErr != nil || !trustShapes[name].Match(val) {
			return nil, &TrustCredentialError{Source: source}
		}
		secrets[name] = val
	}
	return secrets, nil
}

func sccacheAccessKeyID(data []byte) string {
	const prefix = "[default]\naws_access_key_id = "
	if !bytes.HasPrefix(data, []byte(prefix)) {
		return ""
	}
	rest := data[len(prefix):]
	nl := bytes.IndexByte(rest, '\n')
	if nl <= 0 {
		return ""
	}
	return string(rest[:nl])
}

// loadSccacheRO reads and validates the read-only sccache credential and ensures it is
// distinct from the read-write credential (if present). Error diagnostics are fixed strings.
func loadSccacheRO(credDir string) (string, string) {
	if credDir == "" {
		return "", "sccache-ro-credentials missing or malformed; staging without RO cache"
	}
	f, err := os.Open(filepath.Join(credDir, sccacheROFile))
	if err != nil {
		return "", "sccache-ro-credentials missing or malformed; staging without RO cache"
	}
	roVal, readErr := io.ReadAll(io.LimitReader(f, 8193))
	_ = f.Close()
	if readErr != nil || !trustShapes[sccacheFile].Match(roVal) {
		return "", "sccache-ro-credentials missing or malformed; staging without RO cache"
	}

	rwFile, rwErr := os.Open(filepath.Join(credDir, sccacheFile))
	if rwErr == nil {
		rwVal, rwReadErr := io.ReadAll(io.LimitReader(rwFile, 8193))
		_ = rwFile.Close()
		if rwReadErr != nil {
			return "", "cannot verify sccache-ro-credentials against RW credential; withheld"
		}
		roID := sccacheAccessKeyID(roVal)
		rwID := sccacheAccessKeyID(rwVal)
		if bytes.Equal(roVal, rwVal) || (roID != "" && roID == rwID) {
			return "", "sccache-ro-credentials matches RW credential; withheld"
		}
	} else if !errors.Is(rwErr, os.ErrNotExist) {
		return "", "cannot verify sccache-ro-credentials against RW credential; withheld"
	}
	return string(roVal), ""
}
