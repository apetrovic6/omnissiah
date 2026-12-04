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

          eval = evalConfig baseFixture;
          svc = eval.config.systemd.services.ocr-reviewer.serviceConfig;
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
              ok = actualCreds == expectedCreds;
              msg = "LoadCredential mismatch: got ${builtins.toJSON actualCreds}, want ${builtins.toJSON expectedCreds}";
            }
            {
              ok =
                svc.Type == "oneshot"
                && svc.DynamicUser
                && svc.StateDirectory == "ocr-reviewer"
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
                && cfgJson.review_timeout_minutes == 60;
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
                && qwenCfg.prices == null;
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

      ruleFile = pkgs.writeText "ocr-rule.json" (builtins.toJSON { include = cfg.ruleIncludes; });

      configData = {
        state_dir = "/var/lib/ocr-reviewer";
        ocr = lib.getExe cfg.ocrPackage;
        git = lib.getExe pkgs.git;
        rule_file = "${ruleFile}";
        max_tokens_budget = cfg.maxTokensBudget;
        review_timeout_minutes = cfg.reviewTimeoutMinutes;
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
            Passing `--rule` both includes test files that `ocr` skips by default
            and takes precedence over any PR-controlled `.opencodereview/rule.json`.
          '';
        };

        forges = mkOption {
          type = types.attrsOf (
            types.submodule {
              options = {
                url = mkOption {
                  type = types.str;
                  description = "Base URL of the Forgejo instance (e.g. https://forge.ugalabugala.org).";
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
                  description = "Optional monthly UTC spend cap in USD; reviews pause until next month once reached.";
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
                          default = 0;
                          description = "Cache-read token price in USD per million tokens.";
                        };
                        cacheWrite = mkOption {
                          type = types.number;
                          default = 0;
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
          description = "LLM reviewers to run on each open pull request.";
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
        ];

        systemd.services.ocr-reviewer = {
          description = "Review open Forgejo pull requests with open-code-review";
          wants = [ "network-online.target" ];
          after = [ "network-online.target" ];
          serviceConfig = {
            Type = "oneshot";
            ExecStart = "${lib.getExe cfg.package} --config ${configFile}";
            DynamicUser = true;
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
