# The OpenRig instances on stygies (README "OpenRig"), as plain data, so code
# outside the NixOS module can read the names:
# - machines/stygies/configuration.nix applies them
#   (services.imperium.openrig.instances);
# - tofunix makes each one a forge account, `rig-<name>`, with its SSH key
#   and a Forgejo token (taghmata/_tofunix/scriptorium/forge-cerberus.nix);
# - the reliquary generates that account's password
#   (taghmata/reliquary/tofunix/forgejo-nix-secret.nix).
# Adding an instance here is all it takes.
{
  personal = {
    index = 1;
    # As set in the trial (read live 2026-12-09), so the first boot changes
    # nothing: provider.selected "claude,codex"; manjo, class B, the
    # chosen default.
    openrig.providers = [
      "claude"
      "codex"
    ];
    openrig.humans.manjo = {
      displayName = "manjo";
      default = true;
    };
  };
}
