# Automatic PR reviews (modules/rites/ocr-reviewer, plan in
# ~/.herdr/notes/open-code-review-plan.md): start a pass five minutes after the
# last one finishes. Qwen reviews every PR; Claude joins for large or sensitive
# changes or when Qwen fails twice on the same head for PR-specific reasons.
# Both review new commits incrementally where possible and post separate
# Forgejo reviews as `review-bot`. Advisory only: never a merge gate.
#
# State (which commits were reviewed, the month's Claude spend) lives in the
# service's DynamicUser state dir under /var/lib/private, which ryza already
# keeps across reboots (configuration.nix).
{
  self,
  config,
  lib,
  pkgs,
  ...
}:
let
  vars = config.clan.core.vars.generators;

  # review-bot's password, needed twice: tofunix creates the account with it
  # (it reads the sops-encrypted `ocr-review-bot` file, like every tofunix
  # var) and the service here logs in with it (the deployed `password` file).
  # One generator writes both from the same random value, so they can't drift.
  # tofunix keeps the account's password after creation (ignore_changes), so
  # never regenerate this alone: docs/manual.md "Machines pull requests" has the rule.
  reviewBotBase =
    (self.lib.mkSopsGenerators pkgs {
      ocr-review-bot = {
        random.password = "-hex 24";
        data.password = "$password";
      };
    }).ocr-review-bot;
in
{
  imports = [ self.nixosModules.ocr-reviewer ];

  clan.core.vars.generators = {
    ocr-review-bot = reviewBotBase // {
      files = reviewBotBase.files // {
        password = {
          secret = true;
          mode = "0400";
        };
      };
      script = reviewBotBase.script + ''
        printf '%s' "$password" > "$out/password"
      '';
    };

    # The Anthropic Console key `ocr-reviewer`, for the Claude reviewer only.
    # Set it from the clipboard rather than the hidden prompt, which has
    # mangled long tokens before:
    #   wl-paste | clan vars set ryza ocr-reviewer-anthropic/api-key
    ocr-reviewer-anthropic = {
      prompts.api-key = {
        description = "Anthropic API key for the PR reviewer (Console key `ocr-reviewer`, sk-ant-...)";
        type = "hidden";
      };
      files.api-key = {
        secret = true;
        mode = "0400";
      };
      runtimeInputs = [ pkgs.coreutils ];
      script = ''
        key="$(tr -d '\r\n' < "$prompts/api-key")"
        case "$key" in
          sk-ant-*) ;;
          *) echo "not an Anthropic API key (expected sk-ant-...)" >&2; exit 1 ;;
        esac
        printf '%s' "$key" > "$out/api-key"
      '';
    };
  };

  services.imperium.ocrReviewer = {
    enable = true;

    forges.ugalabugala = {
      url = "https://forge.ugalabugala.org";
      username = "review-bot";
      passwordFile = vars.ocr-review-bot.files.password.path;
      # Every repo listed here also needs review-bot's read grant in tofunix
      # (_tofunix/scriptorium/forge-cerberus.nix `reviewRepos`): the account
      # is restricted and sees nothing else.
      repos = [
        "manjo/rust-app-template"
        "manjo/nopresh"
      ];
    };

    # The same review-bot account and password on the cluster forge
    # (_tofunix/scriptorium/forge-noosphere.nix `reviewRepos`, same rule).
    forges.noosphere = {
      url = "https://forge.noosphere.uk";
      username = "review-bot";
      passwordFile = vars.ocr-review-bot.files.password.path;
      repos = [
        "manjo/lustrum"
        "manjo/auspex"
        "monolith-softworks/tally"
        "monolith-softworks/inanna"
        "manjo/mushroom-farmer"
        "manjo/macropad"
        "manjo/sabnzbd-tui"
        "manjo/logios"
      ];
    };

    reviewers = {
      # Alibaba Model Studio token plan, Singapore endpoint (the Hermes key,
      # pi-api-keys/qwen-api-key). OCR's default protocol is Anthropic, so it
      # has to be set: without it OCR posts to .../v1/messages and gets a 400.
      qwen = {
        label = "Qwen4 Max";
        protocol = "openai";
        url = "https://token-plan.ap-southeast-1.maas.aliyuncs.com/compatible-mode/v1";
        # A/B on rust-app-template #166 (2026-12-06, same token plan): qwen4-max finished
        # complete in 5 min at 1.3M tokens with no provider timeouts; qwen3.8-max stayed
        # partial (3.4M, timeouts in every run). Claude covers most PRs (gate 100 lines),
        # so this is the always-on second opinion, and completeness matters most.
        model = "qwen4-max";
        tokenFile = vars.pi-api-keys.files.qwen-api-key.path;
        # Flat-rate token plan: no cost per token, so a big PR (rust-app-template
        # #174, 23 files) needn't stop at the global 400k meant for Claude. 1M still
        # ended most template reviews "incomplete" (43 of 67 by 2026-12-06): ocr
        # explores each selected file with git-grep and reads (~330k tokens per file
        # there). An A/B on #166 used 3.4M; 3M lets every file get its turn.
        maxTokensBudget = 3000000;
      };

      # Paid per token from the Console's API credit; the org's monthly spend
      # limit ($100) is the hard cap, this budget the soft one just below it.
      # Thinking can't be disabled on Opus 5.5 (a 400), so no `thinking` in
      # extraBody, unlike upstream's CI example; effort defaults to medium.
      claude = {
        label = "Claude Opus 5.5";
        protocol = "anthropic";
        url = "https://api.anthropic.com";
        model = "claude-opus-5-5";
        tokenFile = vars.ocr-reviewer-anthropic.files.api-key.path;
        extraBody.output_config.effort = "high";
        # 400k (the global default) cut reviews off at ~430k; with generated files
        # excluded (#234) #166 took 295k complete. Headroom for bigger PRs, ~$0.30 more
        # where it's used; the monthly limit below still caps the spend.
        maxTokensBudget = 600000;
        monthlyBudgetUsd = 95;
        gate = {
          # Claude reviews complete, fast and cheap here (rust-app-template #166: 295k tokens,
          # 1 min, ~$0.50, complete) while Qwen 3.8 Max stays partial on most template PRs
          # (3.4M tokens, provider timeouts), so let most real PRs get Claude: was 300.
          minChangedLines = 100;
          fallbackFor = "qwen";
          paths = [
            "**/migrations/**"
            "**/*migration*"
            "**/*migration*/**"
            "**/db/**"
            "**/*_pg.rs"
            "**/sql/**"
            "**/*.sql"
            "**/auth*/**"
            "**/oidc/**"
            "**/*session*"
            "**/*session*/**"
            "**/*cookie*"
            "**/*cookie*/**"
            "**/crypto/**"
            "**/*secret*"
            "**/*secret*/**"
            "**/*token*"
            "**/*token*/**"
            "**/jobs/**"
            "**/*queue*"
            "**/*queue*/**"
            "**/worker*/**"
            ".forgejo/**"
            "**/*.nix"
            "**/Dockerfile*"
          ];
        };
        # USD per million tokens. Cache writes at 1.25x input, Anthropic's
        # usual rate for 5-minute cache writes.
        prices = {
          input = 4.0;
          output = 20.0;
          cacheRead = 0.2;
          cacheWrite = 5.0;
        };
      };
    };
  };
}
