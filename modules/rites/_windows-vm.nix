# A Windows 11 VM (HOM-212), declared through NixVirt, which deletes every libvirt
# VM that isn't. The host imports nixvirt.nixosModules.default.
# Only the disk is state: Windows is installed on it once (docs/manual.md "Windows VM").
# Tested by ./_windows-vm-test.nix.
{
  dir, # holds the disk; must exist
  user,
  vcpus ? 12, # threads, two per core
  memoryGiB ? 16,
  diskGiB ? 256,
  viewer ? null, # only the test sets it
}:
{
  lib,
  pkgs,
  config,
  ...
}:
let
  disk = "${dir}/windows.qcow2";
  iso = "${dir}/install.iso";
  ovmf = "${pkgs.OVMFFull.fd}/FV";
  libvirt = config.virtualisation.libvirtd.package;
  viewerCommand =
    if viewer != null then viewer else "${lib.getExe' pkgs.virt-viewer "virt-viewer"} --attach --wait";

  xml = pkgs.writeText "windows.xml" ''
    <domain type='kvm'>
      <name>windows</name>
      <uuid>6f0c5f0e-52f1-4c53-9b0e-2a1b7c0de212</uuid>
      <memory unit='GiB'>${toString memoryGiB}</memory>
      <vcpu>${toString vcpus}</vcpu>
      <os>
        <type arch='x86_64' machine='q35'>hvm</type>
        <loader readonly='yes' secure='yes' type='pflash'>${ovmf}/OVMF_CODE.ms.fd</loader>
        <nvram template='${ovmf}/OVMF_VARS.ms.fd'>/var/lib/libvirt/qemu/nvram/windows.fd</nvram>
      </os>
      <features>
        <acpi/>
        <apic/>
        <smm state='on'/>
        <hyperv mode='custom'>
          <relaxed state='on'/>
          <vapic state='on'/>
          <spinlocks state='on' retries='8191'/>
          <vpindex state='on'/>
          <runtime state='on'/>
          <synic state='on'/>
          <stimer state='on'/>
          <frequencies state='on'/>
          <tlbflush state='on'/>
          <ipi state='on'/>
        </hyperv>
      </features>
      <cpu mode='host-passthrough' check='none'>
        <topology sockets='1' cores='${toString (vcpus / 2)}' threads='2'/>
        <feature policy='require' name='topoext'/>
      </cpu>
      <clock offset='localtime'>
        <timer name='rtc' tickpolicy='catchup'/>
        <timer name='pit' tickpolicy='delay'/>
        <timer name='hpet' present='no'/>
        <timer name='hypervclock' present='yes'/>
      </clock>
      <pm>
        <suspend-to-mem enabled='no'/>
        <suspend-to-disk enabled='no'/>
      </pm>
      <devices>
        <!-- NVMe: Windows setup has the driver. -->
        <disk type='file' device='disk'>
          <driver name='qemu' type='qcow2' cache='none' discard='unmap'/>
          <source file='${disk}'/>
          <target dev='nvme0n1' bus='nvme'/>
          <serial>windows</serial>
          <boot order='1'/>
        </disk>
        <disk type='file' device='cdrom'>
          <driver name='qemu' type='raw'/>
          <source file='${iso}' startupPolicy='optional'/>
          <target dev='sda' bus='sata'/>
          <readonly/>
          <boot order='2'/>
        </disk>
        <!-- virtio-win-guest-tools.exe: display, clipboard. -->
        <disk type='file' device='cdrom'>
          <driver name='qemu' type='raw'/>
          <source file='${pkgs.virtio-win.src}'/>
          <target dev='sdb' bus='sata'/>
          <readonly/>
        </disk>
        <interface type='network'>
          <mac address='52:54:00:d2:12:01'/>
          <source network='default'/>
          <model type='e1000e'/>
        </interface>
        <tpm model='tpm-crb'>
          <backend type='emulator' version='2.0'/>
        </tpm>
        <graphics type='spice' autoport='yes'>
          <listen type='none'/>
        </graphics>
        <video>
          <model type='qxl' ram='65536' vram='65536' vgamem='65536'/>
        </video>
        <sound model='ich9'/>
        <input type='tablet' bus='usb'/>
        <channel type='spicevmc'>
          <target type='virtio' name='com.redhat.spice.0'/>
        </channel>
        <redirdev bus='usb' type='spicevmc'/>
        <redirdev bus='usb' type='spicevmc'/>
      </devices>
    </domain>
  '';
in
{
  virtualisation.libvirt = {
    enable = true;
    package = pkgs.libvirt; # NixVirt's own default is older
    swtpm.enable = true;
    connections."qemu:///system".domains = [
      {
        definition = xml;
        # Never restart Windows on a deploy: a change applies at its next start.
        restart = false;
      }
    ];
  };
  virtualisation.libvirtd = {
    # Shut guests down with the PC; the default saves their memory to the root disk.
    onShutdown = "shutdown";
    onBoot = "ignore";
    shutdownTimeout = 60;
  };
  users.groups.libvirtd.members = [ user ];

  systemd.services.windows-vm-disk = {
    description = "Create the Windows VM's disk";
    wantedBy = [ "multi-user.target" ];
    unitConfig = {
      RequiresMountsFor = dir;
      ConditionPathExists = [
        dir
        "!${disk}"
      ];
    };
    serviceConfig.Type = "oneshot";
    script = "${lib.getExe' pkgs.qemu-utils "qemu-img"} create -f qcow2 ${disk} ${toString diskGiB}G";
  };

  environment.systemPackages = [
    (pkgs.writeShellApplication {
      name = "windows";
      runtimeInputs = [ libvirt ];
      text = ''
        export LIBVIRT_DEFAULT_URI=qemu:///system
        state=$(virsh domstate windows)
        case "$state" in
          running) ;;
          paused) virsh resume windows ;;
          *)
            # Not `grep -q`: it stops reading early, and virsh then fails the pipe.
            virsh net-info default | grep '^Active: *yes' > /dev/null || virsh net-start default
            virsh start windows
            ;;
        esac
        exec ${viewerCommand} windows
      '';
    })
  ];
}
