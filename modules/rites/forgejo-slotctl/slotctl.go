// slotctl: do one validated thing to one nix-eph slot on this host (HOM-32, HOM-61).
//
// The dispatcher decides and slotctl acts. slotctl is the only code that touches a slot's systemd units, its
// staged runner credentials, its disk images and its trust share. A call names a slot from the host
// config and one fixed verb. Secrets arrive as JSON on stdin, never in argv. Each call holds the canonical
// slot lock; local dispatch also supplies its already-held state lock with --hold-fd.
//
//	observe               the VM, support units, VM again, and current run marker
//	check-space           check available space on the VM image filesystem (no reservation)
//	reset-failed
//	stop-support UNIT...  only this slot's support units
//	stage RUN             stdin {"uuid", "token", "handle", "url", "label"[, "sccache-ro-credentials"]}; sets the run marker before staging
//	start RUN             arms the slot host's cutoff before queuing a VM start
//	stop RUN              queues a VM stop, or cleans up the cutoff if already idle
//	scrub RUN|none        requires a matching marker and stopped VM; clears marker
//	deliver RUN           stdin {"ncps-netrc": base64, "ci-signing-key": base64[, "sccache-credentials": base64]};
//	                      requires a slot that delivers and an active VM with no job queued; disarms the cutoff
//	                      after delivery
//	withdraw RUN|none     removes delivered CI credentials, keeps the trust directory; ends trusted egress first
//	egress trusted RUN    starts forgejo-ephemeral-trusted-egress@SLOT, the second SNAT source; requires a host
//	                      with trusted egress, a settled running VM and delivered credentials. The unit probes
//	                      for a duplicate address first. Ended by the VM's stop (BindsTo) or by its address going;
//	                      withdraw and scrub run its root cleanup unit, which must leave no rule or flow
//	                      (else egress-cleanup-failed, and the slot stays unusable).
//
// Exit status and stderr carry fixed codes only, nothing derived from input:
//
//	0  done
//	1  refused: one code from codes
//	2  invalid-request: bad command line, config or input
//	3  unexpected-failure
package main

import (
	"fmt"
	"regexp"
	"slices"
	"syscall"
	"time"
	"unicode"
	"unicode/utf8"
)

const (
	sccacheFile      = "sccache-credentials"
	sccacheROFile    = "sccache-ro-credentials"
	sccacheRONone    = "none\n"
	otherResult      = "other result"
	dirFlags         = syscall.O_RDONLY | syscall.O_DIRECTORY | syscall.O_NOFOLLOW | syscall.O_CLOEXEC
	oPath            = 0x200000 // Linux O_PATH (010000000 octal on x86_64 and aarch64).
	maxInput         = 64 * 1024
	defaultLockWait  = 2 * time.Second
	maxCommand       = 1024
	maxRun           = 113 // eph- + 12 hex + '-' + max 63-char slot + '-' + 32 hex
	unitNotInstalled = 5   // systemctl's LSB exit status for StopUnit on a missing unit.
	// The trusted egress cleanup unit's TimeoutStartSec is 60 s; the remote sandbox allows 95 s.
	cleanupWait = 70 * time.Second
)

var (
	supportUnits = []string{"tap-interfaces", "macvtap-interfaces", "pci-devices", "virtiofsd", "set-booted"}
	results      = []string{"success", "timeout", "exit-code", "signal", "core-dump", "resources", "start-limit-hit"}
	statesIdle   = []string{"inactive", "failed"}
	statesBusy   = []string{"active", "activating", "deactivating", "reloading", "refreshing"}
	images       = []string{"nix-store-overlay.img", "var.img"}
	credentials  = []string{"runner-uuid", "runner-token", "job-handle", "forgejo-url", "runner-label", sccacheROFile}
	trustFiles   = []string{"ncps-netrc", "ci-signing-key"} // Written first, in this order; then the optional sccache file.
	trustNames   = buildTrustNames()

	// Go's regexp limits {min,max} repeat counts to 1000; 1000*4 + 96 = 4096.
	printable1To4096 = `[!-~]{1,1000}[!-~]{0,1000}[!-~]{0,1000}[!-~]{0,1000}[!-~]{0,96}`

	trustShapes = map[string]*regexp.Regexp{
		"ci-signing-key": regexp.MustCompile(`\A[A-Za-z0-9._-]{1,255}:[A-Za-z0-9+/]{20,400}={0,2}\n?\z`),
		"ncps-netrc":     regexp.MustCompile(`\Amachine ncps\.noosphere\.uk\nlogin [!-~]{1,255}\npassword ` + printable1To4096 + `\n?\z`),
		sccacheFile:      regexp.MustCompile(`\A\[default\]\naws_access_key_id = GK[0-9a-f]{24}\naws_secret_access_key = [0-9a-f]{64}\n\z`),
	}

	slotNameRe  = regexp.MustCompile(`\A[a-z][a-z0-9-]{0,62}\z`)
	tokenRe     = regexp.MustCompile(`\A` + printable1To4096 + `\z`)
	uuidRe      = regexp.MustCompile(`\A[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\z`)
	forgeURLs   = []string{"https://forge.ugalabugala.org", "https://forge.noosphere.uk"}
	labelNameRe = regexp.MustCompile(`\A[A-Za-z0-9][A-Za-z0-9._-]{0,63}\z`)
	jobIDRe     = regexp.MustCompile(`\A[0-9]{1,10}\z`)

	verbs       = []string{"observe", "check-space", "start", "stop", "reset-failed", "stop-support", "stage", "scrub", "deliver", "withdraw", "egress"}
	runVerbs    = []string{"stage", "start", "stop", "scrub", "deliver", "withdraw", "egress"}
	egressModes = []string{"trusted"} // Untrusted is the default source; withdraw and scrub return to it.

	// Exit statuses of the trusted egress unit (egressStart in forgejo-runner-ephemeral.nix).
	egressExits = map[string]string{
		"10": "egress-address-conflict",
		"11": "egress-address-missing",
	}

	codes = buildCodes()
)

func buildTrustNames() []string {
	base := make([]string, 0, len(trustFiles)+1)
	base = append(base, trustFiles...)
	base = append(base, sccacheFile)
	out := make([]string, 0, len(base)*2)
	out = append(out, base...)
	for _, name := range base {
		out = append(out, "."+name+".tmp")
	}
	return out
}

func buildCodes() []string {
	out := []string{
		"systemctl-failed",
		"watchdog-arm-failed",
		"vm-not-stopped",
		"vm-not-running",
		"no-trust-share",
		"scrub-failed",
		"withdraw-failed",
		"trust-dir-missing",
		"trust-dir-unsafe",
		"deliver-failed",
		"trust-dir-create-failed",
		"stage-failed",
		"slot-user-missing",
		"unknown-state-vm",
	}
	for _, kind := range supportUnits {
		out = append(out, "unknown-state-"+kind)
	}
	out = append(out,
		"slot-busy",
		"slot-lock",
		"disk-space-check",
		"disk-space-low",
		"run-mismatch",
		"run-exists",
		"run-marker",
		"remote-launch",
		"no-trusted-egress",
		"egress-not-delivered",
		"egress-address-conflict",
		"egress-address-missing",
		"egress-failed",
		"egress-cleanup-failed",
	)
	return out
}

// SlotError represents a refusal, reported as one fixed code from codes.
type SlotError struct {
	Code string
}

func newSlotError(code string) *SlotError {
	if !slices.Contains(codes, code) {
		panic(fmt.Sprintf("unknown refusal code: %s", code))
	}
	return &SlotError{Code: code}
}

func (e *SlotError) Error() string {
	return e.Code
}

// UsageError represents a malformed command line, config or input.
// Never echo input: it may carry secrets.
type UsageError struct{}

func (e *UsageError) Error() string {
	return "invalid-request"
}

func matches(pattern *regexp.Regexp, value string) bool {
	return pattern.MatchString(value)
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
		// Use Go's Unicode printability tables; the dispatcher checks its own first.
		if !unicode.IsPrint(r) {
			return false
		}
	}
	return n > 0
}

func runPattern(slot string) *regexp.Regexp {
	namespace := slot
	if slot == "ryza-eph-1" {
		namespace = "ryza"
	}
	return regexp.MustCompile(`\Aeph-[0-9a-f]{12}-` + regexp.QuoteMeta(namespace) + `-[0-9a-f]{32}\z`)
}

func slotSupportUnits(slot string) []string {
	out := make([]string, len(supportUnits))
	for i, name := range supportUnits {
		out[i] = fmt.Sprintf("microvm-%s@%s.service", name, slot)
	}
	return out
}
