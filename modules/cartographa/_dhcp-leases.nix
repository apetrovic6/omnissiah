# The router's DHCP reservations for a chart: every host with a `mac`, at
# its address, as `{ name; ip; mac; }` sorted by name. Machines in
# `pendingCutover` are left out, as self.lib.hosts leaves them out: they get
# no lease until their cutover publishes them (modules/litanies).
chart:
map
  (name: {
    inherit name;
    ip = chart.hosts.${name}.ip;
    mac = chart.hosts.${name}.mac;
  })
  (
    builtins.filter (name: chart.hosts.${name} ? mac && !builtins.elem name chart.pendingCutover) (
      builtins.attrNames chart.hosts
    )
  )
