# The chart of the network: every address that configuration refers to.
#
# Plain data, so it can be read from any layer: NixOS and Home Manager modules
# get it as `self.lib.{lan,hosts,vips}` (modules/litanies), nixidy apps as the
# `cartographa` argument, and everything else by importing ./_cartographa.nix. `checks.<system>.cartographa` (./checks.nix) holds it to
# the rules in ./_validate.nix: run `nix build .#checks.x86_64-linux.cartographa`
# after changing it.
# Each `hosts` entry is a record: `hosts.<name>.ip`, and `.mac` if known.
#
# Raw addresses only. `*.ugalabugala.org` is a wildcard that answers for every
# name with cerberus's address, so a hostname here would silently point at the
# wrong machine.
rec {
  # Machines with a reserved address but no live service yet. Do not publish
  # their DNS, deploy targets or monitoring until the cutover (HOM-209).
  pendingCutover = [ ];

  titanUI = {
    port = 8443;
    clientId = "incus-titan";
  };

  lan = {
    cidr = "192.168.1.0/24";
    gateway = "192.168.1.1";
    # The LAN's DNS domain: Blocky answers `<host>.${domain}` for every host
    # (modules/rites/blocky.nix), and the router's DHCP hands it out
    # (modules/taghmata/_tofunix/network/dhcp.nix). Still spelled out in the
    # cluster's CoreDNS (nixidy apps/enginarium/rke2-config), the API
    # certificate's SAN (modules/stc/_taghmata.nix) and the kubeconfig
    # (modules/rites/kube-access.nix): change those with it.
    domain = "omnissiah.internal";
    ryza-eph = "192.168.1.249"; # Dedicated CI SNAT address, not a DNS host; keep free of DHCP leases.
    # Ryza's second CI SNAT address, for trusted nix-eph runs only (HOM-32;
    # `egress.trusted` in modules/rites/_ci-slots.nix). Not a DNS host. From
    # the block .240-.247 kept for slot SNAT sources (.243 is keksic). The
    # router's DHCP pool can't be checked, so Ryza probes for a duplicate
    # before using it, and the pool should exclude the block.
    ryza-eph-trusted = "192.168.1.240";
    # Large CI slots: untrusted/trusted pairs, not DNS hosts. Keep them
    # out of DHCP; the nodes perform IPv4 DAD before binding either /32.
    luna-eph = "192.168.1.241";
    luna-eph-trusted = "192.168.1.242";
    sol-eph = "192.168.1.244";
    sol-eph-trusted = "192.168.1.245";
    terra-eph = "192.168.1.246";
    terra-eph-trusted = "192.168.1.247";
    # Workstation trusted-only CI slot on phalanx: untrusted/trusted pair, not
    # DNS hosts. Keep them out of DHCP; phalanx probes before binding either /32.
    phalanx-eph = "192.168.1.238";
    phalanx-eph-trusted = "192.168.1.239";
    # The LAN's resolvers: Blocky on each, identical configs
    # (modules/rites/blocky.nix), the only resolvers that know the
    # split-horizon names. On three independent machines (cerberus and ryza
    # are VMs on pve and titan respectively, servitor is its own board), so one
    # going down or restarting never takes DNS away. Resolvers ask the first
    # and move on to the next when it fails.
    resolvers = with hosts; [
      cerberus.ip
      ryza.ip
      servitor.ip
    ];

    # MikroTik access points, static on the device, no DHCP and no DNS name
    # (modules/taghmata/_tofunix/hallway). In layout.ranges.network.
    accessPoints = {
      hallway = "192.168.1.3"; # Upstairs, the wireless repeater (HOM-95).
    };

    dhcp = {
      # The router's DHCP pool, clear of every address below. The target is
      # .100-.199 (layout.ranges.dhcp) once cerberus (.105), terra (.138) and
      # enginseer (.147) are renumbered.
      pool = "192.168.1.150-192.168.1.199";
      # LAN hosts deliberately without a DHCP reservation: name -> reason.
      unreserved = { };
    };
  };

  # Every address configuration refers to by name: `ip`, and for a LAN host
  # with a DHCP reservation `mac`, its LAN NIC's MAC (lowercase). The
  # machines' network configs match their NIC on `mac`, so a VM's is also the
  # one set on the VM (machines/titan/instances.nix for those on titan).
  hosts = {
    # Machines of this clan, at the address they are deployed to.
    phalanx = {
      ip = "192.168.1.46";
      mac = "fc:34:97:a7:76:2e"; # enp6s0, the Realtek 2.5G NIC.
    };
    enginseer = {
      ip = "192.168.1.147";
      mac = "a0:02:a5:ab:e6:09"; # wlo1 (Wi-Fi); its USB Ethernet adapter gets a pool address.
    };
    genetor = {
      ip = "192.168.1.59";
    };
    cerberus = {
      ip = "192.168.1.105";
      mac = "bc:24:11:b8:59:3a"; # VM on pve.
    };
    servitor = {
      ip = "192.168.1.13";
      mac = "22:05:45:91:f2:67"; # end0; locally administered, but permanent.
    };
    terra = {
      ip = "192.168.1.138";
      mac = "78:55:36:05:33:d0"; # enp1s0, the LAN NIC (enp2s0 is storage).
    };
    luna = {
      ip = "192.168.1.232";
      mac = "78:55:36:05:35:86"; # enp1s0, the LAN NIC (enp2s0 is storage).
    };
    sol = {
      ip = "192.168.1.42";
      mac = "78:55:36:05:35:bc"; # enp1s0, the LAN NIC (enp2s0 is storage).
    };
    mars = {
      ip = "192.168.1.44";
      mac = "bc:24:11:0d:aa:bc";
    };
    ryza = {
      ip = "192.168.1.45"; # Incus VM on titan; static.
      mac = "bc:24:11:5a:6e:01";
    };
    # Static but not reserved on the router, which may lease it to another
    # device; .47 was taken that way, hence this higher address.
    stygies = {
      ip = "192.168.1.248";
      mac = "bc:24:11:5a:6e:02";
    };
    lucius = {
      ip = "192.168.1.234"; # Incus worker on titan; reserved outside DHCP.
      mac = "bc:24:11:5a:6e:03";
    };
    titan = {
      ip = "192.168.1.11"; # Incus hypervisor; formerly pve2.
      # The igc uplink; br0 carries the same MAC. Verified by the HOM-209
      # cutover, since which titan has been live on it.
      mac = "48:21:0b:57:c4:08";
    };
    # RKE2 server VM on pve (HOM-214); static, reserve it on the router.
    phobos = {
      ip = "192.168.1.236";
      mac = "bc:24:11:5a:6e:04"; # Set on the VM in pve's Proxmox UI.
    };
    # The Kubernetes API on whichever control-plane node keepalived picked
    # (vips.k8sApi), published as k8s.omnissiah.internal like the machines.
    k8s = {
      ip = vips.k8sApi;
    };
    cypramundi = {
      ip = "152.53.34.16";
    };
    alfrost = {
      ip = "172.245.55.111";
    };

    # Devices this flake does not manage.
    manjaca = {
      ip = "192.168.1.61"; # Synology NAS
      mac = "90:09:d0:38:c8:4b";
    };
    proxmox = {
      ip = "192.168.1.10";
      mac = "78:55:36:01:64:f6";
    };
    keksic = {
      ip = "192.168.1.243";
      mac = "bc:24:11:91:f5:38";
    };
  };

  # `hosts` entries that are another entry's address rather than a machine:
  # name -> reason. Only these may repeat an address.
  hostAliases = {
    k8s = "the Kubernetes API VIP (vips.k8sApi), published as a name like the machines";
  };

  # LAN hosts whose MAC is not collected yet: `ip -br link` on the host. Give
  # each its `mac` once known.
  pendingMac = [
    "genetor" # Off the network on 2026-12-26.
  ];

  # Where addresses are meant to live in lan.cidr. Nothing has moved yet:
  # hosts outside their role's range are in `pendingRenumber`.
  layout = {
    # Inclusive; one address or `first-last`. No two overlap.
    ranges = {
      gateway = "192.168.1.1";
      network = "192.168.1.2-192.168.1.9"; # Switches, access points.
      infra = "192.168.1.10-192.168.1.19";
      kubernetes = "192.168.1.20-192.168.1.29";
      services = "192.168.1.30-192.168.1.39"; # Service VMs.
      workstations = "192.168.1.40-192.168.1.49";
      spareLow = "192.168.1.50-192.168.1.99";
      dhcp = "192.168.1.100-192.168.1.199"; # Holds lan.dhcp.pool.
      spareHigh = "192.168.1.200-192.168.1.237";
      ci = "192.168.1.238-192.168.1.249"; # The lan.*-eph* SNAT sources.
      squatted = "192.168.1.250"; # vips.squatted.
      metallb = "192.168.1.251-192.168.1.253"; # vips.pool.
    };
    # The ranges a role may name. No host belongs in the others.
    roleRanges = [
      "infra"
      "kubernetes"
      "services"
      "workstations"
    ];
    # Every LAN entry in `hosts`, aliases included, has one.
    roles = {
      titan = "infra";
      proxmox = "infra";
      manjaca = "infra";
      servitor = "infra";
      terra = "kubernetes";
      luna = "kubernetes";
      sol = "kubernetes";
      mars = "kubernetes";
      phobos = "kubernetes";
      lucius = "kubernetes";
      k8s = "kubernetes"; # vips.k8sApi
      cerberus = "services";
      ryza = "services";
      stygies = "services";
      phalanx = "workstations";
      genetor = "workstations";
      enginseer = "workstations";
    };
    # Ranges whose addresses belong to something else. No host sits in one,
    # not even while it waits in pendingRenumber; spare and DHCP space may
    # hold a host until it moves.
    reserved = [
      "gateway"
      "network"
      "ci"
      "squatted"
      "metallb"
    ];
    # Hosts allowed in a reserved range until they are renumbered: name ->
    # reason. The check fails once one is no longer in a reserved range.
    reservedExceptions = {
      stygies = "static .248 from before the layout, between the CI SNAT addresses; moves to services";
    };
    # Hosts the layout does not place: name -> reason.
    exceptions = {
      keksic = "not ours: a static .243 inside the CI SNAT block, which the lan.*-eph* addresses skip";
    };
  };

  # Hosts outside their role's range, to be renumbered. The check fails on a
  # host listed here that is already in its range.
  pendingRenumber = [
    "cerberus"
    "enginseer"
    "genetor"
    "k8s"
    "lucius"
    "luna"
    "manjaca"
    "mars"
    "phobos"
    "ryza"
    "sol"
    "stygies"
    "terra"
  ];

  # MetalLB addresses on taghmata.
  vips = {
    pool = "192.168.1.251-192.168.1.253";
    traefik = "192.168.1.251";
    # Not MetalLB: keepalived on the fabricators holds it, on a node whose
    # kube-apiserver answers /readyz (modules/stc/_taghmata.nix, HOM-232). In
    # the low block with the other statics (proxmox .10, titan .11, servitor
    # .13): no DHCP lease below .32 was seen on 2026-12-20, and nothing
    # answered ARP for .12. It was .250 first, which `squatted` below holds.
    k8sApi = "192.168.1.12";
    # Never use these: an unidentified LAN device has .250 set as a static IP
    # and answers ARP for it with a changing privacy MAC (96:fc:64:c5:d0:69 on
    # 2026-12-20) whenever it wakes. It blackholed *.noosphere.uk when it was
    # in MetalLB's pool (apps/enginarium/metallb) and the API VIP (HOM-232).
    squatted = [ "192.168.1.250" ];
  };

  # Backups (docs/manual.md "Backups", HOM-24): clan's borgbackup service on the
  # clients (modules/stc/borgbackup.nix), an append-only borg container on the
  # NAS, and a nightly rclone of the NAS repositories to Koofr. Both sides read
  # this: modules/stc/borgbackup.nix
  # builds each client's repository URL and start time from it, and
  # `nix run .#borg-nas-authorized-keys` the container's authorized_keys.
  backup = {
    # The borg container on the NAS (modules/rites/borg-nas.nix). Not 22: that
    # is DSM's own sshd.
    nas = {
      host = hosts.manjaca.ip;
      port = 2223;
      user = "borg";
      # Inside the container; each client gets <base>/<machine>.
      base = "/backups";
      # The container's ssh host key (`ssh-ed25519 AAAA…`, from
      # /volume1/borg/ssh/ssh_host_ed25519_key.pub after its first start). Null:
      # clients trust it on first use; set: they pin it and refuse any other.
      hostKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIIqG1l2ZNJJQGcCY750D7UlpzXYloKXDkQiuIbrLSjAq borg-nas";
    };

    # Client machine -> when its borg job starts (systemd OnCalendar). Adding a
    # machine here enrols it: its clan.core.state is what gets backed up.
    clients = {
      # After Audiobookshelf's own 01:30 backup.
      cerberus = "*-*-* 02:30:00";
      # Hermes is quietest at night.
      ryza = "*-*-* 04:30:00";
      # Before Hermes on ryza; the agents on stygies are idle at night.
      stygies = "*-*-* 03:30:00";
      titan = "*-*-* 01:50:00";
      # RKE2 writes its etcd snapshots at 00:00 and 12:00 local time, then we
      # back them up just after, staggered so the NAS (and the titan disk under
      # mars) sees one client at a time. Mars took about 31 s for its snapshot.
      terra = "*-*-* 00,12:10:00";
      mars = "*-*-* 00,12:40:00";
      phobos = "*-*-* 00,12:50:00";
    };

    # Stateful PostgreSQL databases on cerberus whose nightly pg_dumps
    # (/mnt/nas/postgres_backup/manjo) are verified and archived off-site
    # through cerberus's borg job -> Koofr (HOM-249). Read by both
    # machines/cerberus/backup.nix and victoria-metrics' vm-backups rules.
    cerberusDatabases = [
      "forgejo"
      "hass"
      "immich"
      "nopresh"
      "pilot"
      "vaultwarden"
    ];

    # Machines whose borg job archives garage-backup's newest metadata snapshot
    # (HOM-251, modules/taghmata/rke2/garage-metadata-backup.nix, which each of
    # them imports). One is enough while garage-backup has replication factor 3
    # on exactly 3 storage nodes: every partition, so all metadata, is on every
    # node. With more nodes than the factor, no single node holds it all, and
    # this needs one host per node. Read by the module and by vm-backups' rules.
    garageMetadataHosts = [ "terra" ];

    # Files of the cluster's apps, off-site: `host`'s borg job archives the
    # nightly Longhorn backups of the `include` volumes from the NAS
    # (modules/taghmata/rke2/longhorn-offsite-backup.nix, which that host
    # imports). Names are <namespace>/<pvc>; `skip` also takes <namespace>/*.
    # Databases are not here: CNPG's go through `garage` below. A volume in
    # neither list raises LonghornOffsiteVolumeUnclassified.
    longhornOffsite = {
      host = "terra";
      source = "${hosts.manjaca.ip}:/volume1/longhorn_backup";
      include = [
        "adventurelog/adventurelog-data"
        "anchor/anchor-data"
        # The cluster forge's repositories.
        "forgejo/gitea-shared-storage"
        "karakeep/data-karakeep-0"
        "kitchenowl/kitchenowl-data"
        "memos/memos-data"
        "obsidian/database-storage-obsidian-couchdb-0"
      ];
      skip = [
        "bytestash/bytestash-data"
        "figcraft/figcraft-data"
        # Being removed: drop this once its last Longhorn backup is over three
        # days old.
        "kanidm/kanidm-data-idm-main-0"
        # A search index, rebuilt from Karakeep's own data.
        "karakeep/karakeep-meilisearch"
        "searxng/searxng-pvc"
        # The media apps (*arr): kept on the NAS only, the owner's choice.
        "yarr/*"
      ];
    };

    # The Koofr sync runs in the NAS container, which Prometheus cannot scrape,
    # so it leaves a .prom file on a NAS share that `reader` mounts; the reader
    # copies it into its node_exporter textfile directory
    # (modules/rites/borg-nas-status.nix). One setting, as cerberus is to be
    # retired: the new reader must mount the same share.
    koofrStatus = {
      reader = "cerberus";
      # The NFS export on the NAS, and where the reader mounts it.
      share = "/volume1/postgres_backup";
      mountPoint = "/mnt/nas/postgres_backup";
      # Below both: the container's status directory, and the file in it.
      subdir = "backup-status";
      file = "koofr-sync.prom";
    };

    # Off-site backups of both Garage clusters (HOM-250, HOM-263): read by
    # garage-operator (RO GarageKeys and eval-time bucket completeness check),
    # reliquary/garage-offsite (one RO key generator per cluster), borg-nas
    # (garage-sync), cerberus (garage-sync status), and vm-backups alerts.
    #
    # Every GarageBucket on each cluster must be listed in either `buckets` or
    # `skipBuckets` (enforced by garage-operator's nixidy assertion).
    garage = {
      statusFile = "garage-sync.prom";
      retentionDays = 30;
      cryptGenerator = "garage-offsite-crypt";
      clusters = {
        main = {
          name = "garage-main";
          endpoint = "https://s3.main.garage.noosphere.uk";
          region = "main";
          nasCopy = true;
          keyName = "garage-main-offsite-ro";
          generatorName = "garage-main-offsite-ro";
          importSecret = "garage-main-offsite-ro-import";
          buckets = [
            "forgejo"
            "forgejo-lfs"
            "kaneo"
            "memos"
            # Both states are encrypted by OpenTofu itself (HOM-98), so they
            # may sit beside rclone.conf on the NAS.
            "opentofu"
          ];
          nonEmptyBuckets = [
            "forgejo"
            "opentofu"
          ];
          excludes = {
            # Global Forgejo [storage] puts every prefix in one bucket; skip
            # rebuildable CI logs, artifacts and tarball archives, keep
            # attachments, avatars, repo-avatars and packages.
            forgejo = [
              "/actions_log/**"
              "/actions_artifacts/**"
              "/repo-archive/**"
            ];
          };
          skipBuckets = [
            "ncps"
            "sccache"
            "sccache-ci"
            "zot"
          ];
        };

        backup = {
          name = "garage-backup";
          endpoint = "https://s3.backup.garage.noosphere.uk";
          region = "backup";
          nasCopy = false;
          keyName = "garage-backup-offsite-ro";
          generatorName = "garage-backup-offsite-ro";
          importSecret = "garage-backup-offsite-ro-import";
          buckets = [
            "adventurelog-backup"
            "anchor-backup"
            "davical-backup"
            "forgejo-backup"
            "kaneo-backup"
            "kitchenowl-backup"
            "memos-backup"
            "pocket-id"
          ];
          nonEmptyBuckets = [
            "adventurelog-backup"
            "anchor-backup"
            "davical-backup"
            "forgejo-backup"
            "kaneo-backup"
            "kitchenowl-backup"
            "memos-backup"
            "pocket-id"
          ];
          excludes = { };
          skipBuckets = [
            "ncps-backup"
            "pilot"
            "victoria-metrics-backup"
            # The media apps (*arr): kept on the NAS only, the owner's choice.
            "yarr"
          ];
        };
      };
    };
  };
}
