# The family page (home.<domain>): one page of large tiles for the apps the family
# uses, and nothing about how they run. A second Glance instance, because Glance has no
# per-page access and the main one is for Pocket ID admins only.
#
# An app is on it when its dashboard entry (modules/rites/_dashboard-entry.nix) or its
# Ingress's `glance` sets `family`, the line under its name. No status is shown.
# The tiles are grouped by the app's own dashboard category.
{ lib, tiles }:
let
  esc = lib.escapeXML;

  # In page order. `ids` are those of ./_config/services.nix; `first` names the
  # tiles that lead their category, the rest follow by name.
  categories = [
    {
      title = "Media";
      ids = [
        "media"
        "yarr"
      ];
      # What people come here for most.
      first = [
        "Plex"
        "Seerr"
        "Audiobookshelf"
      ];
    }
    {
      title = "Productivity";
      ids = [ "productivity" ];
      first = [ ];
    }
    {
      title = "Misc";
      ids = [ "utils" ];
      first = [ ];
    }
  ];
  # A tile of any other category would silently not show, and a renamed app would
  # silently lose its place.
  unknown = lib.subtractLists (lib.concatMap (c: c.ids) categories) (map (t: t.category) tiles);
  misplaced = lib.subtractLists (map (t: t.name) tiles) (lib.concatMap (c: c.first) categories);

  tilesOf =
    c:
    let
      mine = lib.filter (t: lib.elem t.category c.ids) tiles;
    in
    lib.concatMap (n: lib.filter (t: t.name == n) mine) c.first
    ++ lib.filter (t: !lib.elem t.name c.first) mine;

  section = c: ''
    <h2 class="family-heading">${esc c.title}</h2>
    <div class="family-grid">
    ${lib.concatMapStrings tile (tilesOf c)}</div>
  '';

  tile = t: ''
    <a class="family-tile" href="${esc t.url}">
      <img src="${esc t.icon}" alt="">
      <span class="family-name">${esc t.name}</span>
      <span class="family-text">${esc t.family}</span>
    </a>
  '';
in
assert lib.assertMsg (misplaced == [ ])
  "family page: no tile named ${lib.concatStringsSep ", " misplaced} (apps/augur/glances/_family.nix)";
assert lib.assertMsg (unknown == [ ])
  "family page: no title for category ${lib.concatStringsSep ", " unknown} (apps/augur/glances/_family.nix)";
{
  server.proxied = true;

  branding = {
    app-name = "Home";
    logo-text = "H";
    hide-footer = true;
  };

  pages = [
    {
      name = "Home";
      width = "slim";
      hide-desktop-navigation = true;
      center-vertically = true;
      columns = [
        {
          size = "full";
          widgets = [
            {
              type = "html";
              source = ''
                <style>
                  .family-heading { margin: 3.2rem 0 1.4rem; font-size: 1.8rem; font-weight: 500; color: var(--color-text-highlight); }
                  .family-heading:first-of-type { margin-top: 0; }
                  .family-grid { display: grid; gap: 2rem; grid-template-columns: repeat(auto-fill, minmax(min(100%, 24rem), 1fr)); }
                  .family-tile { display: flex; flex-direction: column; align-items: center; gap: 0.6rem; padding: 2.6rem 1.6rem; text-align: center; border: 1px solid var(--color-widget-content-border); border-radius: var(--border-radius); background: var(--color-widget-background); }
                  .family-tile:hover, .family-tile:focus-visible { border-color: var(--color-primary); }
                  .family-tile img { width: 6.4rem; height: 6.4rem; object-fit: contain; margin-bottom: 0.8rem; }
                  .family-name { font-size: 2rem; color: var(--color-text-highlight); }
                  .family-text { font-size: 1.5rem; color: var(--color-text-base); }
                  @media (max-width: 600px) {
                    .family-grid { gap: 1rem; grid-template-columns: 1fr 1fr; }
                    .family-tile { padding: 1.8rem 0.8rem; }
                    .mobile-navigation { display: none; }
                  }
                </style>
                ${lib.concatMapStrings section (lib.filter (c: tilesOf c != [ ]) categories)}
              '';
            }
          ];
        }
      ];
    }
  ];
}
