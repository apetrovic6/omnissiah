# A frozen machine resets itself instead of waiting for a human (HOM-179).
# systemd arms /dev/watchdog0 and pings it; when the pings stop, the machine is
# reset, about a minute later with iTCO. RebootWatchdogSec covers a shutdown
# that hangs.
#
# Imported by the RKE2 nodes (modules/stc/_taghmata.nix), cerberus, ryza and
# stygies. The device is iTCO_wdt: real on bare metal, emulated by QEMU's q35
# machine in the VMs, so those need nothing from the hypervisor. mars, lucius
# and phobos also have a virtual i6300esb, which is their watchdog0.
#
# In a q35 test VM a dead kernel was reset even without this, as long as the
# iTCO driver was loaded. What this adds there is the case where the kernel
# still runs but systemd is stuck.
_: {
  flake.nixosModules.hardware-watchdog = {
    systemd.settings.Manager = {
      RuntimeWatchdogSec = "30s";
      RebootWatchdogSec = "10min";
    };
  };
}
