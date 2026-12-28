# The rules ./_chart.nix must keep: a function from a chart to the list of
# its violations, one message each, empty when the chart is sound. Read by
# `checks.<system>.cartographa` (./checks.nix), which fails on any message.
# Builtins only, like ./_ip.nix.
chart:
let
  inherit (builtins)
    any
    attrNames
    concatMap
    concatStringsSep
    elem
    filter
    groupBy
    length
    match
    ;
  ip = import ./_ip.nix;
  # The rules work on flat views of the records: `hosts` is name -> ip, and
  # `macs` name -> mac for the hosts that have one. A malformed record is
  # reported below.
  record = name: if builtins.isAttrs chart.hosts.${name} then chart.hosts.${name} else { };
  hosts = builtins.mapAttrs (name: _: (record name).ip or null) chart.hosts;
  macs = builtins.listToAttrs (
    concatMap (
      name:
      optional (record name ? mac) {
        inherit name;
        value = (record name).mac;
      }
    ) (attrNames chart.hosts)
  );
  inherit (chart)
    lan
    vips
    pendingMac
    pendingRenumber
    hostAliases
    layout
    ;
  inherit (lan) dhcp;

  optional = cond: message: if cond then [ message ] else [ ];
  names = list: concatStringsSep ", " list;
  ephNames = filter (name: match ".*-eph.*" name != null) (attrNames lan);

  # Every address the chart names, labelled by where it is: hosts.*, the CI
  # SNAT sources lan.*-eph*, the access points and the VIPs.
  hostEntries = map (name: {
    label = "hosts.${name}";
    inherit name;
    address = hosts.${name};
  }) (attrNames hosts);
  ephEntries = map (name: {
    label = "lan.${name}";
    address = lan.${name};
  }) ephNames;
  apEntries = map (name: {
    label = "lan.accessPoints.${name}";
    address = lan.accessPoints.${name};
  }) (attrNames lan.accessPoints);
  vipEntries = [
    {
      label = "vips.k8sApi";
      address = vips.k8sApi;
    }
    {
      label = "vips.traefik";
      address = vips.traefik;
    }
  ]
  ++ map (address: {
    label = "vips.squatted";
    inherit address;
  }) vips.squatted;
  resolverEntries = map (address: {
    label = "lan.resolvers";
    inherit address;
  }) lan.resolvers;
  addressEntries = hostEntries ++ ephEntries ++ apEntries ++ vipEntries ++ resolverEntries;

  rangeEntries = [
    {
      label = "lan.dhcp.pool";
      value = dhcp.pool;
    }
    {
      label = "vips.pool";
      value = vips.pool;
    }
  ]
  ++ map (name: {
    label = "layout.ranges.${name}";
    value = layout.ranges.${name};
  }) (attrNames layout.ranges);

  # Malformed values first: the rules below parse them.
  formatErrors =
    concatMap (
      name:
      let
        extra = filter (
          key:
          !elem key [
            "ip"
            "mac"
          ]
        ) (attrNames (record name));
      in
      optional (!builtins.isAttrs chart.hosts.${name}) "hosts.${name} is not a record { ip; mac; }"
      ++ optional (extra != [ ]) "hosts.${name} has ${names extra}; a host record has only ip and mac"
    ) (attrNames chart.hosts)
    ++ optional (!ip.isCidr lan.cidr) "lan.cidr: '${toString lan.cidr}' is not an IPv4 CIDR"
    ++ optional (
      !ip.isAddress lan.gateway
    ) "lan.gateway: '${toString lan.gateway}' is not an IPv4 address"
    # Blocky's names and the router's DHCP domain option.
    ++ optional (
      !(
        builtins.isString (lan.domain or null)
        && match "[a-z0-9]([a-z0-9-]*[a-z0-9])?(\\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+" lan.domain != null
      )
    ) "lan.domain: '${toString (lan.domain or "")}' is not a lowercase DNS name with a dot"
    ++ concatMap (
      e: optional (!ip.isAddress e.address) "${e.label}: '${toString e.address}' is not an IPv4 address"
    ) addressEntries
    ++ concatMap (
      e:
      optional (
        !ip.isRange e.value
      ) "${e.label}: '${toString e.value}' is not an IPv4 address or range a-b"
    ) rangeEntries;

  cidr = ip.cidr lan.cidr;
  addr = ip.toInt;
  inLan = address: ip.inRange cidr (addr address);
  pool = ip.range dhcp.pool;
  ranges = builtins.mapAttrs (_: ip.range) layout.ranges;
  rangeOf = name: "layout.ranges.${name} (${layout.ranges.${name}})";

  # Hosts on the LAN: a `hosts` entry inside lan.cidr that is not an alias of
  # another entry. VPS hosts (cypramundi, alfrost) are outside lan.cidr.
  lanNames = filter (name: !(hostAliases ? ${name}) && inLan hosts.${name}) (attrNames hosts);
  # The same, aliases included: they are placed in the layout like hosts.
  placedNames = filter (name: inLan hosts.${name}) (attrNames hosts);
  showHost = name: "hosts.${name} (${hosts.${name}})";

  # 1. Every LAN host has a reservation, a MAC still to collect, or a reason
  # for having neither.
  reservationErrors =
    concatMap (
      name:
      let
        lists =
          optional (macs ? ${name}) "hosts.${name}.mac"
          ++ optional (elem name pendingMac) "pendingMac"
          ++ optional (dhcp.unreserved ? ${name}) "lan.dhcp.unreserved";
      in
      optional (lists == [ ])
        "${showHost name} is on the LAN but has no mac, and is in neither pendingMac nor lan.dhcp.unreserved"
      ++ optional (length lists > 1) "${showHost name} is in more than one of ${names lists}"
    ) lanNames
    ++ concatMap (
      name:
      optional (
        !elem name lanNames
      ) "hosts.${name}.mac is set, but ${name} is not a LAN host (an alias, or outside lan.cidr)"
    ) (attrNames macs)
    ++
      concatMap
        (
          list:
          concatMap (
            name: optional (!elem name lanNames) "${list.label}.${name} names no LAN host in hosts"
          ) list.names
        )
        [
          {
            label = "pendingMac";
            names = pendingMac;
          }
          {
            label = "lan.dhcp.unreserved";
            names = attrNames dhcp.unreserved;
          }
        ]
    ++ concatMap (
      name:
      optional (
        !builtins.isString dhcp.unreserved.${name} || dhcp.unreserved.${name} == ""
      ) "lan.dhcp.unreserved.${name} needs a reason"
    ) (attrNames dhcp.unreserved);

  # 2. The pool is a sane range on the LAN.
  poolErrors =
    optional (pool.from > pool.to) "lan.dhcp.pool (${dhcp.pool}) starts after it ends"
    ++ optional (
      !ip.within cidr pool
    ) "lan.dhcp.pool (${dhcp.pool}) is not inside lan.cidr (${lan.cidr})"
    ++
      concatMap
        (
          a:
          optional (ip.inRange pool a.n) "lan.dhcp.pool (${dhcp.pool}) includes the ${a.what} address ${ip.show a.n}"
        )
        [
          {
            what = "network";
            n = cidr.from;
          }
          {
            what = "broadcast";
            n = cidr.to;
          }
          {
            what = "gateway";
            n = addr lan.gateway;
          }
        ];

  # 3. Nothing reserved is in the pool, where the router could lease it out.
  inPoolErrors =
    concatMap (
      e:
      optional (ip.inRange pool (addr e.address)) "${e.label} (${e.address}) is inside lan.dhcp.pool (${dhcp.pool})"
    ) addressEntries
    ++ optional (ip.overlaps pool (ip.range vips.pool)) "vips.pool (${vips.pool}) overlaps lan.dhcp.pool (${dhcp.pool})";

  # 3b. No host or CI SNAT source is inside MetalLB's pool, whatever the
  # layout says (pendingRenumber included): MetalLB may hand any address in it
  # to a Service, and two devices answering ARP for one address is the .250
  # problem (vips.squatted). A host on vips.squatted itself is a duplicate
  # address (rule 4), also regardless of the layout.
  metallbErrors =
    let
      metallb = ip.range vips.pool;
    in
    concatMap (
      e:
      optional (ip.inRange metallb (addr e.address)) "${e.label} (${e.address}) is inside vips.pool (${vips.pool})"
    ) (filter (e: !(hostAliases ? ${e.name})) hostEntries ++ ephEntries);

  # 4. No address is used twice, except by an alias.
  duplicateErrors =
    let
      unique = filter (e: !(e ? name && hostAliases ? ${e.name})) (
        hostEntries ++ ephEntries ++ apEntries ++ vipEntries
      );
      byAddress = groupBy (e: e.address) unique;
    in
    concatMap (
      address:
      let
        users = byAddress.${address};
      in
      optional (
        length users > 1
      ) "${address} is used by more than one of ${names (map (e: e.label) users)}"
    ) (attrNames byAddress)
    ++ concatMap (
      name:
      if !(hosts ? ${name}) then
        [ "hostAliases.${name} names no host in hosts" ]
      else
        optional (
          !any (e: e.address == hosts.${name}) unique
        ) "hostAliases.${name}: ${showHost name} is the address of no other entry, so it is not an alias"
        ++ optional (
          !builtins.isString hostAliases.${name} || hostAliases.${name} == ""
        ) "hostAliases.${name} needs a reason"
    ) (attrNames hostAliases);

  # 5. MACs are well formed, lowercase and unique.
  macErrors =
    concatMap (
      name:
      optional (
        !builtins.isString macs.${name} || match "[0-9a-f]{2}(:[0-9a-f]{2}){5}" macs.${name} == null
      ) "hosts.${name}.mac: '${toString macs.${name}}' is not a lowercase MAC (aa:bb:cc:dd:ee:ff)"
    ) (attrNames macs)
    ++ (
      let
        byMac = groupBy (name: toString macs.${name}) (attrNames macs);
      in
      concatMap (
        mac:
        optional (length byMac.${mac} > 1)
          "${mac} is the MAC of more than one of ${names (map (name: "hosts.${name}.mac") byMac.${mac})}"
      ) (attrNames byMac)
    );

  # 6. The target layout: disjoint ranges, every host in its role's range or
  # waiting to be renumbered, and no host in a reserved range even while it
  # waits, unless layout.reservedExceptions lets it stay until it moves.
  layoutErrors =
    let
      rangeNames = attrNames layout.ranges;
      pairs = concatMap (a: map (b: { inherit a b; }) (filter (b: a < b) rangeNames)) rangeNames;
      excepted = name: layout.exceptions ? ${name};
      pending = name: elem name pendingRenumber;
      roleOk = name: layout.roles ? ${name} && elem layout.roles.${name} layout.roleRanges;
      inRole = name: ip.inRange ranges.${layout.roles.${name}} (addr hosts.${name});
      inside = range: address: ip.inRange ranges.${range} (addr address);
    in
    concatMap (
      name:
      optional (ranges.${name}.from > ranges.${name}.to) "${rangeOf name} starts after it ends"
      ++ optional (!ip.within cidr ranges.${name}) "${rangeOf name} is not inside lan.cidr (${lan.cidr})"
    ) rangeNames
    ++ concatMap (
      p: optional (ip.overlaps ranges.${p.a} ranges.${p.b}) "${rangeOf p.a} overlaps ${rangeOf p.b}"
    ) pairs
    ++ concatMap (
      range: optional (!layout.ranges ? ${range}) "layout.roleRanges: ${range} is not in layout.ranges"
    ) layout.roleRanges
    ++ concatMap (
      name:
      if !(hosts ? ${name}) then
        [ "layout.roles.${name} names no host in hosts" ]
      else
        optional (!elem layout.roles.${name} layout.roleRanges)
          "layout.roles.${name} is '${toString layout.roles.${name}}', not one of layout.roleRanges (${names layout.roleRanges})"
    ) (attrNames layout.roles)
    ++ concatMap (
      name:
      if excepted name then
        [ ]
      else if !(layout.roles ? ${name}) then
        [ "${showHost name} has no role in layout.roles" ]
      else if !roleOk name then
        [ ]
      else if inRole name && pending name then
        [
          "${showHost name} is already in ${rangeOf layout.roles.${name}}; drop it from pendingRenumber"
        ]
      else if !inRole name && !pending name then
        [
          "${showHost name} is outside ${rangeOf layout.roles.${name}}, its role's range, and not in pendingRenumber"
        ]
      else
        [ ]
    ) placedNames
    # Spare and DHCP space may hold a host until it is renumbered; a reserved
    # range may not, as its addresses belong to something else.
    ++ concatMap (
      name:
      let
        held = filter (range: layout.ranges ? ${range} && inside range hosts.${name}) layout.reserved;
      in
      if excepted name then
        [ ]
      else if layout.reservedExceptions ? ${name} then
        optional (
          held == [ ]
        ) "layout.reservedExceptions.${name}: ${showHost name} is in none of layout.reserved; drop it"
      else
        map (
          range: "${showHost name} is in ${rangeOf range}, which layout.reserved keeps free of hosts"
        ) held
    ) placedNames
    ++ concatMap (
      range:
      optional (!layout.ranges ? ${range}) "layout.reserved: ${range} is not in layout.ranges"
      ++ optional (elem range layout.roleRanges) "layout.reserved: ${range} is also in layout.roleRanges"
    ) layout.reserved
    ++ concatMap (
      name:
      if !(hosts ? ${name}) then
        [ "layout.reservedExceptions.${name} names no host in hosts" ]
      else
        optional (
          !builtins.isString layout.reservedExceptions.${name} || layout.reservedExceptions.${name} == ""
        ) "layout.reservedExceptions.${name} needs a reason"
    ) (attrNames layout.reservedExceptions)
    ++ concatMap (
      name: optional (!(layout.roles ? ${name})) "pendingRenumber: ${name} has no role in layout.roles"
    ) pendingRenumber
    ++ concatMap (
      name:
      if !(hosts ? ${name}) then
        [ "layout.exceptions.${name} names no host in hosts" ]
      else
        optional (
          !builtins.isString layout.exceptions.${name} || layout.exceptions.${name} == ""
        ) "layout.exceptions.${name} needs a reason"
    ) (attrNames layout.exceptions)
    # The addresses the layout reserves a range for are in it.
    ++ optional (
      layout.ranges ? gateway && !inside "gateway" lan.gateway
    ) "lan.gateway (${lan.gateway}) is outside ${rangeOf "gateway"}"
    ++ concatMap (
      e:
      optional (
        layout.ranges ? ci && !inside "ci" e.address
      ) "${e.label} (${e.address}) is outside ${rangeOf "ci"}"
    ) ephEntries
    ++ concatMap (
      e:
      optional (
        layout.ranges ? network && !inside "network" e.address
      ) "${e.label} (${e.address}) is outside ${rangeOf "network"}"
    ) apEntries
    ++ concatMap (
      address:
      optional (
        layout.ranges ? squatted && !inside "squatted" address
      ) "vips.squatted (${address}) is outside ${rangeOf "squatted"}"
    ) vips.squatted
    ++ optional (
      layout.ranges ? metallb && !ip.within ranges.metallb (ip.range vips.pool)
    ) "vips.pool (${vips.pool}) is outside ${rangeOf "metallb"}"
    ++ optional (
      !ip.inRange (ip.range vips.pool) (addr vips.traefik)
    ) "vips.traefik (${vips.traefik}) is outside vips.pool (${vips.pool})";

  # 7. The pool is where the layout puts DHCP.
  poolLayoutErrors = optional (
    layout.ranges ? dhcp && !ip.within ranges.dhcp pool
  ) "lan.dhcp.pool (${dhcp.pool}) is outside ${rangeOf "dhcp"}";

  # 8. Off-site Garage backups (backup.garage).
  garageErrors =
    let
      garage = chart.backup.garage;
      clusters = garage.clusters;
      clusterKeys = attrNames clusters;
      nonEmptyStr = v: builtins.isString v && v != "";
      duplicatesOf =
        list:
        let
          grouped = groupBy (x: x) list;
        in
        filter (k: length grouped.${k} > 1) (attrNames grouped);
      uniqueClusterField =
        field:
        let
          entries = map (k: {
            cluster = k;
            value = clusters.${k}.${field};
          }) clusterKeys;
          byVal = groupBy (e: toString e.value) entries;
        in
        concatMap (
          v:
          optional (length byVal.${v} > 1)
            "backup.garage.clusters.*.${field} '${v}' is shared by ${names (map (e: e.cluster) byVal.${v})}"
        ) (attrNames byVal);
    in
    optional (
      !(builtins.isInt garage.retentionDays && garage.retentionDays > 0)
    ) "backup.garage.retentionDays must be a positive integer"
    ++ optional (!nonEmptyStr garage.statusFile) "backup.garage.statusFile must be a non-empty string"
    ++ optional (
      !nonEmptyStr garage.cryptGenerator
    ) "backup.garage.cryptGenerator must be a non-empty string"
    ++ concatMap (
      k:
      let
        c = clusters.${k};
        label = "backup.garage.clusters.${k}";
        dupBuckets = duplicatesOf c.buckets;
        dupSkips = duplicatesOf c.skipBuckets;
        overlap = filter (b: elem b c.skipBuckets) c.buckets;
        badNonEmpty = filter (b: !elem b c.buckets) c.nonEmptyBuckets;
        badExcludeBuckets = filter (b: !elem b c.buckets) (attrNames c.excludes);
        badExcludePatterns = concatMap (
          b:
          let
            pats = c.excludes.${b};
          in
          optional (
            !(builtins.isList pats && pats != [ ] && builtins.all nonEmptyStr pats)
          ) "${label}.excludes.${b} must be a non-empty list of non-empty strings"
        ) (attrNames c.excludes);
      in
      concatMap (f: optional (!nonEmptyStr (c.${f} or null)) "${label}.${f} must be a non-empty string") [
        "name"
        "endpoint"
        "region"
        "keyName"
        "generatorName"
        "importSecret"
      ]
      ++ optional (!builtins.isBool (c.nasCopy or null)) "${label}.nasCopy must be a boolean"
      ++ optional (
        c.generatorName == garage.cryptGenerator
      ) "${label}.generatorName ('${c.generatorName}') collides with backup.garage.cryptGenerator"
      ++ optional (dupBuckets != [ ]) "${label}.buckets has duplicates: ${names dupBuckets}"
      ++ optional (dupSkips != [ ]) "${label}.skipBuckets has duplicates: ${names dupSkips}"
      ++ optional (
        overlap != [ ]
      ) "${label}: buckets appear in both buckets and skipBuckets: ${names overlap}"
      ++ optional (
        badNonEmpty != [ ]
      ) "${label}.nonEmptyBuckets lists buckets not in buckets: ${names badNonEmpty}"
      ++ optional (
        badExcludeBuckets != [ ]
      ) "${label}.excludes lists buckets not in buckets: ${names badExcludeBuckets}"
      ++ badExcludePatterns
    ) clusterKeys
    ++ concatMap uniqueClusterField [
      "name"
      "keyName"
      "generatorName"
      "importSecret"
    ];
in
if formatErrors != [ ] then
  formatErrors
else
  reservationErrors
  ++ poolErrors
  ++ inPoolErrors
  ++ metallbErrors
  ++ duplicateErrors
  ++ macErrors
  ++ layoutErrors
  ++ poolLayoutErrors
  ++ garageErrors
