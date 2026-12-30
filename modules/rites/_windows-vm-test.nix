# checks.windows-vm: ./_windows-vm.nix in a VM (HOM-212). The declared VM starts (no
# Windows, only its firmware); NixVirt undoes a change by hand and removes other VMs,
# but keeps the disk and doesn't restart a running VM. Needs nested KVM.
{ pkgs, nixvirt }:
pkgs.testers.runNixOSTest {
  name = "windows-vm";
  nodes.machine = {
    imports = [
      nixvirt.nixosModules.default
      (import ./_windows-vm.nix {
        dir = "/data/vm";
        user = "alice";
        vcpus = 2;
        memoryGiB = 1;
        diskGiB = 1;
        viewer = "echo viewing";
      })
    ];
    users.users.alice.isNormalUser = true;
    systemd.tmpfiles.rules = [ "d /data/vm 0755 root root -" ];
    virtualisation = {
      memorySize = 3072;
      cores = 2;
      qemu.options = [ "-cpu host" ];
    };
  };
  testScript = ''
    machine.wait_for_unit("multi-user.target")
    machine.wait_until_succeeds("virsh dominfo windows", timeout=60)
    machine.succeed("test -s /data/vm/windows.qcow2")

    def alice(command):
        return machine.succeed(f"su - alice -c '{command}'")

    with subtest("starts for the user, with TPM and Secure Boot"):
        assert "viewing windows" in alice("windows")
        assert "running" in machine.succeed("virsh domstate windows")
        xml = machine.succeed("virsh dumpxml windows")
        for part in ["type='emulator'", "secure='yes'", "bus='nvme'"]:
            assert part in xml, part
        machine.succeed("pgrep swtpm")
        assert "viewing windows" in alice("windows")

    with subtest("the declaration wins, a running VM and the disk stay"):
        machine.succeed(
            "virsh dumpxml --inactive windows | sed -e 's/<name>windows/<name>other/' -e '/<uuid>/d' -e '/<nvram/d' -e '/<mac /d' > /tmp/other.xml",
            "virsh define /tmp/other.xml",
            "virsh setmem windows 512M --config",
        )
        running = machine.succeed("virsh domid windows")
        disk = machine.succeed("stat -c %i /data/vm/windows.qcow2")
        machine.succeed("systemctl restart nixvirt windows-vm-disk")
        assert "other" not in machine.succeed("virsh list --all --name")
        assert ">1048576</currentMemory>" in machine.succeed("virsh dumpxml --inactive windows")
        assert running == machine.succeed("virsh domid windows")
        assert disk == machine.succeed("stat -c %i /data/vm/windows.qcow2")

    with subtest("starts again"):
        machine.succeed("virsh destroy windows")
        alice("windows")
        assert "running" in machine.succeed("virsh domstate windows")
  '';
}
