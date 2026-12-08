package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"io"
	"os"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"unicode/utf8"
)

var positiveIntRe = regexp.MustCompile(`\A[1-9][0-9]*\z`)

type slotConfigEntry struct {
	VMDir         string
	CredentialDir string
	TrustDir      string
	Deliver       bool
	FixedPilot    bool
	TrustedEgress bool
	SccacheRO     bool
	User          string
	Group         string
	MinFreeBytes  uint64
	ExpiryMinutes int64
	PauseFile     string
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
		if u1 >= 0xD800 && u1 <= 0xDBFF {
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

func decodeStrictJSON(data []byte) (any, error) {
	// Unlike Python's JSON decoder, accept only UTF-8 without a BOM (not UTF-16/32).
	if !utf8.Valid(data) || hasLoneSurrogateEscape(data) {
		return nil, &UsageError{}
	}
	dec := json.NewDecoder(bytes.NewReader(data))
	dec.UseNumber()
	var val any
	if err := dec.Decode(&val); err != nil {
		return nil, &UsageError{}
	}
	var extra any
	if err := dec.Decode(&extra); !errors.Is(err, io.EOF) {
		return nil, &UsageError{}
	}
	return val, nil
}

func validAbsPathString(v any) (string, bool) {
	s, ok := v.(string)
	if !ok || !strings.HasPrefix(s, "/") || strings.ContainsRune(s, 0) {
		return "", false
	}
	return s, true
}

// loadConfig loads this host's slot paths, QEMU identity and minimum available disk space.
func loadConfig(path string, slot string) (slotConfigEntry, error) {
	if !strings.HasPrefix(path, "/") || strings.ContainsRune(path, 0) {
		// A copy without a configured store path must never run.
		return slotConfigEntry{}, &UsageError{}
	}
	f, err := os.Open(path)
	if err != nil {
		return slotConfigEntry{}, &UsageError{}
	}
	// Reject an oversized config rather than decoding a possibly valid truncated prefix.
	raw, readErr := io.ReadAll(io.LimitReader(f, maxInput+1))
	_ = f.Close()
	if readErr != nil || len(raw) > maxInput {
		return slotConfigEntry{}, &UsageError{}
	}
	decoded, err := decodeStrictJSON(raw)
	if err != nil {
		return slotConfigEntry{}, &UsageError{}
	}
	root, ok := decoded.(map[string]any)
	if !ok {
		return slotConfigEntry{}, &UsageError{}
	}
	slotsMap, ok := root["slots"].(map[string]any)
	if !ok {
		return slotConfigEntry{}, &UsageError{}
	}
	entryMap, ok := slotsMap[slot].(map[string]any)
	if !ok {
		return slotConfigEntry{}, &UsageError{}
	}

	requiredKeys := []string{
		"vm_dir",
		"credential_dir",
		"trust_dir",
		"deliver",
		"fixed_pilot",
		"user",
		"group",
		"min_free_bytes",
		"expiry_minutes",
	}
	for k := range entryMap {
		if k != "trusted_egress" && k != "sccache_ro" && k != "pause_file" && !slices.Contains(requiredKeys, k) {
			return slotConfigEntry{}, &UsageError{}
		}
	}
	for _, k := range requiredKeys {
		if _, exists := entryMap[k]; !exists {
			return slotConfigEntry{}, &UsageError{}
		}
	}

	// Present, and true, only on a host with a second source (egress.trusted in _ci-slots.nix).
	trustedEgress := false
	if teRaw, present := entryMap["trusted_egress"]; present {
		teBool, ok := teRaw.(bool)
		if !ok || !teBool {
			return slotConfigEntry{}, &UsageError{}
		}
		trustedEgress = true
	}

	// Present, and true, only on a slot configured to stage the read-only sccache credential.
	sccacheRO := false
	if roRaw, present := entryMap["sccache_ro"]; present {
		roBool, ok := roRaw.(bool)
		if !ok || !roBool {
			return slotConfigEntry{}, &UsageError{}
		}
		sccacheRO = true
	}

	// Optional absolute path whose presence pauses new claims on this slot host.
	pauseFile := ""
	if pfRaw, present := entryMap["pause_file"]; present {
		pf, ok := validAbsPathString(pfRaw)
		if !ok || pf == "/" || strings.HasSuffix(pf, "/") {
			return slotConfigEntry{}, &UsageError{}
		}
		pauseFile = pf
	}

	vmDir, ok1 := validAbsPathString(entryMap["vm_dir"])
	credDir, ok2 := validAbsPathString(entryMap["credential_dir"])
	trustDir, ok3 := validAbsPathString(entryMap["trust_dir"])
	if !ok1 || !ok2 || !ok3 {
		return slotConfigEntry{}, &UsageError{}
	}

	deliver, ok1 := entryMap["deliver"].(bool)
	fixedPilot, ok2 := entryMap["fixed_pilot"].(bool)
	if !ok1 || !ok2 || (sccacheRO && (fixedPilot || !trustedEgress)) {
		return slotConfigEntry{}, &UsageError{}
	}

	userStr, ok1 := entryMap["user"].(string)
	groupStr, ok2 := entryMap["group"].(string)
	if !ok1 || !ok2 || !matches(slotNameRe, userStr) || !matches(slotNameRe, groupStr) {
		return slotConfigEntry{}, &UsageError{}
	}

	minFreeNum, ok1 := entryMap["min_free_bytes"].(json.Number)
	expiryNum, ok2 := entryMap["expiry_minutes"].(json.Number)
	if !ok1 || !ok2 || !positiveIntRe.MatchString(string(minFreeNum)) || !positiveIntRe.MatchString(string(expiryNum)) {
		return slotConfigEntry{}, &UsageError{}
	}
	minFreeBytes, err1 := strconv.ParseUint(string(minFreeNum), 10, 64)
	expiryMinutes, err2 := strconv.ParseInt(string(expiryNum), 10, 64)
	if err1 != nil || err2 != nil || minFreeBytes == 0 || expiryMinutes <= 0 {
		return slotConfigEntry{}, &UsageError{}
	}

	return slotConfigEntry{
		VMDir:         vmDir,
		CredentialDir: credDir,
		TrustDir:      trustDir,
		Deliver:       deliver,
		FixedPilot:    fixedPilot,
		TrustedEgress: trustedEgress,
		SccacheRO:     sccacheRO,
		User:          userStr,
		Group:         groupStr,
		MinFreeBytes:  minFreeBytes,
		ExpiryMinutes: expiryMinutes,
		PauseFile:     pauseFile,
	}, nil
}

func readInput(data []byte) (any, error) {
	if len(data) > maxInput {
		return nil, &UsageError{}
	}
	return decodeStrictJSON(data)
}

type parsedCommand struct {
	slot      string
	holdFD    *int
	verb      string
	arguments []string
	runName   *string
}

func parseCommand(argv []string, remote bool) (parsedCommand, error) {
	// No abbreviated or repeated options; no way to select a config or systemctl.
	var slotOpt *string
	var holdFDOpt *int
	var positionals []string

	for i := 0; i < len(argv); i++ {
		arg := argv[i]
		if arg == "--slot" || strings.HasPrefix(arg, "--slot=") {
			if slotOpt != nil {
				return parsedCommand{}, &UsageError{}
			}
			var val string
			if arg == "--slot" {
				if i+1 >= len(argv) || (len(argv[i+1]) > 1 && argv[i+1][0] == '-') {
					return parsedCommand{}, &UsageError{}
				}
				i++
				val = argv[i]
			} else {
				val = arg[len("--slot="):]
			}
			slotOpt = &val
			continue
		}
		if !remote && (arg == "--hold-fd" || strings.HasPrefix(arg, "--hold-fd=")) {
			if holdFDOpt != nil {
				return parsedCommand{}, &UsageError{}
			}
			var val string
			if arg == "--hold-fd" {
				if i+1 >= len(argv) || (len(argv[i+1]) > 1 && argv[i+1][0] == '-') {
					return parsedCommand{}, &UsageError{}
				}
				i++
				val = argv[i]
			} else {
				val = arg[len("--hold-fd="):]
			}
			// The dispatcher emits decimal ASCII; unlike Python's int, this
			// rejects underscores and non-ASCII digits. FDs are signed int32.
			fd, err := strconv.ParseInt(strings.TrimSpace(val), 10, 32)
			if err != nil || fd < 3 {
				return parsedCommand{}, &UsageError{}
			}
			n := int(fd)
			holdFDOpt = &n
			continue
		}
		if len(arg) > 1 && arg[0] == '-' {
			return parsedCommand{}, &UsageError{}
		}
		// The verb starts the positional tail. Its grammar only accepts
		// verb arguments here, not additional options or --.
		positionals = argv[i:]
		break
	}

	if slotOpt == nil || len(positionals) == 0 {
		return parsedCommand{}, &UsageError{}
	}
	slot := *slotOpt
	verb := positionals[0]
	arguments := positionals[1:]

	// Expiry is only called directly by the host's transient unit, never SSH.
	allowedVerbs := verbs
	if !remote {
		allowedVerbs = append(slices.Clone(verbs), "expire")
	}
	if !slices.Contains(allowedVerbs, verb) {
		return parsedCommand{}, &UsageError{}
	}
	if !matches(slotNameRe, slot) {
		return parsedCommand{}, &UsageError{}
	}

	values := arguments
	var runName *string

	if slices.Contains(runVerbs, verb) || verb == "expire" {
		if verb == "expire" && holdFDOpt != nil {
			return parsedCommand{}, &UsageError{}
		}
		if verb == "egress" {
			// `egress trusted RUN`: the mode is spelled out, the run is checked like any other.
			if len(values) != 2 || !slices.Contains(egressModes, values[0]) {
				return parsedCommand{}, &UsageError{}
			}
			values = values[1:]
		}
		if len(values) != 1 {
			return parsedCommand{}, &UsageError{}
		}
		if values[0] == "none" && (verb == "scrub" || verb == "withdraw") {
			// Leave runName nil.
		} else if matches(runPattern(slot), values[0]) {
			rn := values[0]
			runName = &rn
		} else {
			return parsedCommand{}, &UsageError{}
		}
	} else if verb == "stop-support" {
		allowed := slotSupportUnits(slot)
		if len(values) == 0 {
			return parsedCommand{}, &UsageError{}
		}
		seen := make(map[string]struct{}, len(values))
		for _, value := range values {
			if _, dup := seen[value]; dup || !slices.Contains(allowed, value) {
				return parsedCommand{}, &UsageError{}
			}
			seen[value] = struct{}{}
		}
	} else if len(values) > 0 {
		return parsedCommand{}, &UsageError{}
	}

	return parsedCommand{
		slot:      slot,
		holdFD:    holdFDOpt,
		verb:      verb,
		arguments: arguments,
		runName:   runName,
	}, nil
}

func isShlexWhitespace(c byte) bool {
	return c == ' ' || c == '\t' || c == '\r' || c == '\n'
}

// shlexSplit ports Python's shlex.split(s) (posix=True, whitespace_split=True, comments=False)
// for ASCII SSH_ORIGINAL_COMMAND strings.
func shlexSplit(s string) ([]string, error) {
	var tokens []string
	var token strings.Builder
	state := byte(' ')
	escapedState := byte(' ')
	quoted := false

	for i := 0; i < len(s); i++ {
		c := s[i]
		switch state {
		case ' ':
			if isShlexWhitespace(c) {
				if token.Len() > 0 || quoted {
					tokens = append(tokens, token.String())
					token.Reset()
					quoted = false
				}
				continue
			}
			if c == '\\' {
				escapedState = 'a'
				state = '\\'
			} else if c == '\'' || c == '"' {
				state = c
			} else {
				token.WriteByte(c)
				state = 'a'
			}
		case '\'', '"':
			quoted = true
			if c == state {
				state = 'a'
			} else if c == '\\' && state == '"' {
				escapedState = state
				state = '\\'
			} else {
				token.WriteByte(c)
			}
		case '\\':
			// In POSIX shells, only the quote itself or the escape character
			// may be escaped within double quotes.
			if (escapedState == '\'' || escapedState == '"') && c != '\\' && c != escapedState {
				token.WriteByte('\\')
			}
			token.WriteByte(c)
			state = escapedState
		case 'a':
			if isShlexWhitespace(c) {
				state = ' '
				if token.Len() > 0 || quoted {
					tokens = append(tokens, token.String())
					token.Reset()
					quoted = false
				}
			} else if c == '\'' || c == '"' {
				state = c
			} else if c == '\\' {
				escapedState = 'a'
				state = '\\'
			} else {
				token.WriteByte(c)
			}
		}
	}

	if state == '\'' || state == '"' {
		return nil, &UsageError{}
	}
	if state == '\\' {
		return nil, &UsageError{}
	}
	if token.Len() > 0 || quoted {
		tokens = append(tokens, token.String())
	}
	return tokens, nil
}
