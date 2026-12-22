# Monitor the embedded certificate the owner actually uses, not the backing
# TLS file or recent API requests. docs/manual.md "Etcd restore path and break-glass".
{
  flake.nixosModules.rke2-breakglass-check =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      name = "rke2-breakglass-check";
      textfileDir = config.services.imperium.nodeExporter.textfileDirectory;
      check = pkgs.writeShellApplication {
        inherit name;
        runtimeInputs = [
          pkgs.coreutils
          pkgs.openssl
          pkgs.yq-go
        ];
        text = ''
          # A YAML parser can include input text in errors. Only expose a fixed
          # diagnostic, never any of the kubeconfig (even on malformed input).
          if ! not_after=$({
            yq -er '.users[] | select(.name == "default") | .user."client-certificate-data"' "$RKE2_KUBECONFIG" \
              | base64 --decode \
              | openssl x509 -noout -enddate -dateopt iso_8601
          } 2>/dev/null); then
            echo 'Cannot read the embedded RKE2 admin certificate; keeping the last successful metrics.' >&2
            exit 1
          fi
          expiry=$(date -u -d "''${not_after#notAfter=}" +%s)
          checked=$(date -u +%s)
          tmp=$(mktemp -- "$RKE2_BREAKGLASS_METRICS_FILE.XXXXXX")
          trap 'rm -f -- "$tmp"' EXIT
          printf 'rke2_admin_kubeconfig_expiry_timestamp_seconds %s\nrke2_admin_kubeconfig_check_timestamp_seconds %s\n' \
            "$expiry" "$checked" > "$tmp"
          chmod 0644 "$tmp"
          mv -fT -- "$tmp" "$RKE2_BREAKGLASS_METRICS_FILE"
        '';
      };
    in
    {
      systemd.services.${name} = {
        description = "Check expiry of the RKE2 break-glass kubeconfig";
        after = [ "rke2-server.service" ];
        environment = {
          RKE2_KUBECONFIG = "/etc/rancher/rke2/rke2.yaml";
          RKE2_BREAKGLASS_METRICS_FILE = "${textfileDir}/rke2-breakglass.prom";
        };
        serviceConfig = {
          Type = "oneshot";
          ExecStart = lib.getExe check;
          NoNewPrivileges = true;
          PrivateNetwork = true;
          ProtectHome = true;
          ProtectSystem = "strict";
          ReadWritePaths = [ textfileDir ];
        };
      };

      systemd.timers.${name} = {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnBootSec = "5min";
          OnCalendar = "hourly";
          Persistent = true;
        };
      };
    };
}
