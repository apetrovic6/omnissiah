# The Obsidian vaults synced by Self-hosted LiveSync (HOM-53; docs/manual.md "Obsidian
# sync"). Plain data, read by the clan vars generators
# (taghmata/reliquary/obsidian), the cluster app (nixidy apps/cogitator/obsidian)
# and, later, the sync daemons on stygies and the Hermes profiles.
#
# Each vault has its own CouchDB database and user (`vault-<name>`,
# `livesync-<name>`) and its own E2EE passphrase.
#
# `agent` is the Hermes profile that gets read/write access to the vault, or
# null for a vault that never leaves your devices: it gets no passphrase var,
# no deployed secret and no sync daemon. The vaults in `neverOnHosts` must keep
# `agent = null`; anything that imports this file fails to evaluate otherwise.
let
  chart = {
    # CouchDB's host name under noosphere.domain. Served only by the LAN's
    # Traefik: Blocky answers it on the LAN, and the Pangolin VPN carries
    # *.noosphere.uk (newt resource `noosphere`). Public DNS answers too (the
    # Cloudflare wildcard points at cypramundi), but Pangolin has no public
    # resource for it there, so the VPS answers 404. Adding one would publish
    # it.
    host = "couchdb";

    vaults = {
      personal.agent = null;
      projects.agent = "coder";
      work.agent = "work";
    };

    neverOnHosts = [ "personal" ];
  };
  onHosts = builtins.filter (name: chart.vaults.${name}.agent != null) chart.neverOnHosts;
in
if onHosts != [ ] then
  throw "cartographa/_obsidian.nix: ${builtins.concatStringsSep ", " onHosts} must never be on an agent host (agent = null)"
else
  chart
