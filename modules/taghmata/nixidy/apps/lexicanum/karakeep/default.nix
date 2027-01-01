{ ... }: {
  nixidy.envs.prod.apps.karakeep =
    {
      config,
      charts,
      cartographa,
      vars,
      ingressAnnotations,
      ...
    }:
    let
      namespace = "karakeep";
      domain = config.noosphere.domain;
      sso = config.noosphere.sso;
      meiliSecret = "karakeep-meilisearch-secret";
      pve2Pool = import ../../_pve2-pool.nix;
    in
    {
      # The chart makes the Ingress, so the family page gets its tile from here.
      glance.familyTiles.karakeep = {
        category = "productivity";
        description = "Bookmark Management";
        family = "Save links and read them later";
        url = "https://karakeep.${domain}";
        icon = "di:karakeep";
      };

      applications.karakeep = {
        inherit namespace;
        createNamespace = true;

        sopsSecrets = [
          "karakeep-meilisearch-secret"
          "karakeep-secret"
        ];

        helm.releases.karakeep = {
          chart = charts.karakeep-app.karakeep;

          values = {
            applicationHost = "karakeep.${domain}";

            secrets = {
              karakeep.enabled = false;
              meilesearch.enabled = false;
            };

            meilisearch.auth.existingMasterKeySecret = meiliSecret;
            # 7-day usage: memory p95 37.7 Mi / max 37.8 Mi, CPU p90 0.0008
            # cores. Request keeps the meilisearch pod out of BestEffort.
            meilisearch.resources.requests = {
              cpu = "5m";
              memory = "48Mi";
            };

            ingress = {
              karakeep.annotations = ingressAnnotations {
                glance = {
                  name = "Karakeep";
                  icon = "di:karakeep";
                  url = "https://karakeep.${domain}";
                  description = "Bookmark Management";
                  id = "karakeep";
                  parent = "karakeep";
                  category = "productivity";
                };
              };

              karakeep.tls = [
                {
                  secretName = "karakeep-tls";
                  hosts = [ "karakeep.${domain}" ];
                }
              ];
            };
            controllers = {
              # The chart asks 500m CPU for headless Chrome; it uses ~7m (7-day p95).
              # With CPU requests at 97-99% on every node (2026-12-11) that 500m kept
              # a pinned Postgres replica from scheduling. Limit unchanged (1 CPU).
              chrome = {
                # Memory: median 293Mi (2026-12-10..28, HOM-141); the chart asks 100Mi.
                containers.chrome.resources.requests = {
                  cpu = "25m";
                  memory = "320Mi";
                };
                pod = {
                  inherit (pve2Pool) tolerations affinity;
                  priorityClassName = "best-effort-apps";
                  # Chrome is PID 1 and never reaps its exited helpers; with a
                  # shared namespace the pause container is PID 1 and reaps them
                  # (76 zombies on lucius, 2026-12-15, HOM-223).
                  shareProcessNamespace = true;
                };
              };
              karakeep = {
                statefulset = {
                  volumeClaimTemplates = [
                    {
                      name = "data";
                      accessMode = "ReadWriteOnce";
                      size = "2Gi";
                      storageClass = "longhorn";
                      globalMounts = [ { path = "/data"; } ];
                    }
                  ];
                };

                containers = {
                  karakeep = {
                    # 7-day usage: CPU p95 ~0.01 cores, memory p95 263 Mi / max 275 Mi. A request
                    # keeps it out of BestEffort, so a saturated node (terra, 2026-12-10, load ~40)
                    # can no longer starve its startup.
                    resources.requests = {
                      cpu = "50m";
                      memory = "320Mi";
                    };
                    # Startup (Next.js + workers + migrations) can take over a minute on a busy
                    # node; the chart's liveness (10 s delay, 1 s timeout) killed it in a loop.
                    # The startup probe holds liveness off for up to 5 min.
                    probes = {
                      startup = {
                        enabled = true;
                        custom = true;
                        spec = {
                          httpGet = {
                            path = "/api/health";
                            port = 3000;
                          };
                          periodSeconds = 10;
                          timeoutSeconds = 5;
                          failureThreshold = 30;
                        };
                      };
                      liveness = {
                        enabled = true;
                        custom = true;
                        spec = {
                          httpGet = {
                            path = "/api/health";
                            port = 3000;
                          };
                          periodSeconds = 20;
                          timeoutSeconds = 5;
                          failureThreshold = 3;
                        };
                      };
                      readiness = {
                        enabled = true;
                        custom = true;
                        spec = {
                          httpGet = {
                            path = "/api/health";
                            port = 3000;
                          };
                          periodSeconds = 10;
                          timeoutSeconds = 5;
                          failureThreshold = 3;
                        };
                      };
                    };
                    env = {
                      NEXTAUTH_URL = "https://karakeep.${domain}";
                      OAUTH_WELLKNOWN_URL = sso.wellKnownUrl;
                      OAUTH_SCOPE = "openid email profile";
                      OAUTH_PROVIDER_NAME = "Pocket ID";
                      OAUTH_ALLOW_DANGEROUS_EMAIL_ACCOUNT_LINKING = true;

                      # AI tags from phalanx's models (HOM-122), through the proxy in
                      # machines/phalanx/llama-swap.nix; docs/manual.md "Karakeep AI
                      # tagging". The key only switches tagging on; nothing checks it.
                      OPENAI_BASE_URL = "http://${cartographa.hosts.phalanx.ip}:8002/v1";
                      OPENAI_API_KEY = "unused";
                      # llama-swap ids (machines/phalanx/strata.nix). The text model
                      # runs without a vision encoder, so pictures use another one.
                      INFERENCE_TEXT_MODEL = "qwen4-35b-a3b-ud-iq4_xs-512k";
                      INFERENCE_IMAGE_MODEL = "nemochonk-nano-ultra";
                      # Tags need no reasoning.
                      OPENAI_REASONING_EFFORT = "none";
                      OPENAI_IMAGE_REASONING_EFFORT = "none";
                      INFERENCE_CONTEXT_LENGTH = "8192";
                      # A model takes 40-80 s to load, longer when it must first
                      # wait for another one's request to finish.
                      INFERENCE_JOB_TIMEOUT_SEC = "600";
                      OPENAI_TIMEOUT_SEC = "600";
                    };

                    envFrom = [
                      {
                        secretRef = {
                          name = "karakeep-secret";
                        };
                      }
                      {
                        secretRef = {
                          name = "karakeep-oidc";
                        };
                      }
                      {
                        secretRef = {
                          name = meiliSecret;
                        };
                      }
                    ];
                  };
                };
              };
            };
          };
        };
      };
    };
}
