# Trusted `nix-eph` jobs (HOM-31): the CI signing key and the ncps upload
# netrc, delivered to a slot only after its exact run has been resolved as
# trusted. Imported by forgejo-runner-ephemeral.nix. Everything here is under
# `trustedJobs.enable`, so with the gate off the slot is unchanged.
#
# PAT AUTHORITY (Forgejo v15.0.12; routers/api/v1/api.go and permissions/):
#   One host-only PAT per forge. Use the configured user-scope login, or
#   manjo for an org-only forge. `write:user` includes read, for GET /user
#   and GET /user/actions/runners[/jobs], and permits user runner registration
#   and deletion. It is not a runner-only scope: even a Public only PAT can
#   POST /user/keys and DELETE /user/keys/{id}. The /user group checks user
#   scope and authentication, not checkTokenPublicOnly; the old scope comment
#   above /user/keys is not middleware. An added SSH key acts as that account
#   under its Git permissions, not under the PAT's visibility restriction.
#   Org pools additionally need `write:organization`. The dispatcher checks
#   GET /orgs/<org> for its ID; GET/POST /orgs/<org>/actions/runners,
#   DELETE .../runners/<id> and GET .../runners/jobs require owner privileges
#   (Forgejo also admits site admins). This scope lets an owner manage the
#   whole org via the API, not just runners: for example edit/delete the org,
#   manage teams and membership, and set/delete Actions secrets and variables.
#   Three of those powers matter most here:
#     - org webhooks (/orgs/<org>/hooks, owner; api.go:1260-1266): a hook can
#       send every event of every org repo, payloads included, to any URL;
#     - team repository grants (PUT /teams/<id>/repos/<org>/<repo>;
#       api.go:1302-1308): any team can get write on any org repo, which makes
#       its members default-branch writers of a trusted repo (see PRECONDITION;
#       the dispatcher's branch protection check then refuses trust);
#     - org rename (POST /orgs/<org>/rename; api.go:1229): the dispatcher
#       survives it by failing closed, since Forgejo answers 307 and redirects
#       aren't followed.
#   It is not tied to the configured org: normal permissions and visibility
#   checks apply to any org the account can access.
#   Public only rejects non-public orgs on the org routes and private repos
#   on the repository lookup routes. Owner-scoped runner job listings filter
#   by owner, not by repository visibility (shared/runners.go).
#   `read:repository` covers repo lookups. The deploy-key list, branch
#   protection list and collaborator permissions require repo admin.
#   Org team members need `read:organization` (already covered by
#   `write:organization`) and team access; the org owner can read every
#   team. A broader-visibility PAT can reach non-public resources where
#   the account has permission. `read:repository` does not grant ordinary
#   repo writes or negate account SSH-key or org-owner authority.
#   GET /users/<login> (trust user pinning) needs only the user scope;
#   Public only hides non-public users from it.
#   In particular, DELETE /repos/<owner>/<repo> uses the owner's scope
#   (`write:user` or `write:organization`) and checks delete permission,
#   not `write:repository`. That route does not use checkTokenPublicOnly;
#   do not rely on the PAT's Public only flag to protect owned repos from it.
#   Forgejo does not offer a runner-only or specific-repo PAT with these
#   account scopes. `dispatch`, `labels`, `maxSlots` and `trust` are dispatcher
#   filters, not restrictions Forgejo enforces on the PAT.
#
# DECISION (in the dispatcher, forgejo-dispatcher/forgejo.go, trustedRun):
#   Every job boots untrusted. Forgejo v15.0.12's job listing has no run id
#   (routers/api/v1/shared/runners.go:73-92), so nothing reliable is known
#   before pickup. A repo absent from the pool's trust.repos stays untrusted
#   with no repo lookups. There is no up-front repository verification. After
#   pickup (job status `running`, `task_id` set, and this slot's own runner
#   row `active`, so another runner sharing the label didn't take the job:
#   Forgejo sets it only on that runner's UpdateTask/UpdateLog), the mapping
#   is exact:
#     job.task_id -> GET /repos/<owner>/<repo>/actions/tasks (task.run_number)
#     -> GET /repos/<owner>/<repo>/actions/runs?run_number=N (unique per repo).
#   Task and run must agree on head_sha/commit_sha and workflow_id. Only these
#   server-set run fields decide:
#     repository.id/owner, is_fork_pull_request (true for forks AND every AGit
#     PR), need_approval, event, trigger_event, ScheduleID, trigger_user.id/login,
#     prettyref, repository.default_branch.
#   The run's repo ID and owner must match its trust.repos entry; for an org
#   pool such as monolith-softworks, use the org as owner and list manjo in
#   trust.users for push/dispatch. A push or dispatch must not be a fork or AGit
#   PR or await approval, and must be on the DEFAULT BRANCH ONLY (prettyref equals
#   repository.default_branch). Only a push or workflow_dispatch by someone
#   in trust.users qualifies, or, where trust.repos.<id>.schedules is set, a
#   schedule triggered by forgejo-actions (-2). Where trust.repos.<id>.pullRequests
#   is set, the owner's own same-repo pull_request runs also qualify (see below).
#   trust.repos needs trust.users (asserted in Nix and in the dispatcher's Pool).
#   On the first idle poll with trust enabled, every configured trust user
#   is pinned to its account ID (GET /user for the PAT account, otherwise
#   GET /users/<login>, user scope). Pins are kept next to owner_id, shared
#   across slots, and never replaced by reassigned logins. To replace a
#   legitimately recreated account, remove its login from trust.users and
#   restart every dispatcher to prune the old pin before adding it back.
#   A dispatch accepts any ref git resolves ("pull/5/head", a PR head SHA,
#   another branch, a tag): none of those is the default branch, so none is
#   trusted. Pushes to other branches aren't trusted either. A tag named
#   exactly like the default branch shows the same prettyref, and a dispatch
#   on "master" resolves to that tag first (ExpandRef checks tags before
#   branches); any writer can create one. So a push or dispatch
#   also needs event_payload.ref == refs/heads/<default branch>.
#   "manjo" means any holder of a manjo write credential: the user, and any
#   agent or tool holding a manjo token with repository write. Forgejo also
#   attributes deploy-key pushes to the owner (routers/private/serv.go:266-270),
#   so any write deploy key on the repository disables trust. The dispatcher
#   lists them (GET /repos/<owner>/<repo>/keys, all pages) for every resolution;
#   an unreadable list means untrusted.
#   approved_by never grants trust, and a fork PR re-run by manjo stays a
#   fork PR. pull_request_target and every non-PR event other than push,
#   schedule and dispatch stay untrusted.
#   OWNER PRs (trust.repos.<id>.pullRequests): a pull_request run (event AND
#   trigger_event exactly "pull_request") is trusted only when the repository
#   opts in, need_approval is false and approved_by is 0, ScheduleID is 0, the
#   trigger user is pinned, and the server-built event_payload proves it is the
#   owner's own same-repo PR: action opened or synchronized (on synchronized the
#   doer is the pusher of the new head; on opened the doer is the PR creator, who
#   for a branch-flow UI/API open is not necessarily the account that pushed the
#   head branch earlier — opened rests on the poster pin plus write access to the
#   head branch; on reopened/labelled/closed/edited the doer is whoever clicked);
#   pull_request.user (poster), sender and trigger_user all equal the pinned ID
#   AND each other; head.repo_id == base.repo_id == repository.id == the job's
#   repo; base.ref is the default branch; flow matches is_fork_pull_request
#   (0/false branch flow, 1/true AGit); head.sha == commit_sha; payload number ==
#   pull_request.number; prettyref == "#<number>"; and head.ref is
#   refs/pull/<number>/head for AGit or the branch name for branch flow.
#   Forgejo (cerberus 17.0.2, noosphere 17.0.3) marks EVERY AGit PR
#   is_fork_pull_request=true (models/issues/pull.go) and lets any read-only
#   account push refs/for (routers/private/serv.go), so the fork flag and
#   head==base alone prove nothing. In v17 an AGit head refs/pull/<N>/head is
#   DIRECTLY pushable, including force push, by anyone with code write OR the PR
#   poster (services/agit/agit.go IsPull(), routers/private/hook_pre_receive.go
#   preReceivePull); the v15 <login>/<topic> branch prefix is NOT the guarantee.
#   The load-bearing guarantees are the trigger_user/sender pin, WriterGap (no
#   writer outside trust.users, so only the owner has code write), the poster pin
#   (only poster-or-writer can push the head), and head.sha == commit_sha plus the
#   live re-read. Just before delivery the dispatcher re-reads
#   GET /repos/<o>/<r>/pulls/<n> and requires it still open with the same poster,
#   flow, base branch, repo and head SHA (a newer push fails this older run closed,
#   including on restart revalidation). A trusted PR run delivers the ncps upload
#   pair but NEVER the RW sccache key (unreviewed code could write the shared
#   bucket); it uses the boot-staged read-only sccache credential when the pool
#   provisions sccache.readOnly. It also skips trusted egress: ncps upload and RO
#   sccache both reach their endpoints from the untrusted slot source (Caddy
#   @blockedEphemeral allows ncps, and Garage S3 GET/HEAD with the RO key when
#   sccacheCiRo is on), so PR runs never open the trusted source (Harbor/ntfy/RW
#   Garage). Master push/schedule/dispatch runs keep RW sccache and trusted egress.
#   ACCEPTED RISK (owner, 2026-12-11): a trusted PR signs and uploads its outputs
#   before the owner has reviewed them, and a later master build reuses a path only
#   by evaluating the identical derivation (an honest build of the same inputs).
#   The boundary is "anything pushed with a manjo credential, pre-review"; no new
#   actor is introduced, since a manjo-write-credential holder can already push
#   master. The signing key stays root-only (job code cannot read it).
#   Forge policy matters too: an auto-merge lands as a manjo push to the
#   default branch. Don't schedule auto-merges on fork PRs in a repository
#   with trust on, or require approvals with dismiss-stale-approvals.
#   Just before delivery the dispatcher rechecks that the job is still the
#   same attempt, running on the same task, and that the run is unchanged and
#   still trusted.
#   Any error (including 403 from missing scope, visibility or repo permission),
#   timeout or mismatch fails closed. Transient lookup and delivery errors
#   retry for up to 10 minutes after pickup. Untrusted jobs get no upload
#   credentials and are stopped at 90 minutes after observed pickup.
#   Both upload sources are mandatory LoadCredential entries on the
#   dispatcher, as is the sccache source if any pool enables it. If any
#   source was not generated or deployed, systemd refuses to start the
#   dispatcher, which stops untrusted dispatch too.
#
# PRECONDITION: trust.users filters who TRIGGERS a run, never who WROTE the
#   code it runs. Any default-branch push, by anyone, re-creates the repo's
#   schedules as forgejo-actions (services/actions/notifier_helper.go:542-627),
#   and a trusted push or dispatch runs whatever earlier writers left on the
#   default branch. So a repository belongs in trust.repos only if nobody
#   outside trust.users can write its default branch:
#     - the personal repo owner and every write or admin collaborator must
#       be in trust.users. For an org repo, every member of every team with
#       access (including the Owners team and read-only teams) must be in
#       trust.users too;
#     - a branch protection rule named exactly like the default branch whose
#       push allowlist (if pushes are enabled) and merge allowlist are both on,
#       name only trust.users and no team, with no unprotected file patterns
#       (a push touching only those skips the push allowlist). Without a merge
#       allowlist any writer can merge a PR (IsUserMergeWhitelisted falls back
#       to write access); the push allowlist has no admin bypass (CanUserPush);
#     - no write deploy key, and not a pull mirror (a mirror sync pushes as
#       the repo owner, services/mirror/mirror_pull.go).
#   The dispatcher checks all of these on trust resolution. Forgejo omits
#   stale team allowlist entries from its branch protection API, but the
#   enforcement code still matches their IDs by membership. The dispatcher
#   therefore checks actual access via /repos/<owner>/<repo>/collaborators
#   (and /<login>/permission), /repos/<owner>/<repo>/teams, and
#   /teams/<id>/members. An unreadable list follows the same 10-minute
#   fail-closed path as branch protection and deploy keys.
#   Glob rules are not evaluated: exact names win over globs in Forgejo.
#   Residuals: the check sees today's writers, not who wrote the branch
#   before; audit the default branch when adding a repo or loosening a rule.
#   Repo admins (org owners included) can edit the rule or switch the default
#   branch; the next resolution catches it, so they must be in trust.users.
#   A plain WRITER can rename the default branch too: Forgejo 15.0.12's API
#   PATCH /repos/<o>/<r>/branches/<name> needs only code write
#   (routers/api/v1/api.go:862, services/repository/branch.go RenameBranch)
#   and moves the default branch and its exact-name rule with it, freeing the
#   old name for an unprotected branch. One more reason no writer may be
#   outside trust.users; bots get their own fork instead (docs/manual.md "Renovate").
#   If the default branch ever changes name, treat a branch by the old name as
#   hostile and compare SHAs before restoring anything.
#   Site admins bypass everything.
#
# CHANNEL: a second virtiofs share, not fw_cfg, because fw_cfg is fixed at boot.
#   Host: `trustDir`, root:root 0700. The slot host's slotctl creates it
#     empty before each boot and writes 0400 root files on a trusted verdict.
#     Readers: host root and virtiofsd (supervised by PID 1). The slot's
#     QEMU user cannot open it.
#   Guest: mounted read-only (virtiofsd --readonly, cache=never, no ACLs/xattrs,
#     ro,nosuid,nodev,noexec) at /run/ci-trust. The guest sees the host's
#     modes and uids, and the kernel enforces them on virtiofs: Linux v6.18
#     fs/fuse/virtio_fs.c:1531 sets default_permissions, so only guest root
#     can read the share. The nix-daemon's post-build hook uses the upload
#     files; a separate root service publishes only the sccache credential.
#   The job's steps run as forgejo-one-job: unprivileged, NoNewPrivileges, not
#     in nix trusted-users (asserted), so it cannot override post-build-hook,
#     netrc-file or secret-key-files either. It cannot read the upload files.
#     A trusted job can still have anything it builds signed and pushed.
#     That is the point of "trusted": it grants CI write authority to the allowed code.
#   The CI-only Garage RW key is readable by trusted job code when its pool
#   enables sccache: the guest copies it to /run/ci-sccache/credentials
#   (root:forgejo-one-job, 0440). It is not the workstation bucket key. The
#   slot boots without it, and Garage is reachable only via trusted egress.
#   Enabling sccache on several pools lets each pool's trusted code run code
#   in the others' trusted jobs via shared cache objects. The pools must
#   have the same trust.users and belong to one trust domain; matching
#   logins across forges must represent the same trusted people.
#   Untrusted jobs: the share stays empty for the whole boot. Not even guest
#     root has anything to read.
#   Removal: the slot's ExecStopPost trust scrub (ordered first, always
#     exits 0), the dispatcher's idle scrub (which also removes the
#     directory), and at dispatcher start (files only; a still-running
#     trusted job is then re-resolved and re-delivered).
#   Escapes:
#     - QEMU (microvm-eph) can reach the virtiofsd sockets in the root:microvm-eph
#       0750 slot directory. So it can read what virtiofsd serves: the host store,
#       as today, and the share, which holds keys only while a trusted job is
#       running. It cannot open trustDir directly.
#     - virtiofsd runs as root on the slot host inside its own sandbox. An
#       escape is host root. Remote dispatch takes the PAT and the dispatcher's
#       upload credential sources off the slot host. Legacy persistent guests
#       on that host can still have their own CI credentials until retired.
#       The second virtiofsd is otherwise the same kind as the store's.
#
# The upload credentials come from ci-credentials.nix, enabled only on
# the dispatcher.
{
  cfg,
  localSlots,
  dispatch,
  dispatching,
  cacheHost,
}:
{
  config,
  lib,
  pkgs,
  ...
}:
let
  ccfg = config.services.imperium.ciCredentials;
  guestTrustDir = "/run/ci-trust";
  # Every name slotctl may write (trustNames in forgejo-slotctl/slotctl.go), the
  # sccache file included even where it is never delivered: a slot host
  # whose sccache prerequisites were turned off must still remove a key
  # delivered before that.
  names = [
    "ci-signing-key"
    "ncps-netrc"
    "sccache-credentials"
    ".ci-signing-key.tmp"
    ".ncps-netrc.tmp"
    ".sccache-credentials.tmp"
  ];
  mkTrustedSlot =
    slot:
    {
      vm,
      controlDir,
      trustDir,
      ...
    }:
    let
      # Same pattern and caveat as the slot scrub (forgejo-runner-ephemeral.nix):
      # never fail the stop path; the dispatcher's scrub removes what is left.
      trustScrub = pkgs.writeShellScript "${slot}-trust-scrub" ''
        set -u
        if [[ -d ${trustDir} && ! -L ${trustDir} ]]; then
          ${lib.getExe' pkgs.coreutils "rm"} -f -- ${
            lib.escapeShellArgs (map (name: "${trustDir}/${name}") names)
          }
          ${lib.getExe' pkgs.coreutils "rmdir"} -- ${trustDir} \
            || printf 'Leaving %s for the dispatcher scrub\n' ${trustDir} >&2
        fi
      '';
      # A boot must start with an empty share: anything else may be another job's keys.
      trustPreflight = pkgs.writeShellScript "${slot}-trust-preflight" ''
        set -eu
        [[ -d ${trustDir} && ! -L ${trustDir} ]]
        [[ "$(${lib.getExe' pkgs.coreutils "stat"} -c '%u %a' ${trustDir})" == "0 700" ]]
        [[ -z "$(${lib.getExe' pkgs.findutils "find"} ${trustDir} -mindepth 1 -print -quit)" ]]
      '';
      guest =
        {
          config,
          lib,
          pkgs,
          ...
        }:
        let
          # Where the hook's `nix copy` spools. Nix 2.35 writes the whole
          # compressed NAR to an O_TMPFILE in $TMPDIR, else /tmp, before it
          # streams it up (BinaryCacheStore::uploadData). The hook inherits
          # the daemon's environment, which has no TMPDIR, so that was /tmp on
          # the guest's root tmpfs: 50 % of RAM, 1.5 GiB on luna. On the luna
          # canary (2026-11-29, job 1647) RustRover, ideaIU and intellij-idea
          # failed with `write of N bytes: No space left on device`, and the
          # spool held guest RAM mid-build even when it fit. This directory
          # is on the overlay volume (disk, recreated per job). It is
          # root-only: the job user cannot write in the overlay's root and
          # never sees what the hook spools.
          uploadSpool = "${config.microvm.writableStoreOverlay}/upload-tmp";
        in
        {
          systemd.tmpfiles.rules = [ "d ${uploadSpool} 0700 root root - -" ];
          microvm.shares = [
            {
              tag = "ci-trust";
              socket = "${controlDir}/${slot}-virtiofs-ci-trust.sock";
              source = trustDir;
              mountPoint = guestTrustDir;
              proto = "virtiofs";
              readOnly = true;
              # New files must show up mid-boot: no cached negative lookups.
              cache = "never";
              posixAcl = false;
            }
          ];
          # nofail: a missing share must not stop the job from running (it just won't upload).
          fileSystems.${guestTrustDir}.options = lib.mkAfter [
            "ro"
            "nosuid"
            "nodev"
            "noexec"
            "nofail"
          ];
          # Uploads only once both credentials are present and well formed. Only
          # daemon builds count: a cargo build run directly by a job step never
          # goes through the daemon.
          #
          # `secret-key` in the URL, not nix.settings.secret-key-files: a narinfo
          # goes up with whatever signature the local store already holds for it,
          # and the daemon records one only for paths it built itself. A path that
          # arrived another way (the host store, a substitution from
          # cache.nixos.org that ncps never proxied) holds none, so ncps answers
          #   HTTP 500 rejecting untrusted narinfo: narinfo has no trusted signature
          # nix aborts the copy mid-closure, and the root of that closure (a system
          # toplevel, always copied last) never lands. With the key in the URL the
          # copy signs those paths too. Measured on the retired persistent runners
          # (HOM-32 PR 14): a 10 GB cerberus closure, toplevel included, in 32 s.
          #
          # zstd, not the http store's default xz: single-threaded xz could not get
          # crane's 1.7 GB dependency artifacts through in 600 s. Synchronous: the
          # daemon waits for the hook before its next build, hence the timeouts,
          # and a failed push never fails the build.
          nix.settings.post-build-hook = pkgs.writeShellScript "push-to-ncps" ''
            set -u
            key=${guestTrustDir}/ci-signing-key
            netrc=${guestTrustDir}/ncps-netrc
            # Bounded: a wedged share must not hang every build.
            t=${lib.getExe' pkgs.coreutils "timeout"}
            { "$t" 5 ${lib.getExe' pkgs.coreutils "test"} -f "$key" && "$t" 5 ${lib.getExe' pkgs.coreutils "test"} -f "$netrc"; } || exit 0
            "$t" 5 ${lib.getExe' pkgs.gnugrep "grep"} -qxE '[A-Za-z0-9._-]+:[A-Za-z0-9+/]+={0,2}' "$key" || exit 0
            "$t" 5 ${lib.getExe' pkgs.gnugrep "grep"} -qx 'machine ${cacheHost}' "$netrc" || exit 0
            # A fresh spool directory per upload, removed afterwards whatever the
            # outcome. If the spool is unusable, fall back to the default TMPDIR
            # (small paths still upload) rather than skip the push.
            spool=${uploadSpool}
            tmp=
            spoolKind=disk
            if [[ -d $spool && ! -L $spool && "$(${lib.getExe' pkgs.coreutils "stat"} -c '%u %a' "$spool")" == "0 700" ]] \
              && tmp=$(${lib.getExe' pkgs.coreutils "mktemp"} -d -p "$spool" push.XXXXXXXX); then
              export TMPDIR=$tmp
            else
              tmp=
              spoolKind=tmp
              echo "push-to-ncps: warning: $spool is unusable, spooling in the default TMPDIR" >&2
            fi
            # One log line per push (HOM-28), built only from store paths and numbers: never
            # the key, the netrc or the upload URL. Up to three paths are shown in full.
            read -r -a paths <<<"''${OUT_PATHS-}"
            count=''${#paths[@]}
            if (( count <= 3 )); then
              shown=''${paths[*]}
            else
              shown="''${paths[0]} +$((count - 1)) more"
            fi
            # Uncompressed NAR size of the outputs themselves, not their closure: the closure
            # is mostly what ncps already has, and only ncps knows what it lacks. A lower bound
            # of what is sent. Bounded, and `?` on any failure or odd output. Nix 2.35 prints
            # one `<path, space-padded>\t<bytes, space-padded>` line per path; the upload-spool
            # check pins the Nix version so a bump re-verifies this format.
            # shellcheck disable=SC2086 # OUT_PATHS is a space-separated list
            sizes=$("$t" -k 2 10 ${config.nix.package}/bin/nix --extra-experimental-features nix-command \
              path-info --size $OUT_PATHS 2>/dev/null) || sizes=
            nar=$(printf '%s' "$sizes" | ${lib.getExe' pkgs.gawk "awk"} \
              'NF != 2 || $2 !~ /^[0-9]+$/ { bad = 1 } { s += $2 } END { if (NR && !bad) printf "%.1fMiB", s / 1048576 }')
            [[ -n $nar ]] || nar='?'
            # 1800 s like the persistent runners' hook (forgejo-runner.nix), sized for large dependency closures.
            limit=1800
            start=$SECONDS
            # shellcheck disable=SC2086 # OUT_PATHS is a space-separated list
            "$t" -k 30 "$limit" \
              ${config.nix.package}/bin/nix --extra-experimental-features nix-command \
              copy --option connect-timeout 5 --option netrc-file "$netrc" \
              --to "https://${cacheHost}/upload?compression=zstd&parallel-compression=true&secret-key=$key" $OUT_PATHS
            rc=$?
            elapsed=$((SECONDS - start))
            [[ -z $tmp ]] || ${lib.getExe' pkgs.coreutils "rm"} -rf -- "$tmp"
            # 137 past the limit is timeout's own KILL (-k) of a copy that ignored TERM; before
            # the limit it is something else (the OOM killer) and stays FAILED.
            if (( rc == 0 )); then
              result="ok exit=0" end=
            elif (( rc == 124 || (rc == 137 && elapsed >= limit) )); then
              result="TIMEOUT after ''${limit}s exit=$rc" end=", continuing"
            else
              result="FAILED exit=$rc" end=", continuing"
            fi
            line="push-to-ncps: $result elapsed=''${elapsed}s paths=$count nar=$nar spool=$spoolKind $shown$end"
            echo "$line" >&2
            # Also on the serial console, which the node journals under microvm@<slot>
            # (the guest journal dies with the VM). Best effort and bounded. Only a character
            # device, appended to: never a regular file in its place. After one timeout (host
            # not draining the UART) the rest of this boot, i.e. this job, skips it.
            console=/dev/console
            consoleOff=/run/push-to-ncps.console-off
            if [[ ! -e $consoleOff ]]; then
              "$t" -k 2 5 ${pkgs.runtimeShell} -c '[[ -c $1 ]] && printf "%s\n" "$2" >>"$1"' _ "$console" "$line" 2>/dev/null
              crc=$?
              if (( crc == 124 || crc == 137 )); then
                ${lib.getExe' pkgs.coreutils "touch"} -- "$consoleOff" 2>/dev/null
              fi
            fi
            exit 0
          '';
          # Trusted jobs upload what is in the guest store to ncps, which
          # serves it signed, so the store must only ever hold paths built
          # here (sandboxed) or fetched with a valid signature. Nix's
          # defaults give that today; pin them and assert below, so a default
          # or module change can't loosen it.
          nix.settings.require-sigs = lib.mkDefault true;
          nix.settings.sandbox = lib.mkDefault true;
          nix.settings.trusted-substituters = lib.mkDefault [ ];
          assertions = [
            {
              assertion = lib.all (user: !(builtins.elem user config.nix.settings.trusted-users)) [
                "forgejo-one-job"
                "@forgejo-one-job"
                "*"
              ];
              message = "forgejoEphemeral: the job user must not be a Nix trusted user (it could replace the upload hook).";
            }
            {
              assertion = config.nix.settings.require-sigs == true;
              message = "forgejoEphemeral guest: require-sigs must be true, or a job could import unsigned store paths that then reach the cache.";
            }
            {
              assertion = config.nix.settings.sandbox == true;
              message = "forgejoEphemeral guest: sandbox must be true (not relaxed), or a job's builds could write outside their outputs.";
            }
            {
              assertion = config.nix.settings.trusted-substituters == [ ];
              message = "forgejoEphemeral guest: trusted-substituters must be empty, or a job could add a substituter whose paths skip the signature check.";
            }
            {
              # With ca-derivations, any daemon client can register realisations
              # without a trust check.
              assertion = !(builtins.elem "ca-derivations" (config.nix.settings.experimental-features or [ ]));
              message = "forgejoEphemeral guest: ca-derivations must stay disabled, or a job could register unsigned realisations.";
            }
          ];
        };
    in
    {
      services.${vm}.serviceConfig = {
        ExecStartPre = lib.mkBefore [ "+${trustPreflight}" ];
        # First: the base scrub is `set -eu`, and a failure there would skip later ExecStopPost lines.
        ExecStopPost = lib.mkBefore [ "+${trustScrub}" ];
      };
      inherit guest;
    };
  trusted = lib.mapAttrs mkTrustedSlot localSlots;
in
{
  config = lib.mkIf (cfg.enable && cfg.trustedJobs.enable) (
    lib.mkMerge [
      {
        systemd.services = lib.mkMerge (lib.mapAttrsToList (_: data: data.services) trusted);
        microvm.vms = lib.mapAttrs (_: data: { config = data.guest; }) trusted;
      }
      (lib.mkIf dispatching {
        services.imperium.ciCredentials.enable = true;
        systemd.services."${dispatch}@".serviceConfig.LoadCredential = [
          "trusted-ci-signing-key:${ccfg.signingKey}"
          "trusted-ncps-netrc:${ccfg.ncpsNetrc}"
        ];
      })
    ]
  );
}
