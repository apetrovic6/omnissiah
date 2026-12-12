# The authorized_keys line for one borg client on the NAS container
# (modules/rites/borg-nas.nix), shared with the VM test (./_borgbackup-test.nix) so
# the test exercises the exact restriction production uses.
# (Underscore prefix: import-tree would otherwise load it as a flake module.)
#
#   command="<borg> serve --restrict-to-repository <base>/<machine> --append-only",restrict <key> borg-<machine>
#
# - The forced command ignores whatever the client asked to run: the key can only
#   reach `borg serve`, and only that machine's repository (exactly that path, no
#   subdirectory), so one client can't read or touch another's.
# - --append-only: the client can add archives and mark old ones deleted, never
#   remove data; docs/manual.md "Backups" says how to roll a bad prune back.
# - `restrict`: no pty, no port/agent/X11 forwarding, no ~/.ssh/rc.
{ lib }:
{
  line =
    {
      borg,
      base,
      machine,
      publicKey,
    }:
    let
      key = lib.strings.trim publicKey;
    in
    assert lib.assertMsg (
      builtins.match "ssh-ed25519 [A-Za-z0-9+/=]+( .*)?" key != null
    ) "borg-nas: the public key of ${machine} is not an ssh-ed25519 key";
    assert lib.assertMsg (
      builtins.match "[a-z0-9-]+" machine != null
    ) "borg-nas: unexpected machine name ${machine}";
    # The key without the generator's (empty) comment, then ours.
    ''command="${borg} serve --restrict-to-repository ${base}/${machine} --append-only",restrict ${lib.concatStringsSep " " (lib.take 2 (lib.splitString " " key))} borg-${machine}'';
}
