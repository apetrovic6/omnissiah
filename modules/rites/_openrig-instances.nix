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
    # As registered in the trial (README "OpenRig", people): the one
    # person, so the default already.
    openrig.humans.manjo = {
      displayName = "manjo";
      default = true;
    };
  };
}
