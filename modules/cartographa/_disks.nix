# The physical disks SMART monitoring reads, per host: modules/rites/disk-health.nix
# runs smartd and the smartctl exporter on each host listed here, and
# victoria-metrics scrapes and alerts on the same list (docs/manual.md "Disk
# health (SMART, HOM-70)").
#
# Only the bare-metal machines: the VMs see virtio disks with no SMART, servitor
# boots from eMMC, and the workstations are left out. The USB sticks terra,
# luna and sol report as /dev/sda are deliberately absent.
#
# Paths are /dev/disk/by-id names as the host's facter.json reports them; the
# exporter labels each disk with the name after by-id/.
{
  terra = [
    "/dev/disk/by-id/nvme-KINGSTON_SFYRD2000G_50026B7383CCF4BA"
    "/dev/disk/by-id/nvme-WD_Red_SN700_2000GB_25514W800552"
  ];
  luna = [
    "/dev/disk/by-id/nvme-KINGSTON_SFYRD2000G_50026B7383CCF56C"
    "/dev/disk/by-id/nvme-WD_Red_SN700_2000GB_25421G801582"
  ];
  sol = [
    "/dev/disk/by-id/nvme-KINGSTON_SFYRD2000G_50026B7383CCF4B8"
    "/dev/disk/by-id/nvme-WD_Red_SN700_2000GB_25421G800787"
  ];
  titan = [
    "/dev/disk/by-id/nvme-CT2000T500SSD8_240246535101"
  ];
}
