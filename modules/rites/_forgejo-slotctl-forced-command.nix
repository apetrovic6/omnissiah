{
  lib,
  pkgs,
  slotctlBinary,
  launchers,
}:
pkgs.writeShellScript "forgejo-slotctl-forced-command" ''
  unset SLOTCTL_CONFIG SLOTCTL_SELF GODEBUG GOTRACEBACK
  SLOTCTL_FORCED_LAUNCHERS=${lib.escapeShellArg (builtins.toJSON launchers)} exec ${slotctlBinary}
''
