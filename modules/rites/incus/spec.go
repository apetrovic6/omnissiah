package main

import (
	"fmt"
	"maps"
	"math"
	"regexp"
	"slices"
	"strconv"
	"strings"
)

const ownerKey = "user.managed-by"
const watchdogArgs = "-device i6300esb -watchdog-action reset"

type spec struct {
	Instances map[string]instanceSpec `json:"instances"`
}

type instanceSpec struct {
	Type, Description string
	Profiles          []string
	CPU               uint64
	Memory, MAC       string
	Bridge            string
	Secureboot        bool
	Nesting           bool
	Watchdog          bool
	Autostart         struct {
		Enable          bool
		Priority, Delay uint64
	}
	RawConfig map[string]string
	Disks     map[string]diskSpec
	ExtraNics map[string]nicSpec
}

type nicSpec struct {
	MAC, Bridge string
}

type diskSpec struct {
	Size, Pool      string
	Volume          *string
	BootPriority    *uint64
	ZFSReserveSpace bool
	ZFSBlocksize    *string
	IOLimits        *ioLimits
}

type ioLimits struct {
	ReadMib, ReadBurstMib, WriteMib, WriteBurstMib     uint64
	ReadIops, ReadBurstIops, WriteIops, WriteBurstIops uint64
}

func sortedKeys[V any](m map[string]V) []string { return slices.Sorted(maps.Keys(m)) }

var (
	instanceName = regexp.MustCompile(`^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$`)
	objectName   = regexp.MustCompile(`^[a-zA-Z0-9_][a-zA-Z0-9_.-]*$`)
	diskName     = regexp.MustCompile(`^[a-z][a-z0-9]{0,14}$`)
	extraNICName = regexp.MustCompile(`^eth[1-9][0-9]*$`)
	macAddress   = regexp.MustCompile(`(?i)^([0-9a-f]{2}:){5}[0-9a-f]{2}$`)
	desiredSize  = regexp.MustCompile(`^[1-9][0-9]*(MiB|GiB)$`)
)

func reservedConfig(key string, watchdog bool) bool {
	switch key {
	case ownerKey, "limits.cpu", "limits.memory", "security.secureboot", "security.nesting":
		return true
	case "raw.qemu", "raw.qemu.conf":
		return watchdog
	}
	return strings.HasPrefix(key, "boot.autostart")
}

func (s spec) validate() error {
	if s.Instances == nil {
		return fmt.Errorf("spec must contain an instances object")
	}
	macs := make(map[string]string)
	volumes := make(map[[2]string]string)
	for _, name := range sortedKeys(s.Instances) {
		vm := s.Instances[name]
		if !instanceName.MatchString(name) || (vm.Type != "vm" && vm.Type != "container") {
			return fmt.Errorf("instance %q: invalid name or type %q", name, vm.Type)
		}
		if vm.CPU == 0 || vm.CPU > math.MaxInt32 || !validDesiredSize(vm.Memory) || vm.Bridge == "" || !macAddress.MatchString(vm.MAC) {
			return fmt.Errorf("instance %q: valid CPU, memory, bridge and MAC are required", name)
		}
		mac := strings.ToLower(vm.MAC)
		if other, ok := macs[mac]; ok {
			return fmt.Errorf("instances %q and %q share MAC %s", other, name, mac)
		}
		macs[mac] = name
		for _, device := range sortedKeys(vm.ExtraNics) {
			nic := vm.ExtraNics[device]
			_, disk := vm.Disks[device]
			if !extraNICName.MatchString(device) || disk || nic.Bridge == "" || !macAddress.MatchString(nic.MAC) {
				return fmt.Errorf("instance %q NIC %q: invalid or conflicting name, bridge or MAC", name, device)
			}
			mac := strings.ToLower(nic.MAC)
			if other, ok := macs[mac]; ok {
				return fmt.Errorf("instance %q NIC %q shares MAC %s with %q", name, device, mac, other)
			}
			macs[mac] = name + "/" + device
		}
		if _, ok := vm.Disks["root"]; !ok {
			return fmt.Errorf("instance %q: root disk is required", name)
		}
		if vm.Type != "vm" && (vm.Watchdog || vm.Secureboot) {
			return fmt.Errorf("instance %q: watchdog and secureboot require a VM", name)
		}
		for key := range vm.RawConfig {
			if reservedConfig(key, vm.Watchdog) {
				return fmt.Errorf("instance %q: rawConfig overrides %q", name, key)
			}
		}
		for _, device := range sortedKeys(vm.Disks) {
			disk := vm.Disks[device]
			if !diskName.MatchString(device) || device == "eth0" || !objectName.MatchString(disk.Pool) || !validDesiredSize(disk.Size) {
				return fmt.Errorf("instance %q disk %q: invalid disk name, pool or size", name, device)
			}
			if disk.IOLimits != nil && !disk.IOLimits.valid() {
				return fmt.Errorf("instance %q disk %q: I/O limits must be nonzero and bursts cannot be below their base limits", name, device)
			}
			if device == "root" {
				if disk.Volume != nil || disk.ZFSReserveSpace || disk.ZFSBlocksize != nil {
					return fmt.Errorf("instance %q: root cannot specify custom volume options", name)
				}
				continue
			}
			volume := disk.volumeName(name, device)
			if vm.Type != "vm" || !objectName.MatchString(volume) {
				return fmt.Errorf("instance %q disk %q: custom block volumes require a VM and a valid volume name", name, device)
			}
			key := [2]string{disk.Pool, volume}
			if other, ok := volumes[key]; ok {
				return fmt.Errorf("%s and %s/%s share custom volume %s/%s", other, name, device, key[0], key[1])
			}
			volumes[key] = name + "/" + device
			if disk.ZFSBlocksize != nil {
				switch *disk.ZFSBlocksize {
				case "4KiB", "8KiB", "16KiB", "32KiB", "64KiB", "128KiB":
				default:
					return fmt.Errorf("instance %q disk %q: invalid ZFS block size %q", name, device, *disk.ZFSBlocksize)
				}
			}
		}
	}
	return nil
}

func validDesiredSize(s string) bool {
	if !desiredSize.MatchString(s) {
		return false
	}
	_, err := parseSize(s)
	return err == nil
}

// A missing size is not zero: the live volume may inherit a pool default.
func parseSize(s string) (int64, error) {
	n := strings.IndexFunc(s, func(r rune) bool { return r < '0' || r > '9' })
	if n < 0 {
		n = len(s)
	}
	value, err := strconv.ParseInt(s[:n], 10, 64)
	mult := map[string]int64{
		"": 1, "B": 1, " bytes": 1,
		"kB": 1e3, "MB": 1e6, "GB": 1e9, "TB": 1e12, "PB": 1e15, "EB": 1e18,
		"KiB": 1 << 10, "MiB": 1 << 20, "GiB": 1 << 30, "TiB": 1 << 40, "PiB": 1 << 50, "EiB": 1 << 60,
	}[s[n:]]
	if err != nil || mult == 0 || value <= 0 || value > math.MaxInt64/mult {
		return 0, fmt.Errorf("invalid positive byte size %q", s)
	}
	return value * mult, nil
}

func (d diskSpec) volumeName(instance, device string) string {
	if d.Volume != nil {
		return *d.Volume
	}
	return instance + "-" + device
}

func (vm instanceSpec) incusType() string {
	if vm.Type == "vm" {
		return "virtual-machine"
	}
	return "container"
}

func (vm instanceSpec) writable(name string) instancePut {
	conf := maps.Clone(vm.RawConfig)
	if conf == nil {
		conf = make(map[string]string)
	}
	conf[ownerKey] = "nix"
	conf["limits.cpu"] = strconv.FormatUint(vm.CPU, 10)
	conf["limits.memory"] = vm.Memory
	conf["boot.autostart"] = strconv.FormatBool(vm.Autostart.Enable)
	conf["boot.autostart.priority"] = strconv.FormatUint(vm.Autostart.Priority, 10)
	conf["boot.autostart.delay"] = strconv.FormatUint(vm.Autostart.Delay, 10)
	conf["security.nesting"] = strconv.FormatBool(vm.Nesting)
	if vm.Type == "vm" {
		conf["security.secureboot"] = strconv.FormatBool(vm.Secureboot)
		if vm.Watchdog {
			conf["raw.qemu"] = watchdogArgs
		}
	}
	devices := make(map[string]map[string]string, len(vm.Disks)+len(vm.ExtraNics)+1)
	devices["eth0"] = bridgedNIC("eth0", vm.Bridge, vm.MAC)
	for name, nic := range vm.ExtraNics {
		devices[name] = bridgedNIC(name, nic.Bridge, nic.MAC)
	}
	for device, disk := range vm.Disks {
		dev := map[string]string{"type": "disk", "pool": disk.Pool}
		if device == "root" {
			dev["path"], dev["size"] = "/", disk.Size
		} else {
			dev["source"] = disk.volumeName(name, device)
		}
		if disk.BootPriority != nil {
			dev["boot.priority"] = strconv.FormatUint(*disk.BootPriority, 10)
		}
		for k, v := range disk.IOLimits.values() {
			if v != "" {
				dev[k] = v
			}
		}
		devices[device] = dev
	}
	profiles := vm.Profiles
	if profiles == nil {
		profiles = []string{}
	}
	return instancePut{Config: conf, Devices: devices, Description: vm.Description, Profiles: profiles}
}

func bridgedNIC(name, bridge, mac string) map[string]string {
	return map[string]string{
		"type": "nic", "name": name, "nictype": "bridged", "parent": bridge, "hwaddr": strings.ToLower(mac),
	}
}

func (d diskSpec) volumeConfig() map[string]string {
	c := map[string]string{ownerKey: "nix", "size": d.Size}
	if d.ZFSReserveSpace {
		c["zfs.reserve_space"] = "true"
	}
	if d.ZFSBlocksize != nil {
		c["zfs.blocksize"] = *d.ZFSBlocksize
	}
	return c
}

func (io ioLimits) valid() bool {
	burstOK := func(base, burst uint64) bool { return burst == 0 || (base > 0 && burst >= base) }
	return io != (ioLimits{}) &&
		io.ReadMib <= math.MaxInt64>>20 && io.ReadBurstMib <= math.MaxInt64>>20 &&
		io.WriteMib <= math.MaxInt64>>20 && io.WriteBurstMib <= math.MaxInt64>>20 &&
		io.ReadIops <= math.MaxInt64 && io.ReadBurstIops <= math.MaxInt64 &&
		io.WriteIops <= math.MaxInt64 && io.WriteBurstIops <= math.MaxInt64 &&
		burstOK(io.ReadMib, io.ReadBurstMib) && burstOK(io.WriteMib, io.WriteBurstMib) &&
		burstOK(io.ReadIops, io.ReadBurstIops) && burstOK(io.WriteIops, io.WriteBurstIops)
}

func (io *ioLimits) values() map[string]string {
	if io == nil {
		io = &ioLimits{}
	}
	return map[string]string{
		"limits.read":        formatDiskLimit(io.ReadMib, io.ReadIops),
		"limits.read.burst":  formatDiskLimit(io.ReadBurstMib, io.ReadBurstIops),
		"limits.write":       formatDiskLimit(io.WriteMib, io.WriteIops),
		"limits.write.burst": formatDiskLimit(io.WriteBurstMib, io.WriteBurstIops),
	}
}

func formatDiskLimit(mib, iops uint64) string {
	switch {
	case mib != 0 && iops != 0:
		return fmt.Sprintf("%dMiB,%diops", mib, iops)
	case mib != 0:
		return fmt.Sprintf("%dMiB", mib)
	case iops != 0:
		return fmt.Sprintf("%diops", iops)
	default:
		return ""
	}
}
