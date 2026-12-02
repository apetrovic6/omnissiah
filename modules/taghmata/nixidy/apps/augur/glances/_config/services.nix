# The "Services" page: one section per category, each with the cluster's apps
# (glance-k8s, from Ingress annotations) followed by the services outside the
# cluster (`serviceTiles` from ../default.nix: the machines'
# `imperium.dashboard`, ../_devices.nix and the `outside` Ingresses).
#
# To rearrange: reorder `categories`. A category with `cluster = false` has no
# cluster apps and shows only its outside tiles.
{
  lib,
  serviceTiles ? { },
  ...
}:
let
  cache = "1m";

  # Every category, in page order. `id` is the Ingress `category` annotation
  # and the dashboard entries' `category`.
  categories = [
    {
      id = "gitops";
      title = "GitOps";
    }
    {
      id = "storage";
      title = "Storage";
      hideable = true;
    }
    {
      id = "monitoring";
      title = "Monitoring";
    }
    {
      id = "yarr";
      title = "Yarr";
    }
    {
      id = "media";
      title = "Media";
      cluster = false;
    }
    {
      id = "security";
      title = "Security";
    }
    {
      id = "search";
      title = "Search";
    }
    {
      id = "productivity";
      title = "Productivity";
    }
    {
      id = "home";
      title = "Home";
      cluster = false;
    }
    {
      id = "utils";
      title = "Utils";
    }
    {
      id = "dev";
      title = "Dev";
    }
    {
      id = "infra";
      title = "Infra";
      cluster = false;
    }
  ];

  # A tile whose category is not listed above would silently never render.
  unknown = lib.subtractLists (map (c: c.id) categories) (lib.attrNames serviceTiles);

  # The cluster apps of one category. Only Storage honours `glance/hide`, as
  # it always has.
  clusterWidget = c: {
    type = "extension";
    inherit (c) title;
    url = "http://glance-k8s/extension/apps";
    allow-potentially-dangerous-html = true;
    inherit cache;

    parameters.show-if =
      if c.hideable or false then
        ''
          namespace != "kube-system" and
          "glance/name" in annotations and
          annotations["glance/hide"] != "true" and
          ("category" in annotations && annotations["category"] == "${c.id}")
        ''
      else
        ''
          namespace != "kube-system" and
          "glance/name" in annotations and
           ("category" in annotations && annotations["category"] == "${c.id}")
        '';
  };

  # The outside services of one category, drawn with glance-k8s's own markup
  # (internal/extension/templates/widgets/apps.html, which reuses Glance's
  # docker-containers classes), so they look like the cluster tiles above them.
  #
  # Status is probed from the template, one site after another, with Glance's
  # fixed 5 s client timeout. Up means: a 2xx, or one of `alt`. Glance's
  # in-template requests cannot skip JSON validation, so a 2xx with a non-JSON
  # body comes back as the error "invalid response JSON" (which Glance only
  # produces for a 2xx, internal/glance/widget-custom-api.go); that counts as
  # up too. A non-JSON non-2xx comes back as an error "<code> <text>", hence
  # the findMatch for `alt`.
  tileTemplate = ''
    <ul class="dynamic-columns list-gap-20 list-with-separator">
    {{- range $s := index .Options "sites" }}
      {{- $req := newRequest $s.check }}
      {{- if $s.acceptjson }}{{ $req = withHeader "Accept" "application/json" $req }}{{ end }}
      {{- if $s.insecure }}{{ $req = withAllowInsecure true $req }}{{ end }}
      {{- $r := getResponse $req }}
      {{- $code := $r.Response.StatusCode }}
      {{- $status := $r.Response.Status }}
      {{- $up := or (and (ge $code 200) (lt $code 300)) (eq $status "invalid response JSON") }}
      {{- range $a := $s.alt }}{{ if eq $code $a }}{{ $up = true }}{{ end }}{{ if findMatch (printf "^%v " $a) $status }}{{ $up = true }}{{ end }}{{ end }}
      <li class="docker-container flex items-center gap-15">
        <div class="shrink-0" data-popover-type="html" data-popover-position="above" data-popover-offset="0.25" data-popover-margin="0.1rem" data-popover-max-width="400px">
          <img class="docker-container-icon{{ if $s.flat }} flat-icon{{ end }}" src="{{ $s.icon }}" alt="" loading="lazy">
          <div data-popover-html>
            <div class="color-highlight">{{ $s.host }}</div>
            <div class="text-truncate">{{ $s.check }}</div>
            <div>{{ if eq $status "invalid response JSON" }}2xx (not JSON){{ else }}{{ $status }}{{ end }}</div>
          </div>
        </div>
        <div class="min-width-0 grow">
          <a class="color-highlight size-title-dynamic block text-truncate" href="{{ $s.url }}" target="_blank" rel="noreferrer">{{ $s.name }}</a>
          {{- if $s.description }}
          <div class="text-truncate">{{ $s.description }}</div>
          {{- end }}
        </div>
        <div class="margin-left-auto shrink-0" data-popover-type="text" data-popover-position="above" data-popover-text="{{ if $up }}Up{{ else }}Down{{ end }}">
          {{- if $up }}
          <svg class="docker-container-status-icon color-positive" xmlns="http://www.w3.org/2000/svg" fill="currentColor" viewBox="0 0 20 20" aria-hidden="true"><path fill-rule="evenodd" d="M10 18a8 8 0 1 0 0-16 8 8 0 0 0 0 16Zm3.857-9.809a.75.75 0 0 0-1.214-.882l-3.483 4.79-1.88-1.88a.75.75 0 1 0-1.06 1.061l2.5 2.5a.75.75 0 0 0 1.137-.089l4-5.5Z" clip-rule="evenodd" /></svg>
          {{- else }}
          <svg class="docker-container-status-icon color-negative" xmlns="http://www.w3.org/2000/svg" fill="currentColor" viewBox="0 0 20 20" aria-hidden="true"><path fill-rule="evenodd" d="M8.485 2.495c.673-1.167 2.357-1.167 3.03 0l6.28 10.875c.673 1.167-.17 2.625-1.516 2.625H3.72c-1.347 0-2.189-1.458-1.515-2.625L8.485 2.495ZM10 5a.75.75 0 0 1 .75.75v3.5a.75.75 0 0 1-1.5 0v-3.5A.75.75 0 0 1 10 5Zm0 9a1 1 0 1 0 0-2 1 1 0 0 0 0 2Z" clip-rule="evenodd" /></svg>
          {{- end }}
        </div>
      </li>
    {{- end }}
    </ul>
  '';

  # Under a cluster widget the header is hidden, so the section reads as one
  # list; a category without cluster apps keeps its title.
  tileWidget =
    c:
    {
      type = "custom-api";
      inherit (c) title;
      inherit cache;
      options.sites = serviceTiles.${c.id};
      template = tileTemplate;
    }
    // lib.optionalAttrs (c.cluster or true) { hide-header = true; };

  categoryWidgets = lib.concatMap (
    c:
    lib.optional (c.cluster or true) (clusterWidget c)
    ++ lib.optional (serviceTiles ? ${c.id}) (tileWidget c)
  ) categories;

  nodes = {
    type = "extension";
    title = "Nodes";
    url = "http://glance-k8s/extension/nodes";
    allow-potentially-dangerous-html = true;
    inherit cache;
  };

  mkLink = site: separator: lib.join "" (lib.splitString separator (lib.toLower site));

  k8s = [
    {
      title = "Nixidy";
      url = "https://nixidy.dev/";
      icon = "https://nixidy.dev/logo.svg";
    }

    {
      title = "Artifact Hub";
      url = "https://artifacthub.io/";
      icon = "di:artifacthub";
    }

    {
      title = "Operator Hub";
      url = "https://operatorhub.io/";
      icon = "di:artifacthub";
    }
  ];
in
assert lib.assertMsg (unknown == [ ])
  "glance services.nix: dashboard entries with unknown categories: ${lib.concatStringsSep ", " unknown} (add them to `categories`)";
{
  services = [
    {
      name = "Services";
      width = "slim";
      center-vertically = true;
      columns = [
        {
          width = "slim";
          size = "full";
          widgets = [
            nodes
          ]
          ++ categoryWidgets
          ++ [
            {
              type = "bookmarks";
              groups = [
                {
                  hide-arrow = true;
                  title = "K8s";
                  links = k8s;
                }

                {
                  hide-arrow = true;
                  title = "Docs";
                  links = [
                    {
                      title = "CloudNative PG";
                      url = "https://cloudnative-pg.io/docs/";
                      icon = "sh:postgresql";
                    }

                    {
                      title = "CloudNative PG Examples";
                      url = "https://github.com/cloudnative-pg/cloudnative-pg/tree/main/docs/src/samples";
                      icon = "sh:postgresql";
                    }
                    {
                      title = "Barman Cloud Plugin";
                      url = "https://cloudnative-pg.io/plugin-barman-cloud/docs/usage/";
                      icon = "sh:postgresql";
                    }

                    {
                      title = "Argo CD";
                      url = "https://argo-cd.readthedocs.io/en/stable/";
                      icon = "di:argo-cd";
                    }

                    {
                      title = "Longhorn";
                      url = "https://longhorn.io/docs";
                      icon = "di:longhorn";
                    }
                  ];
                }

                {
                  hide-arrow = true;
                  title = "Nix";
                  links = [
                    {
                      title = "Nix Wiki";
                      url = "https://wiki.nixos.org/wiki/NixOS_Wiki";
                      icon = "di:nixos";
                    }
                    {
                      title = "Noogle";
                      url = "https://noogle.dev";
                      icon = "di:nixos";
                    }

                    {
                      title = "Nixos Search";
                      url = "https://search.nixos.org/packages";
                      icon = "di:nixos";
                    }

                    {
                      title = "Clan.lol";
                      url = "https://docs.clan.lol";
                      icon = "auto-invert https://docs.clan.lol/main/static/icons/clan-logo.svg";
                    }
                  ];
                }

                {
                  hide-arrow = true;
                  title = "Utils";
                  links = [
                    {
                      title = "Deep Wiki";
                      url = "https://deepwiki.org/";
                      icon = "https://external-content.duckduckgo.com/ip3/deepwiki.org.ico";
                    }
                  ];
                }
                {
                  hide-arrow = true;
                  title = "Icons";
                  links = [
                    {
                      title = "Material Design Icons";
                      url = "https://pictogrammers.com/library/mdi/";
                      icon = "mdi:material-ui";
                    }
                    {
                      title = "Dashboard Icons";
                      url = "https://dashboardicons.com/icons";
                      icon = "di:dashboard-icons";
                    }

                    {
                      title = "Selfh.st Icons";
                      url = "https://selfh.st/icons/";
                      icon = "sh:selfh-st";
                    }
                  ];
                }
              ];
            }
          ];
        }
      ];
    }
  ];
}
