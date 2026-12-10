# Keep legacy and VictoriaMetrics delivery identical through the cutover.
{
  lib,
  vars,
  credentialsFile,
}:
let
  # The lab domain routes through CoreDNS to Caddy/ntfy on cerberus, not the
  # cluster's own ingress. JSON publishing POSTs to the root, not /<topic>.
  labDomain = lib.removeSuffix "\n" (builtins.readFile (vars.shared "caddy-env" "domain"));
  # A colon in the title can turn the rendered value into a JSON object; ntfy
  # rejects it. A resolved notification uses a suffix instead.
  title = lib.trim ''
    {{ .CommonLabels.alertname }}{{ if ne .Status "firing" }} resolved{{ end }}
  '';
  message = lib.trim ''
    {{- range .Alerts }}
    {{ .Labels.severity }} - {{ .Labels.alertname }}
    {{- if .Labels.garage_cluster }}
      garage cluster: {{ .Labels.garage_cluster }}
    {{- end }}
    {{- if .Labels.host }}
      host: {{ .Labels.host }}
    {{- end }}
    {{- if .Labels.namespace }}
      namespace: {{ .Labels.namespace }}
    {{- end }}
    {{- if .Labels.pod }}
      pod: {{ .Labels.pod }}
    {{- end }}
    {{- if .Labels.node }}
      node: {{ .Labels.node }}
    {{- end }}
    {{- if .Annotations.summary }}
      {{ .Annotations.summary }}
    {{- end }}
    {{- if .Annotations.description }}
      {{ .Annotations.description }}
    {{- end }}
    {{- if .GeneratorURL }}
      {{ .GeneratorURL }}
    {{- end }}
    {{- end }}
  '';
in
name: priority: tags: {
  inherit name;
  webhook_configs = [
    {
      url = "https://ntfy.${labDomain}/";
      send_resolved = true;
      max_alerts = 8; # ntfy defaults to a 4 KiB message limit.
      http_config.authorization = {
        type = "Bearer";
        credentials_file = credentialsFile;
      };
      payload = {
        topic = "homelab-alerts";
        # Do not template the typed fields: ntfy needs a number and an array.
        inherit
          title
          message
          priority
          tags
          ;
      };
    }
  ];
}
