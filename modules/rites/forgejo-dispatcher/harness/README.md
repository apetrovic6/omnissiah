# Python → Go Differential Harness (`forgejo-dispatcher`, HOM-62)

Offline differential scenario harness comparing the Go `forgejo-dispatcher`
implementation in `..` against the historical Python implementation
(`modules/rites/_forgejo-ephemeral-dispatcher.py` prior to HOM-62, e.g. commit
`4f9d3a88`).

It is excluded from `_package.nix` and not wired into flake checks because the
Python dispatcher has been removed from `HEAD`.

## What It Checks

1. **Unicode `handle_ok` / `handleOK` sweep** across `U+0000..U+10FFFF`
   (excluding surrogates).
2. **23 multi-step scenarios (93 steps)** against a loopback Forgejo HTTP server
   and deterministic `fake_slotctl.py` subprocess (both local `--hold-fd` and
   remote `--ssh-command` modes), asserting zero differences in:
   - step outcomes (`ok` vs `StateError` / `SlotError` / `ApiError`) and sleep
     durations,
   - stderr log lines,
   - Forgejo HTTP requests (method, path, headers, JSON payload),
   - `slotctl` / SSH `argv`, `--hold-fd` inheritance (`FD_CLOEXEC == 0`), and
     parsed stdin JSON,
   - on-disk `state/` JSON contents + permissions and `claims/` entries +
     permissions.
3. **46 cross-version state restarts**: after every scenario, Python's `state/`
   and `claims/` directories are resumed by Go (`withdraw` + `tick`) and Go's
   `state/` and `claims/` directories are resumed by Python.

## Usage

Extract the historical Python dispatcher into a temporary file and run
`diff_harness.py` with Python 3 and Go (`>= 1.26`) available:

```bash
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
git show 4f9d3a88:modules/rites/_forgejo-ephemeral-dispatcher.py > "$tmp/_forgejo-ephemeral-dispatcher.py"

nix shell --no-write-lock-file nixpkgs#python3 nixpkgs#go -c \
  python3 -I modules/rites/forgejo-dispatcher/harness/diff_harness.py \
    --python-dispatcher "$tmp/_forgejo-ephemeral-dispatcher.py"
```
