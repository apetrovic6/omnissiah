# Renovate (docs/manual.md "Renovate"): weekly dependency pull requests for
# rust-app-template on the cerberus forge. Phase 1 covers Cargo (majors
# included) and the Forgejo workflows' `uses:` pins. flake.lock and nixhelm
# charts stay with omnissiah's machines.yml, the template's security fixes with
# its nightly advisories run.
#
# Renovate works in `renovate-bot`'s own fork (renovate-bot/rust-app-template):
# its branches, pull requests and Dependency Dashboard live there.
# renovate-mirror then mirrors each of those pull requests to
# manjo/rust-app-template as a cross-repository pull request. Upstream the bot
# only reads, so nobody but manjo writes the template, and its pull request
# runs there are ordinary untrusted fork runs.
#
# One run: mint a token (root) -> prepare the fork (units off, master
# fast-forwarded to upstream's) -> Renovate on the fork -> mirror the pull
# requests -> revoke the token (root, also after a failure). All configuration
# is here (onboarding off, no renovate.json in the repo).
{
  self,
  config,
  lib,
  pkgs,
  ...
}:
let
  vars = config.clan.core.vars.generators;
  cfg = config.services.renovate;

  forge = "https://forge.ugalabugala.org";
  bot = "renovate-bot";
  upstream = "manjo/rust-app-template";
  fork = "${bot}/rust-app-template";
  mirror = self.packages.${pkgs.stdenv.hostPlatform.system}.renovate-mirror;

  # What one run does with the token, and no more:
  #   write:repository  Renovate pushes branches and opens pull requests in the
  #                     fork; renovate-mirror syncs the fork, switches its units
  #                     off, and opens, edits and closes its pull requests
  #                     upstream (the bot only reads the template's code)
  #   write:issue       the Dependency Dashboard issue in the fork
  #   read:user         GET /user (Renovate and renovate-mirror)
  #   read:organization Renovate asks GET /orgs/<owner> for every repository
  #                     and accepts only a 404; without the scope it is a 403
  #                     and the run fails
  scopes = [
    "write:repository"
    "write:issue"
    "read:user"
    "read:organization"
  ];

  # Like review-bot's `ocr-review-bot`: one generator writes the sops copy
  # tofunix reads (relic "renovate_bot_password" "password") and the deployed
  # `password` file from the same random value, so they can't drift.
  botBase =
    (self.lib.mkSopsGenerators pkgs {
      renovate-bot = {
        random.password = "-hex 24";
        data.password = "$password";
      };
    }).renovate-bot;
  passwordFile = vars.renovate-bot.files.password.path;

  # Runs as root, outside the unit's sandbox (ExecStartPre=+ / ExecStopPost=+):
  # it reads the password from the var's path, which the service user can't,
  # so Renovate, cargo, git and renovate-mirror only ever hold the token.
  #   mint:   delete leftover renovate-<digits> tokens, create this run's token,
  #           and hand it over as $RUNTIME_DIRECTORY/token (0400, owned by the
  #           unit's dynamic user). Any failure fails the unit before anything
  #           else runs.
  #   revoke: delete every renovate-<digits> token of the account (this run's
  #           and any a crashed run left) and the file. Keeps going past a
  #           failed DELETE, counts a 404 as done, and fails at the end if any
  #           DELETE failed.
  # The password reaches curl only through its config on stdin (printf is a
  # builtin): never an argv, never a log line. `curl -q` and HOME=/var/empty
  # keep a planted .curlrc out. Response bodies go to root-only files.
  tokenTool = pkgs.writeShellApplication {
    name = "renovate-token";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.curl
      pkgs.jq
    ];
    text = ''
      shopt -s inherit_errexit
      export HOME=/var/empty
      api=${lib.escapeShellArg "${forge}/api/v1/users/${bot}/tokens"}
      password_file=${lib.escapeShellArg passwordFile}
      runtime="''${RUNTIME_DIRECTORY:?}"
      token_file="$runtime/token"
      umask 077

      # curl_auth <curl args...>: basic auth from the password file, via stdin.
      curl_auth() {
        local password header
        password="$(< "$password_file")"
        [[ -n "$password" ]] || { echo "renovate-token: empty password" >&2; return 1; }
        header="$(printf '%s:%s' ${lib.escapeShellArg bot} "$password" | base64 -w0)"
        printf 'header = "Authorization: Basic %s"\n' "$header" \
          | curl -q --config - --silent --show-error --proto '=https' --max-time 60 "$@"
      }

      # IDs of every renovate-<digits> token, all pages read before deleting.
      # Warns about any other token on the account: nothing here makes one.
      stale_ids() {
        local page=1 body
        body="$(mktemp -p "$runtime")"
        while ((page <= 20)); do
          curl_auth --fail --retry 3 --output "$body" "$api?page=$page&limit=50" \
            || { rm -f "$body"; return 1; }
          jq -e 'type == "array"' "$body" >/dev/null || { echo "renovate-token: unexpected token list" >&2; rm -f "$body"; return 1; }
          if [[ "$(jq length "$body")" == 0 ]]; then
            rm -f "$body"
            return 0
          fi
          jq -r '.[] | select((.name | type) != "string" or (.name | test("^renovate-[0-9]+$") | not)) | .name' "$body" \
            | while IFS= read -r other; do echo "renovate-token: WARNING: the account has a token not made here: $other" >&2; done
          jq -r '.[] | select((.name | type) == "string" and (.name | test("^renovate-[0-9]+$"))) | .id' "$body"
          page=$((page + 1))
        done
        rm -f "$body"
        echo "renovate-token: token list exceeds 20 pages" >&2
        return 1
      }

      revoke() {
        local ids id status failed=0
        ids="$(stale_ids)"
        for id in $ids; do
          if [[ ! "$id" =~ ^[1-9][0-9]*$ ]]; then
            echo "renovate-token: bad token id" >&2
            failed=1
            continue
          fi
          # No --fail: the status decides. A retried DELETE that already went
          # through answers 404, which is done too.
          status="$(curl_auth --retry 3 --request DELETE --output /dev/null --write-out '%{http_code}' "$api/$id")" || status=000
          case "$status" in
            204 | 404) echo "renovate-token: deleted token $id" ;;
            *)
              echo "renovate-token: deleting token $id failed (HTTP $status)" >&2
              failed=1
              ;;
          esac
        done
        return "$failed"
      }

      case "''${1:-}" in
        mint)
          rm -f "$token_file"
          revoke
          name="renovate-$(date +%s)"
          response="$(mktemp -p "$runtime")"
          body="$(jq -cn --arg name "$name" --argjson scopes ${lib.escapeShellArg (builtins.toJSON scopes)} '{name: $name, scopes: $scopes}')"
          # No retry: a repeated POST would make a second token.
          curl_auth --fail --request POST --header 'Content-Type: application/json' \
            --data "$body" --output "$response" "$api" \
            || { rm -f "$response"; exit 1; }
          token="$(jq -r 'if (.sha1 | type) == "string" then .sha1 else "" end' "$response")"
          rm -f "$response"
          [[ "$token" =~ ^[0-9a-f]{40}$ ]] || { echo "renovate-token: no token in the response" >&2; exit 1; }
          # For the unit's dynamic user, which owns the runtime directory.
          owner="$(stat -c %u:%g "$runtime")"
          printf '%s' "$token" > "$token_file"
          chown "$owner" "$token_file"
          chmod 0400 "$token_file"
          echo "renovate-token: minted $name"
          ;;
        revoke)
          rm -f "$token_file"
          revoke
          ;;
        *)
          echo "usage: renovate-token mint|revoke" >&2
          exit 2
          ;;
      esac
    '';
  };

  mirrorArgsFor =
    upstream: fork:
    lib.escapeShellArgs [
      "-forge"
      forge
      "-fork"
      fork
      "-upstream"
      upstream
      "-base"
      "master"
    ];
  mirrorArgs = mirrorArgsFor upstream fork;
in
{
  imports = [
    (import ./_renovate-omnissiah.nix {
      inherit
        bot
        mirror
        mirrorArgs
        mirrorArgsFor
        ;
    })
  ];

  clan.core.vars.generators.renovate-bot = botBase // {
    files = botBase.files // {
      password = {
        secret = true;
        mode = "0400";
      };
    };
    script = botBase.script + ''
      printf '%s' "$password" > "$out/password"
    '';
  };

  # A read-only GitHub token for Renovate's github.com lookups (the workflows'
  # `uses:` pins such as actions/checkout: without one Renovate skips them and
  # warns on the Dependency Dashboard). Public data only: a fine-grained token with
  # no repository access and no permissions, and an expiry within a year (a longer
  # one is refused by some orgs, see the devzero-inc 403). Set it from the clipboard
  # rather than the hidden prompt, which has mangled long tokens before:
  #   wl-paste | clan vars set ryza renovate-github-token/token
  clan.core.vars.generators.renovate-github-token = {
    prompts.token = {
      description = "Read-only GitHub token for Renovate's github.com lookups (fine-grained, no permissions)";
      type = "hidden";
    };
    files.token = {
      secret = true;
      mode = "0400";
    };
    runtimeInputs = [ pkgs.coreutils ];
    script = ''
      token="$(tr -d '\r\n' < "$prompts/token")"
      case "$token" in
        github_pat_*|ghp_*) ;;
        *) echo "not a GitHub token (expected github_pat_... or ghp_...)" >&2; exit 1 ;;
      esac
      printf '%s' "$token" > "$out/token"
    '';
  };

  services.renovate = {
    enable = true;
    # Sunday night, ryza's local time (Europe/Zagreb); `schedule` below lets
    # branches be made only in that window. `systemctl start renovate` runs it
    # now; outside the window it only refreshes the Dependency Dashboard, whose
    # checkboxes force a pending update.
    schedule = "Sun *-*-* 22:00:00";
    # git is in the unit's path already. Cargo.lock updates run cargo from here
    # (binarySource global): stable is enough, the template's nightly is for
    # gpui's build, not for resolving. The workspace's rust-version (resolver 3)
    # bounds what cargo picks.
    runtimePackages = [
      pkgs.cargo
      pkgs.rustc
    ];
    settings = {
      platform = "forgejo";
      endpoint = "${forge}/api/v1/";
      gitAuthor = "Renovate Bot <${bot}@forge.ugalabugala.org>";
      # The bot's fork, not the template: Renovate skips forks unless told.
      repositories = [ fork ];
      forkProcessing = "enabled";
      onboarding = false;
      requireConfig = "optional";
      binarySource = "global";
      # A repository run that ends in a known error exits non-zero (3 system,
      # 4 platform, 5 config, 6 temporary, 7 lock file / external host /
      # credentials, 8 unknown), so the unit fails and RenovateRunFailed fires.
      # Without it Renovate exits 0 after e.g. "Lock file error - aborting",
      # which opens no pull request at all (2026-12-06). A disabled repository
      # (fork processing off, archived, no package files) still exits 0.
      exitCodeForErrors = true;

      # Gradle stays out until gradle-deps.json can be refreshed with it
      # (ci-android fails on a stale lock); nix (flake.lock) stays with
      # machines.yml. Only these two run.
      enabledManagers = [
        "cargo"
        "github-actions"
      ];
      # Forgejo workflows. The default patterns cover .forgejo/workflows too;
      # stated here so the scope doesn't depend on a default.
      github-actions.managerFilePatterns = [ "/(^|/)\\.forgejo/workflows/[^/]+\\.ya?ml$/" ];
      # Renovate's defaults, plus what is updated by other means: the frozen
      # dependency layer (ADR 0025, rebased by policy), the templates `cli new`
      # renders, and the CLI's archetype and xtask fixtures.
      ignorePaths = [
        "**/node_modules/**"
        "**/bower_components/**"
        "nix/deps-base/**"
        "templates/**"
        "tools/cli/archetypes-deps/**"
        # HOM-69 phase 2: the frozen archetypes base, rebased only by `just rebase-archetypes-deps`.
        "tools/cli/archetypes-deps-base/**"
        "tools/xtask/fixtures/**"
      ];

      # Every PR is a full template CI run (30-40 min on the slots).
      timezone = "Europe/Zagreb";
      schedule = [
        "* 20-23 * * 0"
        "* 0-5 * * 1"
      ];
      # Up to three open at once. The timer starts one run a week, and Renovate
      # creates neither a branch nor a PR past prHourlyLimit, so that limit is the
      # number a run can open: equal to the concurrent one, each Sunday tops the
      # open PRs back up to three. (At 1 it was one new PR a week.)
      prConcurrentLimit = 3;
      prHourlyLimit = 3;
      # Rebase only on conflicts: each rebase is a force-push and a new CI run.
      rebaseWhen = "conflicted";
      # Only releases at least this old go into a branch (internalChecksFilter
      # "strict", the default, leaves newer ones out until they age). Besides
      # the usual reason (a bad release is often yanked within days), it keeps
      # Renovate off its abort path: a branch whose lock file update fails and
      # whose newest release is under 2 hours old makes Renovate throw
      # `lockfile-error` and abort the whole repository, so no branch at all
      # gets a pull request that week (2026-12-06). With every release older,
      # such a branch still gets its pull request, with the lock file error
      # in its body. Two weeks is not a delay for security fixes: those reach
      # the template through its nightly advisories run, not through Renovate.
      minimumReleaseAge = "14 days";
      automerge = false;
      dependencyDashboard.enabled = true;
      semanticCommits = "enabled";
      packageRules =
        # Crates released together share one PR for a breaking bump: apart,
        # each fails to build. Breaking only, so their non-breaking updates stay
        # in the one group below. (Renovate's group:monorepos preset would also
        # pull their patch releases out of that group.)
        map
          (
            family:
            {
              matchManagers = [ "cargo" ];
              matchIsBreaking = true;
              groupName = family.name;
              groupSlug = family.name;
            }
            // removeAttrs family [ "name" ]
          )
          [
            {
              name = "opentelemetry";
              matchSourceUrls = [ "https://github.com/open-telemetry/opentelemetry-rust" ];
            }
            {
              name = "sea-orm";
              matchSourceUrls = [ "https://github.com/SeaQL/sea-orm" ];
            }
            {
              name = "icu4x";
              matchSourceUrls = [ "https://github.com/unicode-org/icu4x" ];
            }
            {
              name = "rand";
              matchPackageNames = [
                "rand"
                "rand_core"
                "rand_chacha"
              ];
            }
          ]
        ++ [
          {
            # One PR for every non-breaking Cargo update. Cargo's breaking
            # updates (majors, and minors below 1.0) each keep their own PR, or
            # their family's above.
            matchManagers = [ "cargo" ];
            matchUpdateTypes = [
              "minor"
              "patch"
            ];
            matchIsBreaking = false;
            groupName = "cargo non-breaking";
            groupSlug = "cargo-non-breaking";
          }
          {
            # One PR for all workflow actions, majors included.
            matchManagers = [ "github-actions" ];
            groupName = "forgejo actions";
            groupSlug = "forgejo-actions";
            separateMajorMinor = false;
          }
          {
            # The wasm-bindgen family (wasm-bindgen, js-sys, web-sys,
            # wasm-bindgen-futures) is bumped by hand, never by Renovate:
            #   - a bump must move the template's `wasm-bindgen-cli_0_2_<n>`
            #     alias (nix/web.nix, nix/pipeline/pipeline.nix) to the same
            #     version, or trunk's build fails;
            #   - its crates pin each other exactly (`js-sys = "=0.3.103"`), so
            #     only `cargo update -p` of all four together resolves. Renovate
            #     updates one crate at a time (`--precise`), which always fails.
            # On 2026-12-06 that failure put the cargo non-breaking group on the
            # abort path (minimumReleaseAge above).
            matchManagers = [ "cargo" ];
            matchSourceUrls = [ "https://github.com/wasm-bindgen/wasm-bindgen" ];
            enabled = false;
          }
          {
            # textwrap stays below 0.16.3 (the template's ADR 0021): from 0.16.3
            # its default features pull icu_segmenter_data into Cargo.lock, which
            # `cargo xtask check` refuses, and facet_generate leaves no way to turn
            # them off. On 2026-12-13 the non-breaking group widened the
            # template's `<0.16.3` ceiling to `<0.16.5` (#220). Lift this together
            # with the ceiling in the template's Cargo.toml.
            matchManagers = [ "cargo" ];
            matchPackageNames = [ "textwrap" ];
            allowedVersions = "<0.16.3";
          }
        ];
    };
  };

  systemd.services.renovate = {
    # Network for minting; after the forge is reachable.
    wants = [ "network-online.target" ];
    after = [ "network-online.target" ];
    serviceConfig = {
      # The token file; gone when the unit stops.
      RuntimeDirectory = "renovate";
      RuntimeDirectoryMode = "0700";
      # `+`: as root, outside the sandbox (see tokenTool).
      ExecStartPre = "+${lib.getExe tokenTool} mint";
      # Runs after success, failure and a failed mint alike.
      ExecStopPost = "+${lib.getExe tokenTool} revoke";
      # The read-only GitHub token (renovate-github-token above): Renovate only.
      LoadCredential = "github-com-token:${vars.renovate-github-token.files.token.path}";
    };
    # Replaces the module's script, which reads `credentials`: this run's token
    # is minted after the unit starts. Each step's failure fails the run (and
    # RenovateRunFailed, nixidy prometheus-stack/renovate-alerts.nix, says so);
    # the token reaches Renovate only through its environment and
    # renovate-mirror only through the file. A failed Renovate run still
    # mirrors the pull requests it left in the fork, then fails the unit with
    # Renovate's exit code (exitCodeForErrors above).
    script = lib.mkForce ''
      set -euo pipefail
      token_file="$RUNTIME_DIRECTORY/token"
      ${lib.getExe mirror} ${mirrorArgs} -token-file "$token_file" prepare
      renovate_status=0
      RENOVATE_TOKEN="$(< "$token_file")" \
        RENOVATE_GITHUB_COM_TOKEN="$(< "$CREDENTIALS_DIRECTORY/github-com-token")" \
        ${lib.getExe cfg.package} || renovate_status=$?
      ${lib.getExe mirror} ${mirrorArgs} -token-file "$token_file" mirror
      if ((renovate_status != 0)); then
        echo "renovate exited with status $renovate_status" >&2
        exit "$renovate_status"
      fi
    '';
  };

  # A run missed while ryza was down starts at the next boot.
  systemd.timers.renovate.timerConfig.Persistent = true;

  # State: the module's StateDirectory (repository clones, HOME with cargo's
  # registry cache) is a DynamicUser directory under /var/lib/private, which
  # ryza keeps (configuration.nix). The CacheDirectory (/var/cache/renovate,
  # package lookups) is deliberately not kept: the rollback root drops it on
  # reboot and the next run fetches again.
}
