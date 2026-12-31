# The family page (home.<domain>): one page of large tiles for the apps the family
# uses, and nothing about how they run. A second Glance instance, because Glance has no
# per-page access and the main one is for Pocket ID admins only.
#
# An app is on it when its dashboard entry (modules/rites/_dashboard-entry.nix) or its
# Ingress's `glance` sets `family`, the line under its name. No status is shown.
{ lib, tiles }:
let
  esc = lib.escapeXML;

  tile = t: ''
    <a class="family-tile" href="${esc t.url}">
      <img src="${esc t.icon}" alt="">
      <span class="family-name">${esc t.name}</span>
      <span class="family-text">${esc t.family}</span>
    </a>
  '';
in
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
                <div class="family-grid">
                ${lib.concatMapStrings tile tiles}</div>
              '';
            }
          ];
        }
      ];
    }
  ];
}
