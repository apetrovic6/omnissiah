# The apiserver's audit policy (HOM-79): who changed what, who opened a shell,
# who read a Secret. The first matching rule wins. Only `None` and `Metadata`
# are used: `Request` and `RequestResponse` would write Secret contents into the
# logs. checks.rke2-audit-policy runs an apiserver with this policy.
let
  drop = rule: { level = "None"; } // rule;
  log = rule: { level = "Metadata"; } // rule;
  read = [
    "get"
    "list"
    "watch"
  ];
in
{
  apiVersion = "audit.k8s.io/v1";
  kind = "Policy";
  # One line per request; exec and the like also get one when they start.
  omitStages = [ "RequestReceived" ];
  rules = [
    # Heartbeats: three quarters of all writes.
    (drop {
      resources = [
        {
          group = "coordination.k8s.io";
          resources = [ "leases" ];
        }
        {
          group = "";
          resources = [ "events" ];
        }
        { group = "events.k8s.io"; }
      ];
    })
    # Questions, not changes.
    (drop {
      resources = [
        { group = "authentication.k8s.io"; }
        { group = "authorization.k8s.io"; }
      ];
    })
    # Kubelets reporting status and fetching their pods' tokens.
    (drop {
      userGroups = [ "system:nodes" ];
      resources = [
        {
          group = "";
          resources = [
            "nodes/status"
            "pods/status"
            "serviceaccounts/token"
          ];
        }
      ];
    })
    # A way into a pod. Some clients open these with GET, so before the reads.
    (log {
      resources = [
        {
          group = "";
          resources = [
            "pods/attach"
            "pods/exec"
            "pods/portforward"
            "pods/proxy"
            "services/proxy"
          ];
        }
      ];
    })
    # Who read a Secret: the name, never the content. Not the cluster's own parts.
    (drop {
      userGroups = [ "system:nodes" ];
      verbs = read;
    })
    (drop {
      users = [
        "system:apiserver"
        "system:kube-controller-manager"
      ];
      verbs = read;
    })
    (log {
      verbs = [
        "get"
        "list"
      ];
      resources = [
        {
          group = "";
          resources = [ "secrets" ];
        }
      ];
    })
    (drop { verbs = read; })
    # Health checks, discovery and metrics.
    (drop { nonResourceURLs = [ "*" ]; })
    (log { })
  ];
}
