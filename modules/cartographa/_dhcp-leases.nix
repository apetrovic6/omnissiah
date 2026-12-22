# The router's DHCP reservations for a chart: every host with a MAC in it, at
# its address, as `{ name; ip; mac; }` sorted by name. Machines in
# `pendingCutover` are left out, as self.lib.hosts leaves them out: they get
# no lease until their cutover publishes them (modules/litanies).
chart:
map
  (name: {
    inherit name;
    ip = chart.hosts.${name}.ip;
    mac = chart.macs.${name};
  })
  (builtins.filter (name: !builtins.elem name chart.pendingCutover) (builtins.attrNames chart.macs))
