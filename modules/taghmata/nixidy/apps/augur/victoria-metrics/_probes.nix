# Site probes (HOM-72): does every site answer over HTTPS, and when does its
# certificate expire. docs/manual.md "Site probe alerts (HOM-72)".
#
# One small blackbox exporter and three VMProbes that VMAgent scrapes through it:
#
#   site-lan     every host of every Ingress in this env, through the LAN's
#                Traefik. Derived, so a new Ingress is probed without a list.
#   site-public  the sites that the VPS serves to the internet, at the VPS's
#                own address: in-cluster DNS answers with LAN addresses.
#   site-cerberus  the sites that cerberus's Caddy serves, over the LAN. By hand
#                with a check: evaluating cerberus here would slow every render.
#
# All carry a `site` label (the host name); the alerts are `vm-site-probes` in
# _custom-rules.nix. Pure functions, so modules/manufactorum/checks.nix reads
# `excluded` and the site lists too.
{ lib }:
let
  name = "blackbox-exporter";
  port = 9115;

  lanJob = "site-lan";
  publicJob = "site-public";
  cerberusJob = "site-cerberus";

  # Ingress hosts that are not probed, each with the reason. An entry whose
  # Ingress is gone fails the render.
  excluded = {
    "logs-ingest.noosphere.uk" =
      "takes only POST from the shipping machines; Traefik answers 418 to everything else, so a GET says nothing about it";
  };

  # Hosts to ask for another path than the derived one (see lanSites).
  paths = {
    # A WebSocket server: a plain GET of / gets no answer, so Traefik says 502.
    "figcraft.noosphere.uk" = "/healthz";
  };

  # What the VPS (cypramundi) serves to the internet. Pangolin keeps its public
  # resources in its own database, not in this repo, so this is a list by hand.
  # On 2027-01-01 every Ingress host and every cerberus vhost was tried against
  # the VPS address: only these two answered with a page. Add a host here when
  # a public Pangolin resource is made for it.
  publicSites = {
    # Pangolin's own dashboard; newt and the VPN clients connect through it.
    "ugalabugala.org" = "/";
    # Synapse, on the VPS itself (machines/cypramundi/configuration.nix).
    "matrix.ugalabugala.org" = "/_matrix/client/versions";
  };

  # cerberus's Caddy vhosts under the lab domain, by subdomain, with the path to
  # ask for: one that the service itself answers without a login, where it has
  # one. checks.homelab-dashboard-coverage fails for a vhost that is neither
  # here nor in cerberusUnprobed.
  cerberusSites = {
    audiobookshelf = "/healthcheck";
    forge = "/api/healthz";
    ha = "/";
    immich = "/api/server/ping";
    nopresh = "/";
    # Its own outage can't reach the phone: the alerts go through it.
    ntfy = "/v1/health";
    plex = "/identity";
    proxmox = "/";
    syn = "/";
    vaultwarden = "/alive";
  };
  cerberusUnprobed = [
    # Old names of apps that site-lan probes in the cluster.
    "dav"
    "kaneo"
    "memos"
    "pilot"
    "tautulli"
  ];

  # [ { host, paths } ] of Ingress objects, typed or rendered by a chart.
  # A wildcard host can't be probed; the garage ones share their certificate
  # with the plain host next to them.
  rulesOf =
    ingresses:
    lib.concatMap (
      ingress:
      map (rule: {
        inherit (rule) host;
        paths = map (p: if (p.path or null) == null then "/" else p.path) rule.http.paths;
      }) (lib.filter (r: (r.host or null) != null && !lib.hasPrefix "*" r.host) ingress.spec.rules)
    ) ingresses;

  # Ingresses -> { <host> = <url>; }, one per host. The path is "/" when some
  # Ingress routes it, else the first path: vmui, vmalert and the logs UI have
  # no "/", and Traefik's 404 there would look like a dead site.
  lanSites =
    ingresses:
    let
      byHost = lib.groupBy (r: r.host) (rulesOf ingresses);
      stale = lib.filter (host: !(byHost ? ${host})) (lib.attrNames (excluded // paths));
      urlOf =
        host: rules:
        let
          routed = lib.concatMap (r: r.paths) rules;
          derived = if lib.elem "/" routed then "/" else lib.head routed;
        in
        "https://${host}${paths.${host} or derived}";
    in
    assert lib.assertMsg (stale == [ ])
      "_probes.nix: hosts in `excluded` or `paths` without an Ingress: ${lib.concatStringsSep ", " stale}; remove them";
    lib.mapAttrs urlOf (removeAttrs byHost (lib.attrNames excluded));

  config = {
    modules.site = {
      prober = "http";
      # Under the 10s scrape timeout, so a hanging site is a failed probe and
      # not a missing one.
      timeout = "8s";
      http = {
        preferred_ip_protocol = "ip4";
        ip_protocol_fallback = false;
        # A redirect to the login page is a healthy answer, and following it
        # would test Pocket ID instead of the site.
        follow_redirects = false;
        fail_if_not_ssl = true;
        # 401 and 403: the site is up and wants a login (couchdb, Garage S3).
        valid_status_codes =
          lib.range 200 299
          ++ lib.range 300 399
          ++ [
            401
            403
          ];
      };
    };
  };
  configJSON = builtins.toJSON config;
in
{
  inherit
    lanJob
    publicJob
    cerberusJob
    excluded
    publicSites
    cerberusSites
    cerberusUnprobed
    lanSites
    ;

  resources =
    {
      namespace,
      partOfLabels,
      # Ingresses of every application of the env.
      ingresses,
      # Public address of the VPS.
      vpsIP,
      # Domain of cerberusSites.
      labDomain,
    }:
    let
      labels = partOfLabels // {
        "app.kubernetes.io/name" = name;
        "app.kubernetes.io/component" = "site-probes";
      };
      probe = jobName: staticConfig: {
        metadata = {
          inherit namespace;
          labels = partOfLabels;
        };
        spec = {
          inherit jobName;
          module = "site";
          interval = "30s";
          scrapeTimeout = "10s";
          vmProberSpec.url = "${name}.${namespace}.svc.cluster.local:${toString port}";
          targets = { inherit staticConfig; };
        };
      };
      # `site` = the host name in the target URL.
      siteLabel = {
        sourceLabels = [ "__param_target" ];
        regex = "https://([^/]+)/.*";
        targetLabel = "site";
        replacement = "$1";
      };
    in
    {
      # JSON is YAML, which the exporter reads.
      configMaps.${name} = {
        metadata = { inherit namespace labels; };
        data."blackbox.yml" = configJSON;
      };

      services.${name} = {
        metadata = { inherit namespace labels; };
        spec = {
          selector."app.kubernetes.io/name" = name;
          ports = [
            {
              name = "http";
              inherit port;
              targetPort = "http";
              protocol = "TCP";
            }
          ];
        };
      };

      # The exporter fetches any URL it is asked to, so only VMAgent may ask.
      networkPolicies.${name} = {
        metadata = { inherit namespace labels; };
        spec = {
          podSelector.matchLabels."app.kubernetes.io/name" = name;
          policyTypes = [ "Ingress" ];
          ingress = [
            {
              ports = [
                {
                  protocol = "TCP";
                  inherit port;
                }
              ];
              from = [
                {
                  podSelector.matchLabels = {
                    "app.kubernetes.io/name" = "vmagent";
                    "app.kubernetes.io/instance" = "victoria-metrics";
                  };
                }
              ];
            }
          ];
        };
      };

      deployments.${name} = {
        metadata = { inherit namespace labels; };
        spec = {
          replicas = 1;
          selector.matchLabels."app.kubernetes.io/name" = name;
          template = {
            metadata = {
              inherit labels;
              # Restart on a config change; the exporter doesn't watch the file.
              annotations."checksum/config" = builtins.hashString "sha256" configJSON;
            };
            spec = {
              # HOM-77: platform (Never), like the rest of the alerting path.
              priorityClassName = "platform";
              # It never talks to the Kubernetes API.
              automountServiceAccountToken = false;
              # Our names have fewer than 5 dots, so each lookup would first try
              # every cluster search domain.
              dnsConfig.options = [
                {
                  name = "ndots";
                  value = "1";
                }
              ];
              securityContext = {
                runAsNonRoot = true;
                runAsUser = 65534;
                runAsGroup = 65534;
                seccompProfile.type = "RuntimeDefault";
              };
              containers = [
                {
                  inherit name;
                  image = "quay.io/prometheus/blackbox-exporter:v0.30.0@sha256:d3ba6493692667093eba46635d7ab4ea31bc462825572990faac0bb824bdbd95";
                  imagePullPolicy = "IfNotPresent";
                  args = [ "--config.file=/config/blackbox.yml" ];
                  ports = [
                    {
                      name = "http";
                      containerPort = port;
                      protocol = "TCP";
                    }
                  ];
                  livenessProbe = {
                    httpGet = {
                      path = "/-/healthy";
                      port = "http";
                    };
                    periodSeconds = 15;
                    timeoutSeconds = 2;
                  };
                  readinessProbe = {
                    httpGet = {
                      path = "/-/healthy";
                      port = "http";
                    };
                    periodSeconds = 10;
                    timeoutSeconds = 2;
                  };
                  securityContext = {
                    allowPrivilegeEscalation = false;
                    readOnlyRootFilesystem = true;
                    capabilities.drop = [ "ALL" ];
                  };
                  resources = {
                    requests = {
                      cpu = "10m";
                      memory = "32Mi";
                    };
                    limits = {
                      cpu = "200m";
                      memory = "96Mi";
                    };
                  };
                  volumeMounts = [
                    {
                      name = "config";
                      mountPath = "/config";
                      readOnly = true;
                    }
                  ];
                }
              ];
              volumes = [
                {
                  name = "config";
                  configMap.name = name;
                }
              ];
            };
          };
        };
      };

      vmProbes = {
        ${lanJob} = probe lanJob {
          targets = lib.attrValues (lanSites ingresses);
          relabelingConfigs = [ siteLabel ];
        };

        ${cerberusJob} = probe cerberusJob {
          targets = lib.mapAttrsToList (sub: path: "https://${sub}.${labDomain}${path}") cerberusSites;
          relabelingConfigs = [ siteLabel ];
        };

        # The target is the VPS's address; `hostname` makes the exporter use the
        # site's name for the Host header and for TLS.
        ${publicJob} = probe publicJob {
          targets = lib.mapAttrsToList (host: path: "https://${host}${path}") publicSites;
          relabelingConfigs = [
            siteLabel
            {
              sourceLabels = [ "site" ];
              targetLabel = "__param_hostname";
            }
            {
              sourceLabels = [ "__param_target" ];
              regex = "https://[^/]+(/.*)";
              targetLabel = "__param_target";
              replacement = "https://${vpsIP}$1";
            }
          ];
        };
      };
    };
}
