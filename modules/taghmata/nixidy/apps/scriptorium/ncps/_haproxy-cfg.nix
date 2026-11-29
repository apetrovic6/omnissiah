# haproxy.cfg for ncps-redis-haproxy (./_redis-haproxy.nix): route every client
# connection to whichever Redis currently is the master.
#
# A function of the server list only, so the cluster and the NixOS VM test that
# proves the check semantics render the same file.
#
#   servers = [ { name = "ncps-redis-0"; address = "ncps-redis-0.ncps-redis-headless.ncps.svc.cluster.local:6379"; } ... ];
#
# The health check: AUTH (REDIS_PASSWORD from the container env; HAProxy
# expands ${...} inside double quotes, so the password never lands in the
# ConfigMap), PING, then INFO replication must show role:master AND at least one
# connected replica, in a single regex over the reply rather than two expects
# that would depend on how the receive buffer is shared between them.
#
# Why connected_slaves:[1-9]: a crashed master comes back from its AOF as a
# master (the OT entrypoint writes no replicaof) until Sentinel demotes it, which
# can take several seconds. With role:master alone HAProxy would mark it UP
# after `rise 2` and split new connections between two masters; the writes that
# land on the stale one are lost when it resyncs. A rebooted ex-master has no
# replicas, the real one has at least one. The cost: a few extra seconds after
# a promotion until Sentinel re-points a replica at the new master, and nothing
# is served if the master loses both replicas (two nodes gone, and with them
# Sentinel quorum).
#
# on-marked-down shutdown-sessions: when a server goes DOWN (demoted, crashed,
# or no longer has replicas), its open client sessions are cut, so pooled
# clients reconnect to the current master instead of writing into a replica
# (READONLY) or a stale master.
{ servers }:
let
  serverLines = builtins.concatStringsSep "\n" (map (s: "  server ${s.name} ${s.address}") servers);
in
''
  global
    log stdout format raw local0
    maxconn 1024

  # Cluster DNS from /etc/resolv.conf. The pods are addressed by their
  # StatefulSet DNS names, whose records exist only while the pod is Ready (the
  # operator's headless Service does not publish not-ready addresses), and whose
  # IP changes on every restart.
  resolvers k8s
    parse-resolv-conf
    resolve_retries 3
    timeout resolve 1s
    timeout retry   1s
    hold valid      10s
    hold obsolete   0s
    hold nx         5s

  defaults
    mode tcp
    log global
    option tcplog
    timeout connect 2s
    timeout check   2s
    # ncps keeps a go-redis connection pool with long-lived idle connections;
    # cutting them early only produces EOFs on the next use. Blocking reads
    # (Forgejo's queues, later) need this to exceed their block time too.
    timeout client  1h
    timeout server  1h
    option clitcpka
    option srvtcpka

  frontend redis
    bind :6379
    default_backend redis_master

  backend redis_master
    option tcp-check
    tcp-check connect
    tcp-check send "AUTH ''${REDIS_PASSWORD}\r\n"
    tcp-check expect string +OK
    tcp-check send "PING\r\n"
    tcp-check expect string +PONG
    # INFO and QUIT in one send: Redis answers both and closes the connection,
    # which makes the regex verdict final at once. Sent apart, a reply that does
    # not match (a replica, a master without replicas) only fails when
    # `timeout check` runs out, because rstring keeps waiting for more data;
    # that doubled the time to notice a demotion in the VM test.
    tcp-check send "INFO replication\r\nQUIT\r\n"
    tcp-check expect rstring "role:master(.|\\r|\\n)*connected_slaves:[1-9]"
    default-server check inter 1s fall 2 rise 2 resolvers k8s init-addr none resolve-prefer ipv4 on-marked-down shutdown-sessions
  ${serverLines}

  frontend stats
    mode http
    bind :8404
    monitor-uri /healthz
    http-request use-service prometheus-exporter if { path /metrics }
''
