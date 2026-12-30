# The `tofunix` CLI: OpenTofu with its providers, bound to the configuration
# in ./_tofunix. `nix build .#tofunix.tfjson` is the generated configuration.
{ inputs, ... }: {
  perSystem =
    {
      pkgs,
      lib,
      self',
      ...
    }:
    {
      # The network configuration's DHCP against cartographa, and its firewall
      # invariants (networkCheck).
      checks.tofunix-network = self'.packages.tofunix.network.check;
      # The hallway repeater's invariants (hallwayCheck).
      checks.tofunix-hallway = self'.packages.tofunix.hallway.check;
      checks.tofunix-encryption = self'.packages.tofunix.encryptionCheck;

      packages.tofunix =
        let
          # Mirror fetchurl's proxy passthrough for upstream provider
          # metadata. The FOD's output hash and address stay unchanged.
          tofu = inputs.tofunix.lib {
            inherit lib;
            pkgs = pkgs // {
              runCommand =
                name: args: script:
                if lib.hasPrefix "opentofu-fetch-provider-spec-" name then
                  pkgs.runCommand name
                    (
                      args
                      // {
                        impureEnvVars = lib.fetchers.proxyImpureEnvVars;
                      }
                    )
                    ''
                      if [[ -n "''${NIX_SSL_CERT_FILE:-}" ]]; then
                        export CURL_CA_BUNDLE="$NIX_SSL_CERT_FILE"
                      fi
                      ${script}
                    ''
                else
                  pkgs.runCommand name args script;
            };
          };

          # owner/repo = { version; hash; }. To bump one: change the version, empty
          # the hash, and take the new one from the build error.
          providers = {
            "hashicorp/local" = {
              version = "2.9.1";
              hash = "sha256-nqtdLyIRKh0OFKycGjUB5CUP2b5joFNLSZ65M8GRhqI=";
            };
            "goharbor/harbor" = {
              version = "3.12.5";
              hash = "sha256-mbFowZuYGVRKyZLp6AX1G89bBvbhYSY/OCW38gx7nss=";
            };
            "adyxax/forgejo" = {
              version = "1.5.8";
              hash = "sha256-vvwHjIcX79hWe2xjuw+LSTArTQ61zNUMGL02YgGGvp8=";
            };
            "go-gitea/gitea" = {
              version = "0.8.1";
              hash = "sha256-5XasOnXuplfri018rogl5rZq9OKjJwQ0CUsUusQTIbg=";
            };
            "carlpett/sops" = {
              version = "1.4.1";
              hash = "sha256-AlnuMNkmsTTRVI7VVoC8q7y64zx/+K833RtgEFK8A2s=";
            };
            "integrations/github" = {
              version = "6.6.0";
              hash = "sha256-4YaFJfGo7NPRGS51musdgGTtDTeYUtkkZYjDW7ISgHE=";
            };
            # 3.x speaks the Pocket ID v3 API (/api/admin/...), 2.x only v2.
            "pocket-id/pocketid" = {
              version = "3.2.0";
              hash = "sha256-azbhosFMvH8v8bWLfqmMLwD4V8LEu4SrzTovbPOC7ts=";
            };
            "hashicorp/kubernetes" = {
              version = "3.2.1";
              hash = "sha256-U9ZcNapbdiR0xzb/1j8Q2bPO4U2kh+VWse9OaSdehKs=";
            };
            "devopsarr/sonarr" = {
              version = "3.6.0";
              hash = "sha256-3tkENzL/3jxwl0gyE2tW9Muf4Eot5VFTHySNryawptw=";
            };
            "devopsarr/radarr" = {
              version = "2.6.0";
              hash = "sha256-+Uk91im4uYLbOSDDnIlORupgJvfQ3kiksdobB5Df1eE=";
            };
            "devopsarr/prowlarr" = {
              version = "3.2.2";
              hash = "sha256-Zyjk5G1r5O5PG/Fs6RjJNkaA/l6WpSBVYuRNlTTqIUw=";
            };
            "devopsarr/seerr" = {
              version = "1.0.0";
              hash = "sha256-JCothBVu4Pu9fbZzlfTD4EWKU12UTC5RCGykVw34hOM=";
            };
            # Lidarr 1.13.0 cannot decode the live API's UsenetDownloadProtocol.
          };
          # MikroTik RouterOS, used only by the network configuration
          # (./_tofunix/network). Every configuration requires every pinned
          # provider, so the two share one lock file.
          #
          # Built from source for one patch: 1.99.1 sends `vrf` back in every
          # update of a routeros_ip_address, which RouterOS 7.21+ refuses with
          # "unknown parameter vrf", so ./_tofunix/network/lan.nix could not be
          # switched (seen in the 2026-12-27 rehearsal). Once a release has
          # https://github.com/terraform-routeros/terraform-provider-routeros/pull/984,
          # move it back to `providers` above. Renovate doesn't see it here. After
          # any change: `nix run .#tofunix.offline -- lock .terraform.lock.hcl`.
          routeros =
            (pkgs.terraform-providers.terraform-routeros_routeros.override {
              rev = "v1.99.1";
              hash = "sha256-zi2/DVrUMlnnUV+P0KeIpHTkA73g6IKs/Yrsob4MoVM=";
              vendorHash = "sha256-8pva3cc8ur/Ojufevdn64dtTxt/Hi+QL928ZRVTIFC4=";
              provider-source-address = "${providerRegistry}/terraform-routeros/routeros";
            }).overrideAttrs
              (old: {
                patches = (old.patches or [ ]) ++ [ ./_routeros-ip-address-vrf.patch ];
              });
          providerRegistry = "registry.opentofu.org";
          providerArgs = lib.mapAttrs (
            source: pin:
            let
              parts = lib.splitString "/" source;
            in
            {
              owner = lib.head parts;
              repo = lib.last parts;
              # Seerr 1.0.0 is published only on the Terraform registry.
              registry = if source == "devopsarr/seerr" then "registry.terraform.io" else providerRegistry;
              inherit (pin) version hash;
            }
          ) providers;
          providerSpecs = lib.mapAttrs (_: tofu.fetchProviderSpec) providerArgs;
          plugins =
            lib.mapAttrsToList (
              source: pin:
              if pin.registry == providerRegistry then
                tofu.mkOpentofuProvider pin
              else
                let
                  # nixpkgs' OpenTofu wrapper maps Terraform registry packages
                  # into the OpenTofu registry's mirror directory.
                  platform = "${pkgs.go.GOOS}_${pkgs.go.GOARCH}";
                  spec = builtins.fromJSON (builtins.readFile "${providerSpecs.${source}}/${platform}.json");
                in
                tofu.mkTerraformProvider {
                  inherit (pin) owner repo version;
                  registry = providerRegistry;
                  src = pkgs.fetchurl {
                    url = spec.download_url;
                    sha256 = spec.shasum;
                  };
                }
            ) providerArgs
            ++ [
              (pkgs.callPackage (inputs.synology-provider + "/package.nix") { })
              routeros
            ];

          mkConfigCli =
            root:
            tofu.mkCliAio {
              inherit plugins;
              moduleConfig = {
                imports = [ root ];
                # Plain data the configuration reads, so no file in it has to count
                # `../` to reach cartographa. `lan` and `dhcpLeases` are for the
                # network configuration's DHCP (./_tofunix/network/dhcp.nix).
                _module.args = {
                  inherit (import ../cartographa/_cartographa.nix)
                    noosphere
                    vars
                    lan
                    dhcpLeases
                    ;
                  products = import ./_products.nix;
                };
              };
            };
          cli = mkConfigCli ./_tofunix;
          # The home network, in its own state (./_tofunix/network/default.nix).
          networkCli = mkConfigCli ./_tofunix/network;
          # The hallway access point, in its own (./_tofunix/hallway/default.nix).
          hallwayCli = mkConfigCli ./_tofunix/hallway;

          # The state bucket's S3 keys are decrypted here, per run, into this
          # process only. They used to be exported by .envrc, which put them in
          # the environment of everything started from the repo shell -- editors,
          # language servers, build scripts and coding agents included.
          s3Credentials = ''
            root=$(git rev-parse --show-toplevel)
            secret="$root/vars/shared/tofunix-s3-secrets/tofunix-s3-secrets/value"
            AWS_ACCESS_KEY_ID=$(sops decrypt --input-type yaml --extract '["access_key_id"]' "$secret")
            AWS_SECRET_ACCESS_KEY=$(sops decrypt --input-type yaml --extract '["secret_access_key"]' "$secret")
            export AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY
          '';

          # The estate state's key provider (./_tofunix/patterns/encryption.nix), in
          # this process only. A missing or undecryptable var stops here,
          # before tofu runs. The key is generated once on master (HOM-98 key
          # PR); a missing var means this checkout is behind, not that a key
          # should be minted here.
          stateKeyEnv = ''
            key="$root/vars/shared/tofunix-state-key/tofunix-state-key/value"
            if [[ ! -f $key ]]; then
              echo "tofunix: the state key var is missing: $key" >&2
              echo "tofunix: update this checkout (git pull) — the key is on master. Never generate a second one." >&2
              echo "tofunix: see docs/manual.md, State encryption (HOM-98)." >&2
              exit 1
            fi
            if ! passphrase=$(sops decrypt --input-type yaml --extract '["passphrase"]' "$key") || [[ -z $passphrase ]]; then
              echo "tofunix: sops could not decrypt the state key: $key" >&2
              echo "tofunix: needs the owner's AGE-SECRET-KEY-PQ-1 identity in ~/.config/sops/age/keys.txt (docs/manual.md, MikroTik routers)" >&2
              exit 1
            fi
            # Through jq's environment, not its arguments, which `ps` shows.
            # Providers and provisioners inherit TF_ENCRYPTION too.
            TF_ENCRYPTION=$(PASSPHRASE=$passphrase jq -cn '{key_provider: {pbkdf2: {estate: {passphrase: env.PASSPHRASE}}}}')
            unset passphrase
            export TF_ENCRYPTION
          '';

          # `nix run .#tofunix.network -- <tofu arguments>`, and `.hallway`. Run
          # from the checkout root, like `tofunix`: the lock file and the relics
          # are found there.
          mkDeviceWrapper =
            name: deviceCli:
            pkgs.writeShellApplication {
              name = "tofunix-${name}";
              runtimeInputs = [
                pkgs.sops
                pkgs.git
                pkgs.jq
              ];
              text = ''
                ${s3Credentials}
                # The estate's .terraform records the estate's backend key; sharing
                # it would make each CLI see the other's backend as a change.
                export TF_DATA_DIR="$root/.terraform-${name}"
                # The state's key provider (./_tofunix/patterns/encrypted-state.nix), in
                # this process only. A missing var stops here, before tofu runs.
                key="$root/vars/shared/tofunix-network-state-key/tofunix-network-state-key/value"
                passphrase=$(sops decrypt --input-type yaml --extract '["passphrase"]' "$key")
                # Through jq's environment, not its arguments, which `ps` shows.
                TF_ENCRYPTION=$(PASSPHRASE=$passphrase jq -cn '{key_provider: {pbkdf2: {network: {passphrase: env.PASSPHRASE}}}}')
                unset passphrase
                export TF_ENCRYPTION
                exec ${lib.getExe' deviceCli "tofunix"} "$@"
              '';
            };

          # This is the same invocation used inside mkCliAio, without its
          # wrapper's state and lock-file symlinks or our S3 credential lookup.
          pinnedTofu = pkgs.opentofu.withPlugins (_: plugins);

          # `checks.<system>.tofunix-network`: the network configuration's DHCP
          # (./_tofunix/network/dhcp.nix) says what cartographa says, its
          # firewall holds the invariants in ./_tofunix/network/check-firewall.jq
          # (pinned rule order, no drop that can match LAN traffic, management
          # accept before any drop, masquerade-only NAT), and the whole
          # configuration validates against the pinned providers. Offline:
          # `validate` neither configures a provider nor reads a data source, so
          # it needs no router and no secret.
          networkCheck =
            let
              inherit (import ../cartographa/_cartographa.nix) lan dhcpLeases;
              expected = pkgs.writeText "network-dhcp-expected.json" (
                builtins.toJSON {
                  leases = lib.listToAttrs (
                    map (l: {
                      inherit (l) name;
                      value = {
                        address = l.ip;
                        mac_address = l.mac;
                        server = "\${routeros_ip_dhcp_server.lan.name}";
                      };
                    }) dhcpLeases
                  );
                  servers = [ "lan" ];
                  pool = {
                    name = "lan";
                    ranges = [ lan.dhcp.pool ];
                  };
                  network = {
                    address = lan.cidr;
                    inherit (lan) gateway domain;
                    dns_server = lan.resolvers;
                  };
                }
              );
            in
            pkgs.runCommand "tofunix-network-check"
              {
                nativeBuildInputs = [
                  pkgs.jq
                  pkgs.diffutils
                ];
              }
              ''
                json=${networkCli.tfjson}
                # Resources are lists of one-key objects; `add` merges them.
                jq -S '.resource | {
                  leases: (.routeros_ip_dhcp_server_lease // [] | add // {}
                    | map_values({address, mac_address, server})),
                  servers: (.routeros_ip_dhcp_server // [] | add // {} | keys),
                  pool: (.routeros_ip_pool | add | .lan | {name, ranges}),
                  network: (.routeros_ip_dhcp_server_network | add | .lan
                    | {address, gateway, domain, dns_server})
                }' "$json" > found.json
                jq -S . ${expected} > expected.json
                if ! diff -u expected.json found.json; then
                  echo "tofunix-network: the router's DHCP disagrees with cartographa (- cartographa, + generated)" >&2
                  exit 1
                fi
                # The switch is a plain boolean, never a reference or unset.
                jq -e '.resource.routeros_ip_dhcp_server | add | .lan.disabled | type == "boolean"' "$json" > /dev/null \
                  || { echo "tofunix-network: routeros_ip_dhcp_server.lan.disabled is not a boolean" >&2; exit 1; }

                # The firewall's invariants: one line per violation.
                jq -r -f ${./_tofunix/network/check-firewall.jq} "$json" > firewall-errors
                if [[ -s firewall-errors ]]; then
                  sed 's/^/tofunix-network: /' firewall-errors >&2
                  exit 1
                fi

                # The LAN address, ether1's DHCP client and the DHCP server:
                # which may be on together.
                jq -r --arg gateway ${lib.escapeShellArg "${lan.gateway}/${lib.last (lib.splitString "/" lan.cidr)}"} \
                  -f ${./_tofunix/network/check-lan.jq} "$json" > lan-errors
                if [[ -s lan-errors ]]; then
                  sed 's/^/tofunix-network: /' lan-errors >&2
                  exit 1
                fi

                # The PPPoE client, its login and its VLAN.
                jq -r -f ${./_tofunix/network/check-wan.jq} "$json" > wan-errors
                if [[ -s wan-errors ]]; then
                  sed 's/^/tofunix-network: /' wan-errors >&2
                  exit 1
                fi

                # The Wi-Fi name and passphrase stay out of this public
                # repository, on every radio.
                jq -e '.resource.routeros_wifi | add | length > 0 and all(.[];
                    (.disabled | type == "boolean")
                    and all(.configuration.ssid, .security.passphrase;
                      test("^\\$\\{data\\.sops_file\\.[^}]+\\}$")))' "$json" > /dev/null \
                  || { echo "tofunix-network: a radio's ssid or passphrase is not read from the var, or disabled is not a boolean" >&2; exit 1; }

                # Validation needs neither the backend nor the state key.
                mkdir work
                jq 'del(.terraform.backend, .terraform.encryption)' "$json" > work/main.tf.json
                export HOME=$PWD TMPDIR=$PWD
                ${lib.getExe pinnedTofu} -chdir=work init -backend=false -get=false -input=false -no-color
                ${lib.getExe pinnedTofu} -chdir=work validate -no-color
                cp found.json $out
              '';

          # `checks.<system>.tofunix-hallway`: the repeater's invariants
          # (./_tofunix/hallway/check.jq), and `validate`, offline as above.
          hallwayCheck =
            let
              inherit (import ../cartographa/_cartographa.nix) lan;
              address = "${lan.accessPoints.hallway}/${lib.last (lib.splitString "/" lan.cidr)}";
            in
            pkgs.runCommand "tofunix-hallway-check" { nativeBuildInputs = [ pkgs.jq ]; } ''
              json=${hallwayCli.tfjson}
              jq -r --arg address ${lib.escapeShellArg address} \
                -f ${./_tofunix/hallway/check.jq} "$json" > errors
              if [[ -s errors ]]; then
                sed 's/^/tofunix-hallway: /' errors >&2
                exit 1
              fi
              mkdir work
              jq 'del(.terraform.backend, .terraform.encryption)' "$json" > work/main.tf.json
              export HOME=$PWD TMPDIR=$PWD
              ${lib.getExe pinnedTofu} -chdir=work init -backend=false -get=false -input=false -no-color
              ${lib.getExe pinnedTofu} -chdir=work validate -no-color
              touch $out
            '';
          offlineCli = pkgs.writeShellApplication {
            name = "tofunix-offline";
            runtimeInputs = [
              pkgs.coreutils
              pkgs.diffutils
              pkgs.jq
            ];
            text = ''
              if [[ $# != 2 || ( $1 != lock && $1 != verify ) ]]; then
                echo "usage: tofunix-offline {lock|verify} LOCK_FILE" >&2
                exit 2
              fi

              scratch=$(mktemp -d)
              trap 'rm -rf -- "$scratch"' EXIT
              jq 'del(.terraform.backend, .terraform.encryption)' ${cli.tfjson} > "$scratch/main.tf.json"
              generated="$scratch/.terraform.lock.hcl"

              run_tofu() {
                env -i HOME="$scratch" TMPDIR="$scratch" PATH=${lib.makeBinPath [ pkgs.coreutils ]} \
                  ${lib.getExe pinnedTofu} -chdir="$scratch" "$@"
              }

              # Start without a lock so init records only hashes from the
              # packaged plugins, even for an unchanged version.
              run_tofu init -backend=false -get=false -input=false -no-color
              if [[ $1 == verify ]]; then
                diff -u -- "$2" "$generated"
              fi
              run_tofu init -backend=false -get=false -input=false -no-color -lockfile=readonly
              run_tofu validate -no-color

              if [[ $1 == lock ]] && ! cmp -s -- "$generated" "$2"; then
                install -m 0644 -T -- "$generated" "$2"
              fi
            '';
          };

          # A `lib.mkForce` finalJson elsewhere would silently drop the
          # encryption block; assert both configs still carry the expected one.
          encryptionCheck = pkgs.runCommand "tofunix-encryption-check" { nativeBuildInputs = [ pkgs.jq ]; } ''
            estate=${cli.tfjson}
            network=${networkCli.tfjson}
            jq -e '.terraform.encryption.state
              | .method == "method.aes_gcm.estate" and .enforced == false
                and .fallback.method == "method.unencrypted.migrate"' "$estate" > /dev/null \
              || { echo "tofunix-encryption: estate state is not migrate" >&2; exit 1; }
            jq -e '.terraform.encryption.plan.enforced == true
              and (.terraform.encryption.method.unencrypted.migrate | type == "object")' "$estate" > /dev/null \
              || { echo "tofunix-encryption: estate plan/unencrypted method wrong" >&2; exit 1; }
            jq -e '.terraform.encryption.state
              | .method == "method.aes_gcm.network" and .enforced == true
                and (has("fallback") | not)' "$network" > /dev/null \
              || { echo "tofunix-encryption: network state is not enforced" >&2; exit 1; }
            jq -e '.terraform.encryption.method | has("unencrypted") | not' "$network" > /dev/null \
              || { echo "tofunix-encryption: network has an unencrypted method" >&2; exit 1; }
            echo ok > $out
          '';

          withYarrForward = pkgs.writeShellApplication {
            name = "with-yarr-forward";
            runtimeInputs = [
              pkgs.coreutils
              pkgs.gnugrep
              pkgs.kubectl
            ];
            text = ''
              logs=$(mktemp -d)
              apps=(${
                lib.concatStringsSep " " (
                  lib.mapAttrsToList (app: port: "${app}:${toString port}") (import ./_yarr-endpoints.nix)
                )
              })
              pids=()
              cleanup() {
                if (( ''${#pids[@]} )); then
                  kill "''${pids[@]}" 2>/dev/null || true
                  wait "''${pids[@]}" 2>/dev/null || true
                fi
                rm -rf -- "$logs"
              }
              trap cleanup EXIT
              trap 'exit 130' INT
              trap 'exit 143' TERM

              for endpoint in "''${apps[@]}"; do
                app=''${endpoint%:*}
                port=''${endpoint#*:}
                # The state key rides in TF_ENCRYPTION for tofu, not kubectl.
                env -u TF_ENCRYPTION kubectl --context default -n yarr port-forward --address 127.0.0.1 \
                  --pod-running-timeout=10s "svc/$app" "$port:80" > "$logs/$app" 2>&1 &
                pids+=("$!")
              done

              # Wait for each kubectl to bind its own socket. Probing the port
              # alone could mistake an unrelated listener for a ready forward.
              deadline=$((SECONDS + 12))
              for i in "''${!apps[@]}"; do
                app=''${apps[i]%:*}
                port=''${apps[i]#*:}
                log="$logs/$app"
                until [[ -f $log ]] && grep -qF "Forwarding from 127.0.0.1:$port ->" "$log"; do
                  if ! kill -0 "''${pids[i]}" 2>/dev/null || (( SECONDS >= deadline )); then
                    echo "tofunix: could not forward yarr/$app to 127.0.0.1:$port" >&2
                    if [[ -f $log ]]; then cat "$log" >&2; fi
                    exit 1
                  fi
                  sleep 0.1
                done
              done

              # Use Seerr's effective key from the running pod. Capture it only
              # in this process and pass it to the provider via its env var.
              SEERR_API_KEY=$(env -u TF_ENCRYPTION kubectl --context default -n yarr --request-timeout=10s \
                exec sts/seerr -- /usr/local/bin/node -e '
                  try {
                    const key = process.env.API_KEY || JSON.parse(
                      require("node:fs").readFileSync("/app/config/settings.json", "utf8")
                    ).main.apiKey;
                    if (typeof key !== "string" || !key) throw new Error();
                    process.stdout.write(key);
                  } catch {
                    console.error("tofunix: could not read the Seerr API key");
                    process.exitCode = 1;
                  }
                ')
              export SEERR_API_KEY

              "$@"
            '';
          };
        in
        (pkgs.writeShellApplication {
          name = "tofunix";
          runtimeInputs = [
            pkgs.sops
            pkgs.git
            pkgs.jq
          ];
          text = ''
            ${s3Credentials}
            ${stateKeyEnv}
            case "''${1:-}" in
              plan|apply|destroy|refresh|import)
                exec ${lib.getExe withYarrForward} ${lib.getExe' cli "tofunix"} "$@"
                ;;
            esac
            exec ${lib.getExe' cli "tofunix"} "$@"
          '';
        })
        # mkCliAio attaches these with `//`; keeps `nix build .#tofunix.tfjson`.
        // {
          inherit (cli) module tfjson gitlab;
          inherit encryptionCheck;
          yarrForward = withYarrForward;
          network = mkDeviceWrapper "network" networkCli // {
            inherit (networkCli) tfjson;
            check = networkCheck;
          };
          hallway = mkDeviceWrapper "hallway" hallwayCli // {
            inherit (hallwayCli) tfjson;
            check = hallwayCheck;
          };
          offline = offlineCli // {
            # The exact fixed-output input used by mkOpentofuProvider; expose it
            # so a fake-hash build can target just the provider being updated.
            sources = providerSpecs;
          };
        };
    };
}
