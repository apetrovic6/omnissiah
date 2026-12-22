# The `tofunix` CLI: OpenTofu with its providers, bound to the configuration
# in ./_tofunix. `nix build .#tofunix.tfjson` is the generated configuration.
{ inputs, ... }: {
  perSystem =
    {
      pkgs,
      lib,
      ...
    }:
    {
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
            "pocket-id/pocketid" = {
              version = "2.6.0";
              hash = "sha256-bjv5DWh5KUACZY1xFNALx4WU7SreZ/eOwnEXaZQU534=";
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
            # MikroTik RouterOS, used only by the network configuration
            # (./_tofunix/network). Every configuration requires every pinned
            # provider, so the two share one lock file.
            "terraform-routeros/routeros" = {
              version = "1.99.1";
              hash = "sha256-JH34oqdFSq1l7fdBlITOuILzCipFPrmae2Mk56aDG1Q=";
            };
          };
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
            ];

          mkConfigCli =
            root:
            tofu.mkCliAio {
              inherit plugins;
              moduleConfig = {
                imports = [ root ];
                # Plain data the configuration reads, so no file in it has to count
                # `../` to reach cartographa.
                _module.args = {
                  inherit (import ../cartographa/_cartographa.nix) noosphere vars;
                  products = import ./_products.nix;
                };
              };
            };
          cli = mkConfigCli ./_tofunix;
          # The home network, in its own state (./_tofunix/network/default.nix).
          networkCli = mkConfigCli ./_tofunix/network;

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

          # `nix run .#tofunix.network -- <tofu arguments>`. Run from the checkout
          # root, like `tofunix`: the lock file and the relics are found there.
          networkWrapper = pkgs.writeShellApplication {
            name = "tofunix-network";
            runtimeInputs = [
              pkgs.sops
              pkgs.git
              pkgs.jq
            ];
            text = ''
              ${s3Credentials}
              # The estate's .terraform records the estate's backend key; sharing
              # it would make each CLI see the other's backend as a change.
              export TF_DATA_DIR="$root/.terraform-network"
              # The state's key provider (./_tofunix/network/default.nix), in
              # this process only. A missing var stops here, before tofu runs.
              key="$root/vars/shared/tofunix-network-state-key/tofunix-network-state-key/value"
              passphrase=$(sops decrypt --input-type yaml --extract '["passphrase"]' "$key")
              # Through jq's environment, not its arguments, which `ps` shows.
              TF_ENCRYPTION=$(PASSPHRASE=$passphrase jq -cn '{key_provider: {pbkdf2: {network: {passphrase: env.PASSPHRASE}}}}')
              unset passphrase
              export TF_ENCRYPTION
              exec ${lib.getExe' networkCli "tofunix"} "$@"
            '';
          };

          # This is the same invocation used inside mkCliAio, without its
          # wrapper's state and lock-file symlinks or our S3 credential lookup.
          pinnedTofu = pkgs.opentofu.withPlugins (_: plugins);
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
              jq 'del(.terraform.backend)' ${cli.tfjson} > "$scratch/main.tf.json"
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
                kubectl --context default -n yarr port-forward --address 127.0.0.1 \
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
              SEERR_API_KEY=$(kubectl --context default -n yarr --request-timeout=10s \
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
          ];
          text = ''
            ${s3Credentials}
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
          yarrForward = withYarrForward;
          network = networkWrapper // {
            inherit (networkCli) tfjson;
          };
          offline = offlineCli // {
            # The exact fixed-output input used by mkOpentofuProvider; expose it
            # so a fake-hash build can target just the provider being updated.
            sources = providerSpecs;
          };
        };
    };
}
