# Obsidian sync (HOM-53): the CouchDB that Self-hosted LiveSync on every
# device syncs with, from the official chart (apache/couchdb-helm). docs/manual.md
# "Obsidian sync" has the onboarding and the operator steps.
#
# - One node, not a CouchDB cluster: Longhorn keeps two replicas and a daily
#   backup of the volume, every device holds a full copy of its vault, and
#   LiveSync is offline-first, so a pod moving to another node only pauses
#   sync. A three-node cluster would triple the memory for nothing.
#   `single_node = true` creates the system databases at start, so the chart's
#   autoSetup Job (a helm post-install hook) stays off.
# - Served at couchdb.noosphere.uk by the LAN's Traefik only: Blocky maps
#   noosphere.uk to the Traefik VIP on the LAN, and the newt resource
#   `noosphere` (machines/cerberus/newt.nix) carries *.noosphere.uk over the
#   VPN. Public DNS answers the name too (the Cloudflare wildcard points at
#   cypramundi), but Pangolin has no public resource for it, so the VPS answers
#   404. The docs/manual.md check tests exactly that.
# - The Ingress publishes only what LiveSync uses: `/` (server info), `/_up`,
#   `/_session` and each vault's database. The admin surface (`/_utils`,
#   `/_node`, `/_config`, `/_users`, `/_all_dbs`, `/_replicate`, ...) is not
#   routed; reach Fauxton with `kubectl port-forward` (docs/manual.md). `/_replicate`
#   in particular would let any vault login make CouchDB fetch URLs inside the
#   cluster.
# - One database and user per vault (cartographa/_obsidian.nix), created by
#   the PostSync Job below. Every vault user can reach only its own database.
#   The notes are end-to-end encrypted by the plugin before they get here.
#
# Renders only once the clan vars exist (`clan vars generate stygies`,
# taghmata/reliquary/obsidian): with none of them the app is absent, not
# broken. With only some (a vault added, vars not generated yet), evaluation
# fails: rendering without them would drop the Application, and ArgoCD would
# prune it.
{ ... }: {
  nixidy.envs.prod.apps.obsidian =
    {
      charts,
      config,
      cartographa,
      ingressAnnotations,
      vars,
      lib,
      ...
    }:
    let
      namespace = "obsidian";
      domain = config.noosphere.domain;
      inherit (cartographa.obsidian) vaults;
      host = "${cartographa.obsidian.host}.${domain}";

      # The chart names the client Service `<release>-svc-couchdb` and
      # everything else `<release>-couchdb`.
      release = "obsidian";
      service = "${release}-svc-couchdb";
      port = 5984;

      adminSecret = "couchdb-admin";
      vaultSecret = name: "couchdb-vault-${name}";
      generators = [
        "obsidian-couchdb-admin"
      ]
      ++ map (name: "obsidian-vault-${name}") (lib.attrNames vaults);
      missing = lib.filter (generator: !builtins.pathExists (vars.shared generator generator)) generators;
      anyGenerated = lib.length missing < lib.length generators;
      checked =
        if missing == [ ] then
          lib.id
        else
          throw "obsidian: the vars ${lib.concatStringsSep ", " missing} are missing; run `clan vars generate stygies`";
      adminVar = vars.shared "obsidian-couchdb-admin" "obsidian-couchdb-admin";

      # Creates each vault's database and user and limits the database to that
      # user. Idempotent: a database that exists answers 412; the user is
      # written only when its password does not log in (so a rotated var is
      # applied, and an unchanged one is not rewritten on every sync);
      # _security is put every time. It never deletes anything: a vault taken
      # out of cartographa keeps its database and user until removed by hand.
      #
      # curlimages/curl has no jq. The values are hex, so they need no
      # escaping in JSON, and _rev is cut out with sed.
      bootstrap = ''
        set -eu
        base=http://${service}:${toString port}
        admin="$COUCHDB_USER:$COUCHDB_PASSWORD"

        i=0
        until curl -fsS -o /dev/null -u "$admin" "$base/_up"; do
          i=$((i + 1))
          [ "$i" -lt 60 ] || { echo "CouchDB did not come up" >&2; exit 1; }
          sleep 5
        done

        for dir in /vaults/*/; do
          user=$(cat "$dir/username")
          pass=$(cat "$dir/password")
          db=$(cat "$dir/database")

          code=$(curl -sS -o /dev/null -w '%{http_code}' -u "$admin" -X PUT "$base/$db")
          case "$code" in
            201 | 202) echo "$db: created" ;;
            412) ;;
            *) echo "$db: create failed, HTTP $code" >&2; exit 1 ;;
          esac

          code=$(curl -sS -o /dev/null -w '%{http_code}' -u "$user:$pass" "$base/_session")
          if [ "$code" != 200 ]; then
            doc="$base/_users/org.couchdb.user:$user"
            rev=$(curl -sS -u "$admin" "$doc" | sed -n 's/.*"_rev":"\([^"]*\)".*/\1/p')
            code=$(printf '{"name":"%s","password":"%s","roles":[],"type":"user"%s}' \
                "$user" "$pass" "''${rev:+,\"_rev\":\"$rev\"}" \
              | curl -sS -o /dev/null -w '%{http_code}' -u "$admin" -X PUT \
                  -H 'Content-Type: application/json' --data-binary @- "$doc")
            case "$code" in
              201 | 202) echo "$user: user written" ;;
              *) echo "$user: user write failed, HTTP $code" >&2; exit 1 ;;
            esac
          fi

          code=$(printf '{"admins":{"names":[],"roles":[]},"members":{"names":["%s"],"roles":[]}}' "$user" \
            | curl -sS -o /dev/null -w '%{http_code}' -u "$admin" -X PUT \
                -H 'Content-Type: application/json' --data-binary @- "$base/$db/_security")
          [ "$code" = 200 ] || { echo "$db: _security failed, HTTP $code" >&2; exit 1; }
        done
        echo "bootstrap done"
      '';
    in
    {
      applications.obsidian = lib.mkIf anyGenerated (checked {
        inherit namespace;
        createNamespace = true;

        sopsSecrets = generators;

        # Wave -1, before the StatefulSet (wave 0), so a rotated admin
        # password is in the Secret before the checksum restarts the pod. ArgoCD
        # has no health check for SopsSecret, so this orders the apply but does
        # not wait for the operator; docs/manual.md "Rotating" has the fallback. The
        # operator ignores annotations (the tracking-id one is already there).
        resources.sopsSecrets =
          lib.genAttrs ([ adminSecret ] ++ map vaultSecret (lib.attrNames vaults))
            (_: {
              metadata.annotations."argocd.argoproj.io/sync-wave" = "-1";
            });

        helm.releases.${release} = {
          chart = charts.apache.couchdb;

          # CouchDB does not talk to the Kubernetes API; the chart has no value
          # for this (serviceAccount.enabled = false only drops the name).
          transformer = map (
            object:
            if object.kind == "StatefulSet" then
              lib.recursiveUpdate object { spec.template.spec.automountServiceAccountToken = false; }
            else
              object
          );

          values = {
            clusterSize = 1;
            allowAdminParty = false;
            # A helm post-install hook running `finish_cluster`; single_node
            # below makes the system databases instead.
            autoSetup.enabled = false;

            # The chart's createAdminSecret makes up a new password on every
            # render (randAlphaNum), so the Secret comes from clan vars
            # instead. erlangCookie is required too, though the chart's README
            # leaves it out of its example.
            createAdminSecret = false;
            extraSecretName = adminSecret;

            serviceAccount = {
              enabled = false;
              create = false;
            };

            # A new admin Secret must restart CouchDB: the chart's own
            # checksum/secret hashes its (unused) Secret template, which is
            # empty here, so it never changes. The sops-encrypted var changes
            # exactly when the admin generator is regenerated.
            annotations."checksum/couchdb-admin" = builtins.hashFile "sha256" adminVar;

            # docker.io, through the Harbor mirror. 3.5.3, not the chart's
            # appVersion 3.5.1: the 3.5.1 image predates the Erlang/OTP security
            # fixes CouchDB shipped as 3.5.2.1, and 3.5.3 also removes a
            # quadratic scan in the _bulk_docs path LiveSync writes through
            # (CouchDB's whatsnew/3.5). The chart's templates are the same
            # for any 3.5.
            image = {
              repository = "couchdb";
              tag = "3.5.3";
            };
            initImage = {
              repository = "busybox";
              tag = "1.38.0";
              pullPolicy = "IfNotPresent";
            };

            # Longhorn's default class: two replicas, Retain, and (with no
            # recurring-job label) its `default` group, so snapshot-daily and
            # backup-daily to the NAS. The claim comes from
            # volumeClaimTemplates, which ArgoCD never prunes.
            persistentVolume = {
              enabled = true;
              storageClass = "longhorn";
              size = "10Gi";
            };

            # HOM-52: a request so the pod is not BestEffort, a memory limit, no
            # CPU limit. A guess for a new service: re-measure after 14 days
            # (p95 and max) and adjust.
            resources = {
              requests = {
                cpu = "50m";
                memory = "256Mi";
              };
              limits.memory = "1Gi";
            };
            initResources = {
              requests = {
                cpu = "5m";
                memory = "8Mi";
              };
              limits.memory = "32Mi";
            };

            # The probes are an `exec curl -u` (require_valid_user below). The
            # chart's 1 s timeout and 0 s delay would restart a healthy pod on a
            # busy node.
            livenessProbe = {
              initialDelaySeconds = 30;
              timeoutSeconds = 5;
              failureThreshold = 6;
            };
            readinessProbe.timeoutSeconds = 5;

            # Rendered into default.d/chart.ini. Self-hosted LiveSync's own
            # server settings (utils/couchdb/couchdb-init.sh, docs/
            # setup_own_server.md), plus the uuid the chart requires: a fixed
            # server identity, not a secret.
            couchdbConfig = {
              couchdb = {
                uuid = "c8848a2fd23e85c272070d807e91eecd";
                single_node = true;
                max_document_size = "50000000";
              };
              chttpd = {
                bind_address = "any";
                # Also what switches the chart's probes to an authenticated curl.
                require_valid_user = true;
                # 256 MiB, not LiveSync's recommended 4 GiB: one authenticated
                # request of that size could OOM the 1 Gi pod, and with files
                # capped at 20 MB (and sent as chunks) nothing legitimate comes
                # near it.
                max_http_request_size = "268435456";
                enable_cors = true;
              };
              chttpd_auth.require_valid_user = true;
              httpd = {
                WWW-Authenticate = ''Basic realm="couchdb"'';
                enable_cors = true;
              };
              # Obsidian desktop, iOS and Android, in that order.
              cors = {
                origins = "app://obsidian.md, capacitor://localhost, http://localhost";
                credentials = true;
                headers = "accept, authorization, content-type, origin, referer";
                methods = "GET,PUT,POST,HEAD,DELETE";
                max_age = "3600";
              };
            };
          };
        };

        # Only what LiveSync uses (see the header). Each vault is its database
        # path Exact plus everything under it: this Traefik matches Prefix by
        # characters, so a bare /vault-work Prefix would also route
        # /vault-workshop.
        resources.ingresses.couchdb = {
          metadata = {
            inherit namespace;
            annotations = ingressAnnotations { entrypoints = "websecure"; };
          };
          spec = {
            ingressClassName = "traefik";
            tls = [
              {
                hosts = [ host ];
                secretName = "couchdb-tls";
              }
            ];
            rules = [
              {
                inherit host;
                http.paths =
                  map
                    (path: {
                      inherit path;
                      pathType = "Exact";
                      backend.service = {
                        name = service;
                        port.number = port;
                      };
                    })
                    [
                      "/"
                      "/_up"
                      "/_session"
                    ]
                  ++ lib.concatMap (name: [
                    {
                      path = "/vault-${name}";
                      pathType = "Exact";
                      backend.service = {
                        name = service;
                        port.number = port;
                      };
                    }
                    {
                      path = "/vault-${name}/";
                      pathType = "Prefix";
                      backend.service = {
                        name = service;
                        port.number = port;
                      };
                    }
                  ]) (lib.attrNames vaults);
              }
            ];
          };
        };

        resources.configMaps.couchdb-bootstrap = {
          metadata = { inherit namespace; };
          data."bootstrap.sh" = bootstrap;
        };

        # A hook on a Job, never on the stateful resources. It runs after every
        # sync, once the StatefulSet is healthy.
        resources.jobs.couchdb-bootstrap = {
          metadata = {
            inherit namespace;
            annotations = {
              "argocd.argoproj.io/hook" = "PostSync";
              "argocd.argoproj.io/hook-delete-policy" = "BeforeHookCreation";
            };
          };
          spec = {
            backoffLimit = 6;
            template.spec = {
              restartPolicy = "OnFailure";
              automountServiceAccountToken = false;
              containers = [
                {
                  name = "bootstrap";
                  # docker.io, through the Harbor mirror.
                  image = "curlimages/curl:8.23.0";
                  command = [
                    "sh"
                    "/scripts/bootstrap.sh"
                  ];
                  env =
                    map
                      (
                        { name, key }:
                        {
                          inherit name;
                          valueFrom.secretKeyRef = {
                            name = adminSecret;
                            inherit key;
                          };
                        }
                      )
                      [
                        {
                          name = "COUCHDB_USER";
                          key = "adminUsername";
                        }
                        {
                          name = "COUCHDB_PASSWORD";
                          key = "adminPassword";
                        }
                      ];
                  resources = {
                    requests = {
                      cpu = "10m";
                      memory = "16Mi";
                    };
                    limits.memory = "64Mi";
                  };
                  securityContext = {
                    allowPrivilegeEscalation = false;
                    readOnlyRootFilesystem = true;
                    capabilities.drop = [ "ALL" ];
                  };
                  volumeMounts = [
                    {
                      name = "scripts";
                      mountPath = "/scripts";
                      readOnly = true;
                    }
                    {
                      name = "vaults";
                      mountPath = "/vaults";
                      readOnly = true;
                    }
                  ];
                }
              ];
              volumes = [
                {
                  name = "scripts";
                  configMap.name = "couchdb-bootstrap";
                }
                {
                  name = "vaults";
                  projected.sources = map (name: {
                    secret = {
                      name = vaultSecret name;
                      items =
                        map
                          (key: {
                            inherit key;
                            path = "${name}/${key}";
                          })
                          [
                            "username"
                            "password"
                            "database"
                          ];
                    };
                  }) (lib.attrNames vaults);
                }
              ];
            };
          };
        };
      });
    };
}
