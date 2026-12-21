# Who may use the Kubernetes API besides the nodes and the controllers
# (HOM-177).
#
#  - People log in with kubectl through Pocket ID (kubelogin, the public
#    client `kubernetes` in modules/taghmata/_tofunix/pharos/clients.nix).
#    The apiserver maps the `groups` claim with the prefix `oidc:`, and Pocket
#    ID puts the group's `name` in it, so the Pocket ID group k8s-admins
#    (modules/taghmata/_pocketid-groups.nix) arrives as `oidc:k8s-admins`.
#    Renaming that group locks its members out until this binding follows.
#  - Agents get a ServiceAccount, agent-readonly, with a long-lived token in
#    the Secret agent-readonly-token: read access everywhere except Secrets.
#    Deleting the Secret revokes the token at once; the next sync of this app
#    recreates it with a new one.
{ ... }: {
  nixidy.envs.prod.apps.kube-access =
    { ... }:
    let
      namespace = "kube-access";
      serviceAccount = "agent-readonly";
      tokenSecret = "${serviceAccount}-token";
      read = [
        "get"
        "list"
        "watch"
      ];
      toServiceAccount = [
        {
          kind = "ServiceAccount";
          name = serviceAccount;
          inherit namespace;
        }
      ];
    in
    {
      applications.kube-access = {
        inherit namespace;
        createNamespace = true;

        # The token controller fills in the Secret's data (token, ca.crt,
        # namespace) and a uid annotation; none of it is in the manifest, so
        # it must never count as drift.
        ignoreDifferences.Secret = {
          name = tokenSecret;
          inherit namespace;
          jsonPointers = [
            "/data"
            "/metadata/annotations/kubernetes.io~1service-account.uid"
          ];
        };

        resources = {
          clusterRoleBindings.oidc-k8s-admins-cluster-admin = {
            roleRef = {
              apiGroup = "rbac.authorization.k8s.io";
              kind = "ClusterRole";
              name = "cluster-admin";
            };
            subjects = [
              {
                apiGroup = "rbac.authorization.k8s.io";
                kind = "Group";
                name = "oidc:k8s-admins";
              }
            ];
          };

          # Nothing runs as it, so no pod ever mounts its token.
          serviceAccounts.${serviceAccount}.automountServiceAccountToken = false;

          # A token that lives until the Secret is deleted (agents keep it in
          # their kubeconfig, context taghmata-ro). The Secret has no data
          # here: the cluster writes the token into it.
          secrets.${tokenSecret} = {
            type = "kubernetes.io/service-account-token";
            metadata.annotations."kubernetes.io/service-account.name" = serviceAccount;
          };

          # The built-in `view`: read on namespaced objects in every
          # namespace, without Secrets, RBAC, or exec/port-forward/proxy.
          clusterRoleBindings."${serviceAccount}-view" = {
            roleRef = {
              apiGroup = "rbac.authorization.k8s.io";
              kind = "ClusterRole";
              name = "view";
            };
            subjects = toServiceAccount;
          };

          # What `view` leaves out but debugging the cluster needs: the
          # cluster-scoped kinds, and RBAC itself. Read only, and still no
          # Secrets (nor SopsSecrets, the encrypted ones).
          clusterRoles.agent-cluster-read.rules = [
            {
              apiGroups = [ "" ];
              resources = [
                "namespaces"
                "nodes"
                "persistentvolumes"
              ];
              verbs = read;
            }
            {
              apiGroups = [ "storage.k8s.io" ];
              resources = [
                "storageclasses"
                "csidrivers"
                "csinodes"
                "volumeattachments"
                "volumeattributesclasses"
              ];
              verbs = read;
            }
            {
              apiGroups = [ "snapshot.storage.k8s.io" ];
              resources = [
                "volumesnapshotclasses"
                "volumesnapshotcontents"
              ];
              verbs = read;
            }
            {
              apiGroups = [ "apiextensions.k8s.io" ];
              resources = [ "customresourcedefinitions" ];
              verbs = read;
            }
            {
              apiGroups = [ "apiregistration.k8s.io" ];
              resources = [ "apiservices" ];
              verbs = read;
            }
            {
              apiGroups = [ "admissionregistration.k8s.io" ];
              resources = [
                "mutatingwebhookconfigurations"
                "validatingwebhookconfigurations"
                "validatingadmissionpolicies"
                "validatingadmissionpolicybindings"
              ];
              verbs = read;
            }
            {
              apiGroups = [ "rbac.authorization.k8s.io" ];
              resources = [
                "clusterroles"
                "clusterrolebindings"
                "roles"
                "rolebindings"
              ];
              verbs = read;
            }
            {
              apiGroups = [ "networking.k8s.io" ];
              resources = [ "ingressclasses" ];
              verbs = read;
            }
            {
              apiGroups = [ "scheduling.k8s.io" ];
              resources = [ "priorityclasses" ];
              verbs = read;
            }
            {
              apiGroups = [ "node.k8s.io" ];
              resources = [ "runtimeclasses" ];
              verbs = read;
            }
            {
              apiGroups = [ "cert-manager.io" ];
              resources = [ "clusterissuers" ];
              verbs = read;
            }
            {
              apiGroups = [ "metrics.k8s.io" ];
              resources = [
                "nodes"
                "pods"
              ];
              verbs = read;
            }
          ];

          clusterRoleBindings.agent-cluster-read = {
            roleRef = {
              apiGroup = "rbac.authorization.k8s.io";
              kind = "ClusterRole";
              name = "agent-cluster-read";
            };
            subjects = toServiceAccount;
          };
        };
      };
    };
}
