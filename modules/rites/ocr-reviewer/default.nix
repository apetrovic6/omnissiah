# Automatic Forgejo pull-request reviews with alibaba/open-code-review:
#   packages.open-code-review     the upstream `ocr` CLI
#   packages.ocr-reviewer         the stdlib-only Go runner driving `ocr`
#   nixosModules.ocr-reviewer     systemd oneshot + timer with LoadCredential
#   checks.ocr-reviewer-module    eval-only check of the NixOS module output
{ self, ... }:
{
  perSystem =
    { pkgs, lib, ... }:
    {
      packages = {
        open-code-review = pkgs.callPackage ./_ocr.nix { };
        ocr-reviewer = pkgs.callPackage ./_reviewer.nix { };
      };

      checks.ocr-reviewer-module =
        let
          evalConfig =
            extra:
            pkgs.nixos {
              imports = [
                self.nixosModules.ocr-reviewer
                {
                  # Minimal stub so stock NixOS boot/fs assertions stay silent in this eval check.
                  system.stateVersion = "25.11";
                  boot.loader.grub.enable = false;
                  fileSystems."/" = {
                    device = "/dev/null";
                    fsType = "ext4";
                  };
                }
                extra
              ];
            };

          baseFixture = {
            services.imperium.ocrReviewer = {
              enable = true;
              forges.ugalabugala = {
                url = "https://forge.ugalabugala.org";
                username = "review-bot";
                passwordFile = "/run/secrets/forge-ugalabugala";
                repos = [ "manjo/rust-app-template" ];
              };
              reviewers = {
                qwen = {
                  label = "Qwen 3.8 Max";
                  protocol = "openai";
                  url = "https://token-plan.ap-southeast-1.maas.aliyuncs.com/compatible-mode/v1";
                  model = "qwen3.8-max";
                  tokenFile = "/run/secrets/llm-qwen";
                };
                claude = {
                  label = "Claude Opus 5.5";
                  protocol = "anthropic";
                  url = "https://api.anthropic.com";
                  model = "claude-opus-5-5";
                  tokenFile = "/run/secrets/llm-claude";
                  extraBody = {
                    output_config = {
                      effort = "high";
                    };
                  };
                  monthlyBudgetUsd = 95;
                  prices = {
                    input = 4.0;
                    output = 20.0;
                    cacheRead = 0.2;
                    cacheWrite = 5.0;
                  };
                };
              };
            };
          };

          evalWithGate =
            gate:
            evalConfig (
              lib.recursiveUpdate baseFixture {
                services.imperium.ocrReviewer.reviewers.claude.gate = gate;
              }
            );
          eval = evalWithGate {
            minChangedLines = 300;
            paths = [
              "**/db/**"
              ".forgejo/*?.yml"
            ];
            fallbackFor = "qwen";
          };
          evalFallbackOnly = evalWithGate { fallbackFor = "qwen"; };
          evalEmptyGate = evalWithGate { };
          malformedGatePaths = [
            ""
            " \t"
            (builtins.fromJSON ''"\u00a0"'')
            "src/has space"
            "/src"
            "src/"
            "src//file"
            "src/[ab]"
            "src/]"
            "src/\\*"
            "src/foo**"
            "src/***"
          ];
          evalUnknownFallback = evalWithGate { fallbackFor = "missing"; };
          evalSelfFallback = evalWithGate { fallbackFor = "claude"; };
          gateThresholdAccepted =
            threshold:
            let
              gate =
                (evalWithGate { minChangedLines = threshold; })
                .config.services.imperium.ocrReviewer.reviewers.claude.gate;
            in
            (builtins.tryEval gate.minChangedLines).success;
          unit = eval.config.systemd.services.ocr-reviewer;
          svc = unit.serviceConfig;
          timer = eval.config.systemd.timers.ocr-reviewer.timerConfig;
          cfgJson = builtins.fromJSON (
            builtins.unsafeDiscardStringContext eval.config.services.imperium.ocrReviewer.configFile.text
          );
          ruleJson = builtins.fromJSON (
            builtins.unsafeDiscardStringContext eval.config.services.imperium.ocrReviewer.ruleFile.text
          );

          expectedCreds = [
            "forge-ugalabugala:/run/secrets/forge-ugalabugala"
            "llm-claude:/run/secrets/llm-claude"
            "llm-qwen:/run/secrets/llm-qwen"
          ];
          actualCreds = builtins.sort builtins.lessThan svc.LoadCredential;

          findByName = name: list: lib.findFirst (x: x.name == name) null list;
          qwenCfg = findByName "qwen" cfgJson.reviewers;
          claudeCfg = findByName "claude" cfgJson.reviewers;
          forgeCfg = findByName "ugalabugala" cfgJson.forges;

          failedAssertions =
            cfg: map (a: a.message) (builtins.filter (a: !a.assertion) cfg.config.assertions);

          evalNoForges = evalConfig {
            services.imperium.ocrReviewer = {
              enable = true;
              reviewers.qwen = baseFixture.services.imperium.ocrReviewer.reviewers.qwen;
            };
          };
          evalNoReviewers = evalConfig {
            services.imperium.ocrReviewer = {
              enable = true;
              forges.ugalabugala = baseFixture.services.imperium.ocrReviewer.forges.ugalabugala;
            };
          };
          evalBudgetNoPrices = evalConfig {
            services.imperium.ocrReviewer = {
              enable = true;
              forges.ugalabugala = baseFixture.services.imperium.ocrReviewer.forges.ugalabugala;
              reviewers.claude = {
                label = "Claude";
                protocol = "anthropic";
                url = "https://api.anthropic.com";
                model = "claude-opus-5-5";
                tokenFile = "/run/secrets/llm-claude";
                monthlyBudgetUsd = 95;
              };
            };
          };
          evalBadForgeName = evalConfig {
            services.imperium.ocrReviewer = {
              enable = true;
              forges."Bad:Name" = baseFixture.services.imperium.ocrReviewer.forges.ugalabugala;
              reviewers.qwen = baseFixture.services.imperium.ocrReviewer.reviewers.qwen;
            };
          };
          evalBadReviewerName = evalConfig {
            services.imperium.ocrReviewer = {
              enable = true;
              forges.ugalabugala = baseFixture.services.imperium.ocrReviewer.forges.ugalabugala;
              reviewers."Bad/Name" = baseFixture.services.imperium.ocrReviewer.reviewers.qwen;
            };
          };
          evalBadRepo = evalConfig {
            services.imperium.ocrReviewer = {
              enable = true;
              forges.ugalabugala = baseFixture.services.imperium.ocrReviewer.forges.ugalabugala // {
                repos = [ "not-a-repo" ];
              };
              reviewers.qwen = baseFixture.services.imperium.ocrReviewer.reviewers.qwen;
            };
          };
          evalHttpForge = evalConfig {
            services.imperium.ocrReviewer = {
              enable = true;
              forges.ugalabugala = baseFixture.services.imperium.ocrReviewer.forges.ugalabugala // {
                url = "http://forge.ugalabugala.org";
              };
              reviewers.qwen = baseFixture.services.imperium.ocrReviewer.reviewers.qwen;
            };
          };

          checks = [
            {
              ok = failedAssertions eval == [ ];
              msg = "valid fixture triggered assertions: ${builtins.toJSON (failedAssertions eval)}";
            }
            {
              ok = builtins.any (lib.hasInfix "forge") (failedAssertions evalNoForges);
              msg = "missing-forges assertion did not fire";
            }
            {
              ok = builtins.any (lib.hasInfix "reviewer") (failedAssertions evalNoReviewers);
              msg = "missing-reviewers assertion did not fire";
            }
            {
              ok = builtins.any (lib.hasInfix "prices") (failedAssertions evalBudgetNoPrices);
              msg = "budget-without-prices assertion did not fire";
            }
            {
              ok = builtins.any (lib.hasInfix "forge names") (failedAssertions evalBadForgeName);
              msg = "bad forge name assertion did not fire";
            }
            {
              ok = builtins.any (lib.hasInfix "reviewer names") (failedAssertions evalBadReviewerName);
              msg = "bad reviewer name assertion did not fire";
            }
            {
              ok = builtins.any (lib.hasInfix "owner/repo") (failedAssertions evalBadRepo);
              msg = "bad repo assertion did not fire";
            }
            {
              ok = builtins.any (lib.hasInfix "https://") (failedAssertions evalHttpForge);
              msg = "non-https forge url assertion did not fire";
            }
            {
              ok = failedAssertions evalFallbackOnly == [ ];
              msg = "fallback-only gate triggered assertions: ${builtins.toJSON (failedAssertions evalFallbackOnly)}";
            }
            {
              ok = builtins.any (lib.hasInfix "at least one gate condition") (failedAssertions evalEmptyGate);
              msg = "empty gate assertion did not fire";
            }
            {
              ok =
                let
                  wronglyAccepted = builtins.filter (
                    pattern:
                    !builtins.any (lib.hasInfix "well-formed repository-relative globs") (
                      failedAssertions (evalWithGate {
                        paths = [ pattern ];
                      })
                    )
                  ) malformedGatePaths;
                in
                wronglyAccepted == [ ];
              msg = "malformed gate glob assertion did not fire for every invalid path";
            }
            {
              ok = builtins.any (lib.hasInfix "existing reviewer") (failedAssertions evalUnknownFallback);
              msg = "unknown gate fallback reviewer assertion did not fire";
            }
            {
              ok = builtins.any (lib.hasInfix "must not name the gated reviewer itself") (
                failedAssertions evalSelfFallback
              );
              msg = "self gate fallback reviewer assertion did not fire";
            }
            {
              ok = !(gateThresholdAccepted 0) && !(gateThresholdAccepted (-1));
              msg = "gate minChangedLines accepted zero or a negative threshold";
            }
            {
              ok = actualCreds == expectedCreds;
              msg = "LoadCredential mismatch: got ${builtins.toJSON actualCreds}, want ${builtins.toJSON expectedCreds}";
            }
            {
              ok =
                svc.Type == "oneshot"
                && svc.DynamicUser
                && svc.StateDirectory == "ocr-reviewer"
                && svc.TimeoutStartSec == "6h"
                && unit.restartIfChanged == false
                && unit.stopIfChanged == false
                && lib.hasSuffix " --config ${eval.config.services.imperium.ocrReviewer.configFile}" svc.ExecStart;
              msg = "unexpected service basics in ocr-reviewer.service";
            }
            {
              ok =
                svc.NoNewPrivileges
                && svc.ProtectSystem == "strict"
                && svc.ProtectHome
                && svc.PrivateTmp
                && svc.PrivateDevices
                && svc.ProtectKernelTunables
                && svc.ProtectKernelModules
                && svc.ProtectControlGroups
                && svc.ProtectProc == "invisible"
                && svc.ProcSubset == "pid"
                &&
                  svc.RestrictAddressFamilies == [
                    "AF_INET"
                    "AF_INET6"
                    "AF_UNIX"
                  ]
                && svc.RestrictNamespaces
                && svc.LockPersonality
                && svc.SystemCallArchitectures == "native"
                && svc.CapabilityBoundingSet == ""
                && svc.UMask == "0077";
              msg = "missing systemd hardening option on ocr-reviewer.service";
            }
            {
              ok = timer.OnBootSec == "5min" && timer.OnUnitInactiveSec == "5min" && timer.Persistent == false;
              msg = "unexpected timerConfig: ${builtins.toJSON timer}";
            }
            {
              ok =
                cfgJson.state_dir == "/var/lib/ocr-reviewer"
                && cfgJson.max_tokens_budget == 400000
                && cfgJson.review_timeout_minutes == 60
                && cfgJson.max_reviews_per_pr_per_day == 4;
              msg = "unexpected top-level config JSON fields";
            }
            {
              ok =
                forgeCfg != null
                && forgeCfg.url == "https://forge.ugalabugala.org"
                && forgeCfg.username == "review-bot"
                && forgeCfg.password_file == "/run/credentials/ocr-reviewer.service/forge-ugalabugala"
                && forgeCfg.repos == [ "manjo/rust-app-template" ];
              msg = "unexpected forge config JSON: ${builtins.toJSON forgeCfg}";
            }
            {
              ok =
                qwenCfg != null
                && qwenCfg.protocol == "openai"
                && qwenCfg.token_file == "/run/credentials/ocr-reviewer.service/llm-qwen"
                && qwenCfg.extra_body == null
                && qwenCfg.monthly_budget_usd == null
                && qwenCfg.prices == null
                && qwenCfg.gate == null;
              msg = "unexpected qwen reviewer config JSON: ${builtins.toJSON qwenCfg}";
            }
            {
              ok =
                claudeCfg != null
                && claudeCfg.protocol == "anthropic"
                && claudeCfg.token_file == "/run/credentials/ocr-reviewer.service/llm-claude"
                &&
                  claudeCfg.extra_body == {
                    output_config = {
                      effort = "high";
                    };
                  }
                && claudeCfg.monthly_budget_usd == 95
                &&
                  claudeCfg.prices == {
                    input = 4.0;
                    output = 20.0;
                    cache_read = 0.2;
                    cache_write = 5.0;
                  }
                &&
                  claudeCfg.gate == {
                    min_changed_lines = 300;
                    paths = [
                      "**/db/**"
                      ".forgejo/*?.yml"
                    ];
                    fallback_for = "qwen";
                  };
              msg = "unexpected claude reviewer config JSON: ${builtins.toJSON claudeCfg}";
            }
            {
              ok =
                ruleJson.include == [
                  "**/*_test.*"
                  "**/*_tests.*"
                  "**/*.test.*"
                  "**/*.spec.*"
                  "**/tests/**"
                  "**/test/**"
                ];
              msg = "unexpected rule JSON: ${builtins.toJSON ruleJson}";
            }
          ];

          failures = map (c: c.msg) (builtins.filter (c: !c.ok) checks);
        in
        assert lib.assertMsg (failures == [ ]) (
          "ocr-reviewer-module check failed:\n" + lib.concatStringsSep "\n" failures
        );
        # Discard string context so this eval-only check never triggers building
        # the Go packages or git just to record the verified JSON summary.
        pkgs.writeText "ocr-reviewer-module-check.json" (
          builtins.unsafeDiscardStringContext (
            builtins.toJSON {
              loadCredential = actualCreds;
              config = cfgJson;
              rule = ruleJson;
              timer = timer;
            }
          )
        );
    };

  flake.nixosModules.ocr-reviewer =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      inherit (lib)
        mkEnableOption
        mkIf
        mkOption
        types
        ;
      cfg = config.services.imperium.ocrReviewer;
      gates = builtins.filter (g: g != null) (map (r: r.gate) (builtins.attrValues cfg.reviewers));

      # Match Go's unicode.IsSpace without relying on the evaluator's locale.
      forbiddenGateGlobChars = builtins.fromJSON ''
        ["[", "]", "\\", " ", "\t", "\n", "\u000b", "\f", "\r", "\u0085", "\u00a0",
         "\u1680", "\u2000", "\u2001", "\u2002", "\u2003", "\u2004", "\u2005",
         "\u2006", "\u2007", "\u2008", "\u2009", "\u200a", "\u2028", "\u2029",
         "\u202f", "\u205f", "\u3000"]
      '';
      validGateGlob =
        pattern:
        builtins.replaceStrings forbiddenGateGlobChars (map (_: "") forbiddenGateGlobChars) pattern
        == pattern
        && lib.all (part: part != "" && (part == "**" || !lib.hasInfix "**" part)) (
          lib.splitString "/" pattern
        );

      ruleFile = pkgs.writeText "ocr-rule.json" (
        builtins.toJSON {
          include = cfg.ruleIncludes;
          exclude = cfg.ruleExcludes;
        }
      );

      configData = {
        state_dir = "/var/lib/ocr-reviewer";
        ocr = lib.getExe cfg.ocrPackage;
        git = lib.getExe pkgs.git;
        rule_file = "${ruleFile}";
        max_tokens_budget = cfg.maxTokensBudget;
        review_timeout_minutes = cfg.reviewTimeoutMinutes;
        max_reviews_per_pr_per_day = cfg.maxReviewsPerPrPerDay;
        forges = lib.mapAttrsToList (name: forge: {
          inherit name;
          inherit (forge) url username repos;
          password_file = "/run/credentials/ocr-reviewer.service/forge-${name}";
        }) cfg.forges;
        reviewers = lib.mapAttrsToList (name: reviewer: {
          inherit name;
          inherit (reviewer)
            label
            protocol
            url
            model
            ;
          token_file = "/run/credentials/ocr-reviewer.service/llm-${name}";
          extra_body = reviewer.extraBody;
          monthly_budget_usd = reviewer.monthlyBudgetUsd;
          max_tokens_budget = reviewer.maxTokensBudget;
          gate =
            if reviewer.gate == null then
              null
            else
              {
                inherit (reviewer.gate) paths;
                min_changed_lines = reviewer.gate.minChangedLines;
                fallback_for = reviewer.gate.fallbackFor;
              };
          prices =
            if reviewer.prices == null then
              null
            else
              {
                inherit (reviewer.prices) input output;
                cache_read = reviewer.prices.cacheRead;
                cache_write = reviewer.prices.cacheWrite;
              };
        }) cfg.reviewers;
      };

      configFile = pkgs.writeText "ocr-reviewer-config.json" (builtins.toJSON configData);

      credentials =
        lib.mapAttrsToList (name: forge: "forge-${name}:${forge.passwordFile}") cfg.forges
        ++ lib.mapAttrsToList (name: reviewer: "llm-${name}:${reviewer.tokenFile}") cfg.reviewers;
    in
    {
      options.services.imperium.ocrReviewer = {
        enable = mkEnableOption "automatic Forgejo pull-request reviews with open-code-review";

        package = mkOption {
          type = types.package;
          default = pkgs.callPackage ./_reviewer.nix { };
          defaultText = lib.literalExpression "pkgs.callPackage ./_reviewer.nix { }";
          description = "The ocr-reviewer runner package.";
        };

        ocrPackage = mkOption {
          type = types.package;
          default = pkgs.callPackage ./_ocr.nix { };
          defaultText = lib.literalExpression "pkgs.callPackage ./_ocr.nix { }";
          description = "The open-code-review (`ocr`) CLI package.";
        };

        interval = mkOption {
          type = types.str;
          default = "5min";
          description = "Systemd time span between the end of one review pass and the start of the next.";
        };

        maxTokensBudget = mkOption {
          type = types.ints.positive;
          default = 400000;
          description = "Per-review token budget passed to `ocr review --max-tokens-budget`.";
        };

        reviewTimeoutMinutes = mkOption {
          type = types.ints.positive;
          default = 60;
          description = "Maximum minutes allowed for a single `ocr review` invocation before its process group is killed.";
        };

        maxReviewsPerPrPerDay = mkOption {
          type = types.ints.positive;
          default = 4;
          description = "Maximum `ocr` runs per pull request, per reviewer, per UTC day; additional commits wait until the next UTC day.";
        };

        ruleIncludes = mkOption {
          type = types.listOf types.str;
          default = [
            "**/*_test.*"
            "**/*_tests.*"
            "**/*.test.*"
            "**/*.spec.*"
            "**/tests/**"
            "**/test/**"
          ];
          description = ''
            Glob patterns written to the rule JSON passed via `--rule`.
            Passing `--rule` overrides `include`/`exclude` file filters so test
            files skipped by `ocr` by default are reviewed. To prevent a PR from
            supplying custom review rules via `.opencodereview/rule.json`, the
            runner also deletes `.opencodereview/` from the checked-out work
            tree before invoking `ocr`.
          '';
        };

        ruleExcludes = mkOption {
          type = types.listOf types.str;
          # Generated files ocr's defaults don't know: they reach the review because `.json`
          # and `.toml` are on its extension allowlist, and the per-file size gate only drops a
          # diff above the model's prompt limit. rust-app-template #184's 205 kB gradle-deps.json
          # ran two Qwen reviews into the token budget (1.2M+ tokens, incomplete). Lock files
          # (`*.lock`) are already out: `.lock` isn't an allowed extension.
          default = [
            "**/gradle-deps.json"
            "nix/deps-base/**"
            "**/generated/**"
          ];
          description = ''
            Glob patterns written to the rule JSON's `exclude` (gitignore-style, matched
            case-insensitively by `ocr`); excluded files are never reviewed. Keep in sync with
            `countsTowardSize` in reviewer/git.go, which leaves the same files out of the size gate.
          '';
        };

        forges = mkOption {
          type = types.attrsOf (
            types.submodule {
              options = {
                url = mkOption {
                  type = types.str;
                  description = "HTTPS base URL of the Forgejo instance (e.g. https://forge.ugalabugala.org).";
                };
                username = mkOption {
                  type = types.str;
                  description = "Forgejo username used for HTTP basic auth on API and git requests.";
                };
                passwordFile = mkOption {
                  type = types.str;
                  description = "Runtime path to a file containing the Forgejo password or token (loaded via LoadCredential).";
                };
                repos = mkOption {
                  type = types.listOf types.str;
                  description = "Repositories to review on this forge, each formatted as `owner/repo`.";
                };
              };
            }
          );
          default = { };
          description = "Forgejo instances to poll for open pull requests.";
        };

        reviewers = mkOption {
          type = types.attrsOf (
            types.submodule {
              options = {
                label = mkOption {
                  type = types.str;
                  description = "Human-readable name displayed in posted Forgejo reviews.";
                };
                protocol = mkOption {
                  type = types.enum [
                    "openai"
                    "anthropic"
                  ];
                  description = "LLM wire protocol expected by `ocr` (`OCR_LLM_PROTOCOL`).";
                };
                url = mkOption {
                  type = types.str;
                  description = "LLM API base URL (`OCR_LLM_URL`).";
                };
                model = mkOption {
                  type = types.str;
                  description = "Model identifier (`OCR_LLM_MODEL`).";
                };
                tokenFile = mkOption {
                  type = types.str;
                  description = "Runtime path to a file containing the LLM API token (loaded via LoadCredential).";
                };
                extraBody = mkOption {
                  type = types.nullOr (types.attrsOf types.anything);
                  default = null;
                  description = "Optional JSON object applied via `ocr config set llm.extra_body` before reviewing.";
                };
                monthlyBudgetUsd = mkOption {
                  type = types.nullOr types.number;
                  default = null;
                  description = "Optional monthly UTC spend cap in USD (requires `prices`); reviews pause until next month once reached.";
                };
                maxTokensBudget = mkOption {
                  type = types.nullOr types.ints.positive;
                  default = null;
                  example = 1000000;
                  description = "This reviewer's ocr token budget per review; null uses the global `maxTokensBudget`. A flat-rate model can take more than a priced one, whose crash charge also follows this.";
                };
                gate = mkOption {
                  type = types.nullOr (
                    types.submodule {
                      options = {
                        minChangedLines = mkOption {
                          type = types.nullOr types.ints.positive;
                          default = null;
                          description = "Minimum added plus deleted lines in the full pull request diff, excluding lock and generated files.";
                        };
                        paths = mkOption {
                          type = types.listOf types.str;
                          default = [ ];
                          description = ''
                            Case-sensitive repository-relative globs; any matching changed path
                            passes the gate. Use one or more non-empty slash-separated components
                            without whitespace, brackets or backslashes. Within a component, `*`
                            matches zero or more characters and `?` matches one. Adjacent stars
                            are only allowed as a whole `**` component, which matches zero or
                            more components before another component and one or more at the end.
                          '';
                        };
                        fallbackFor = mkOption {
                          type = types.nullOr types.str;
                          default = null;
                          description = ''
                            Another reviewer whose two PR-specific OCR failures on the current head
                            also pass the gate. Infrastructure failures, such as provider errors,
                            quota errors or timeouts, do not count.
                          '';
                        };
                      };
                    }
                  );
                  default = null;
                  description = ''
                    Optional gate until this reviewer has posted its first review of a pull
                    request. At least one configured condition must pass. A recorded skip
                    stays in effect until the next push even if the gate's line threshold
                    or path patterns change; `fallbackFor` may still independently qualify
                    the same head.
                  '';
                };
                prices = mkOption {
                  type = types.nullOr (
                    types.submodule {
                      options = {
                        input = mkOption {
                          type = types.number;
                          description = "Uncached input token price in USD per million tokens.";
                        };
                        output = mkOption {
                          type = types.number;
                          description = "Output token price in USD per million tokens.";
                        };
                        cacheRead = mkOption {
                          type = types.number;
                          description = "Cache-read token price in USD per million tokens.";
                        };
                        cacheWrite = mkOption {
                          type = types.number;
                          description = "Cache-write token price in USD per million tokens.";
                        };
                      };
                    }
                  );
                  default = null;
                  description = "Optional token pricing table used to estimate per-review cost and monthly spend.";
                };
              };
            }
          );
          default = { };
          description = "LLM reviewers available for open pull requests.";
        };

        # Exposed read-only so eval-only checks can inspect the generated JSON
        # without import-from-derivation.
        configFile = mkOption {
          type = types.package;
          internal = true;
          readOnly = true;
          default = configFile;
          description = "Generated JSON configuration derivation passed to ocr-reviewer.";
        };

        ruleFile = mkOption {
          type = types.package;
          internal = true;
          readOnly = true;
          default = ruleFile;
          description = "Generated JSON rule derivation passed to ocr.";
        };
      };

      config = mkIf cfg.enable {
        assertions = [
          {
            assertion = cfg.forges != { };
            message = "services.imperium.ocrReviewer: configure at least one forge when enabled.";
          }
          {
            assertion = cfg.reviewers != { };
            message = "services.imperium.ocrReviewer: configure at least one reviewer when enabled.";
          }
          {
            assertion = lib.all (r: r.monthlyBudgetUsd == null || r.prices != null) (
              builtins.attrValues cfg.reviewers
            );
            message = "services.imperium.ocrReviewer: reviewers with monthlyBudgetUsd set must also configure prices.";
          }
          {
            assertion = lib.all (g: g.minChangedLines != null || g.paths != [ ] || g.fallbackFor != null) gates;
            message = "services.imperium.ocrReviewer: configure at least one gate condition per enabled gate.";
          }
          {
            assertion = lib.all (g: lib.all validGateGlob g.paths) gates;
            message = "services.imperium.ocrReviewer: reviewer gate paths must be well-formed repository-relative globs; use non-empty slash-separated components without whitespace, brackets or backslashes, with ** allowed only as a whole component.";
          }
          {
            assertion = lib.all (
              g: g.fallbackFor == null || builtins.hasAttr g.fallbackFor cfg.reviewers
            ) gates;
            message = "services.imperium.ocrReviewer: reviewer gate fallbackFor must name an existing reviewer.";
          }
          {
            assertion = lib.all (
              name:
              let
                gate = cfg.reviewers.${name}.gate;
              in
              gate == null || gate.fallbackFor != name
            ) (builtins.attrNames cfg.reviewers);
            message = "services.imperium.ocrReviewer: reviewer gate fallbackFor must not name the gated reviewer itself.";
          }
          {
            assertion = lib.all (n: builtins.match "[a-z0-9][a-z0-9-]*" n != null) (
              builtins.attrNames cfg.forges
            );
            message = "services.imperium.ocrReviewer: forge names must match ^[a-z0-9][a-z0-9-]*$.";
          }
          {
            assertion = lib.all (n: builtins.match "[a-z0-9][a-z0-9-]*" n != null) (
              builtins.attrNames cfg.reviewers
            );
            message = "services.imperium.ocrReviewer: reviewer names must match ^[a-z0-9][a-z0-9-]*$.";
          }
          {
            assertion = lib.all (
              f: lib.all (r: builtins.match "[A-Za-z0-9._-]+/[A-Za-z0-9._-]+" r != null) f.repos
            ) (builtins.attrValues cfg.forges);
            message = "services.imperium.ocrReviewer: every repo must match owner/repo (^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$).";
          }
          {
            assertion = lib.all (f: lib.hasPrefix "https://" f.url) (builtins.attrValues cfg.forges);
            message = "services.imperium.ocrReviewer: every forge url must start with https://.";
          }
        ];

        systemd.services.ocr-reviewer = {
          description = "Review open Forgejo pull requests with open-code-review";
          wants = [ "network-online.target" ];
          after = [ "network-online.target" ];
          # Do not interrupt an in-progress review pass or block activation on deploy;
          # the timer picks up the updated unit on the next pass.
          restartIfChanged = false;
          stopIfChanged = false;
          serviceConfig = {
            Type = "oneshot";
            ExecStart = "${lib.getExe cfg.package} --config ${configFile}";
            DynamicUser = true;
            # With DynamicUser=yes, state lives in /var/lib/private/ocr-reviewer;
            # hosts with impermanence must persist /var/lib/private across reboots.
            StateDirectory = "ocr-reviewer";
            StateDirectoryMode = "0700";
            # A single pass may run several multi-minute reviews sequentially.
            TimeoutStartSec = "6h";
            LoadCredential = credentials;
            NoNewPrivileges = true;
            ProtectSystem = "strict";
            ProtectHome = true;
            PrivateTmp = true;
            PrivateDevices = true;
            ProtectKernelTunables = true;
            ProtectKernelModules = true;
            ProtectControlGroups = true;
            ProtectProc = "invisible";
            ProcSubset = "pid";
            RestrictAddressFamilies = [
              "AF_INET"
              "AF_INET6"
              "AF_UNIX"
            ];
            RestrictNamespaces = true;
            LockPersonality = true;
            SystemCallArchitectures = "native";
            CapabilityBoundingSet = "";
            UMask = "0077";
          };
        };

        systemd.timers.ocr-reviewer = {
          description = "Periodic Forgejo pull-request review with open-code-review";
          wantedBy = [ "timers.target" ];
          timerConfig = {
            OnBootSec = "5min";
            OnUnitInactiveSec = cfg.interval;
            Persistent = false;
          };
        };
      };
    };
}
