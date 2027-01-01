# Every app that logs in through Pocket ID (../patterns/clients.nix). The
# public clients of the products are declared by ../fabricata.nix.
{ noosphere, ... }:
let
  inherit (noosphere) domain;
  inherit (import ../../../cartographa/_cartographa.nix) hosts lab titanUI;
in
{
  pharos.clients = {
    # The Hermes dashboard on ryza (modules/rites/hermes.nix), outside the
    # cluster: public, so no secret has to reach the machine, and admins only,
    # since the dashboard drives an agent with a shell.
    hermes = {
      name = "Hermes";
      url = "https://hermes.${domain}";
      callbacks = [ "/auth/callback" ];
      groups = [ "admin" ];
      public = true;
      clientId = "hermes";
    };

    # Incus grants OIDC users full control without an external authorizer.
    # Restrict the public PKCE client at Pocket ID, not only in the UI.
    incus_titan = {
      name = "Incus (titan)";
      url = "https://${hosts.titan.ip}:${toString titanUI.port}";
      callbacks = [ "/oidc/callback" ];
      groups = [ "admin" ];
      public = true;
      inherit (titanUI) clientId;
    };

    argocd = {
      name = "ArgoCD";
      url = "https://argocd.${domain}";
      callbacks = [
        "/auth/callback"
        # The Argo CD app's SSO login returns here.
        "argocd://auth/callback"
      ];
      groups = [ "argocd_admins" ];
      secret = {
        name = "argo-oidc";
        namespace = "argocd";
        labels."app.kubernetes.io/part-of" = "argocd";
      };
    };

    # The argocd CLI (`argocd login --sso`) and the Argo CD mobile app's
    # native login: public PKCE, no secret on the laptop or phone. Argo CD
    # accepts its tokens through `cliClientID` in modules/stc/_taghmata.nix.
    argocd-cli = {
      name = "ArgoCD CLI";
      url = "https://argocd.${domain}";
      callbacks = [
        "http://localhost:8085/auth/callback"
        "argocd://auth/callback"
      ];
      groups = [ "argocd_admins" ];
      public = true;
      clientId = "argocd-cli";
    };

    # kubectl through kubelogin (`kubectl oidc-login`), HOM-177: public PKCE,
    # no secret on the workstation. The callbacks are kubelogin's defaults
    # (it tries 8000, then 18000). The apiserver takes the tokens with
    # audience `kubernetes` and maps `groups` with the `oidc:` prefix; the
    # cluster-admin binding is in the nixidy app kube-access.
    kubernetes = {
      name = "Kubernetes";
      url = "https://k8s.omnissiah.internal:6443";
      callbacks = [
        "http://localhost:8000"
        "http://localhost:18000"
      ];
      groups = [ "k8s_admins" ];
      public = true;
      clientId = "kubernetes";
    };

    karakeep = {
      name = "karakeep";
      url = "https://karakeep.${domain}";
      callbacks = [ "/api/auth/callback/custom" ];
      secret = {
        namespace = "karakeep";
        idKey = "OAUTH_CLIENT_ID";
        secretKey = "OAUTH_CLIENT_SECRET";
      };
    };

    # The cluster forge.
    forgejo = {
      name = "forgejo";
      url = "https://forge.${domain}";
      callbacks = [ "/user/oauth2/Pocket%20ID/callback" ];
      secret = {
        namespace = "forgejo";
        idKey = "key";
        secretKey = "secret";
      };
    };

    # The cerberus forge, which takes its credentials from a clan var.
    forgejo_nix = {
      name = "Forgejo";
      url = "https://forge.${lab.domain}";
      callbacks = [ "/user/oauth2/Pocket%20ID/callback" ];
    };

    garage_main_ui = {
      name = "garage-main-ui";
      # The Garage admin UI: administrators only. garage-ui maps the Admin
      # group to its admin role; nobody else needs a session at all.
      groups = [ "admin" ];
      url = "https://ui.main.garage.${domain}";
      callbacks = [ "/auth/oidc/callback" ];
      secret = {
        name = "garage-main-ui-oidc-secret";
        namespace = "garage-operator";
      };
    };

    garage_backup_ui = {
      name = "garage-backup-ui";
      # The Garage admin UI: administrators only. garage-ui maps the Admin
      # group to its admin role; nobody else needs a session at all.
      groups = [ "admin" ];
      url = "https://ui.backup.garage.${domain}";
      callbacks = [ "/auth/oidc/callback" ];
      secret = {
        name = "garage-backup-ui-oidc-secret";
        namespace = "garage-operator";
      };
    };

    # Single sign-on for web apps through oauth2-proxy (nixidy app sso). No
    # `groups` here on purpose: every Pocket ID user may get a session, and
    # each Ingress decides who gets in (`sso.groups` in the ingress helper,
    # required there). A client-level group would lock everyone else out of
    # every app. Its Secret lands in namespace sso: apply after ArgoCD has
    # created it.
    sso = {
      name = "SSO";
      url = "https://auth.${domain}";
      callbacks = [ "/oauth2/callback" ];
      secret = {
        name = "sso-oidc";
        namespace = "sso";
      };
    };

    pangolin = {
      name = "pangolin";
      url = "https://${lab.domain}";
      callbacks = [ "/auth/idp/1/oidc/callback" ];
    };

    audiobookshelf = {
      name = "Audiobookshelf";
      url = "https://audiobookshelf.${lab.domain}";
      callbacks = [
        "/auth/openid/callback"
        "/auth/openid/mobile-redirect"
      ];
      groups = [ "users" ];
    };

    # Aurral (yarr namespace) reads the keys as OIDC_CLIENT_ID/SECRET through
    # envFrom. The Aurral Pocket app signs in through this same callback:
    # Aurral finishes the login and hands it back to the app itself.
    aurral = {
      name = "Aurral";
      url = "https://aurral.${domain}";
      callbacks = [ "/sso/callback" ];
      groups = [ "users" ];
      secret = {
        namespace = "yarr";
        idKey = "OIDC_CLIENT_ID";
        secretKey = "OIDC_CLIENT_SECRET";
      };
    };

    # AdventureLog keeps its own accounts too. Its callback contains the client
    # ID, so that is fixed (apps/cogitator/adventurelog, `oidcClientId`).
    adventurelog = {
      name = "AdventureLog";
      url = "https://adventurelog.${domain}";
      callbacks = [ "/accounts/oidc/adventurelog/login/callback/" ];
      groups = [ "users" ];
      clientId = "adventurelog";
      secret.namespace = "adventurelog";
    };

    # KitchenOwl keeps its own accounts too. The second callback is the phone
    # apps' (one slash: RFC 8252's form, KitchenOwl's default).
    kitchenowl = {
      name = "KitchenOwl";
      url = "https://kitchenowl.${domain}";
      callbacks = [
        "/signin/redirect"
        "kitchenowl:/signin/redirect"
      ];
      groups = [ "users" ];
      secret.namespace = "kitchenowl";
    };

    # Kaneo keeps its own accounts too.
    kaneo = {
      name = "Kaneo";
      url = "https://kaneo.${domain}";
      callbacks = [ "/api/auth/oauth2/callback/custom" ];
      groups = [ "users" ];
      secret.namespace = "kaneo";
    };

    # Anchor's phone apps log in with the web app's client, so it is public (PKCE,
    # no secret). The second callback is theirs.
    anchor = {
      name = "Anchor";
      url = "https://anchor.${domain}";
      callbacks = [
        "/api/auth/oidc/callback"
        "anchor://oidc/callback"
      ];
      groups = [ "users" ];
      public = true;
      clientId = "anchor";
    };
  };

  # The cerberus forge reads its secret from the clan var cerberus/forgejo-oidc, not
  # from a Kubernetes Secret. Export it so the var is set from tofu instead of
  # being typed in: a hand-copied value that never matched Pocket ID broke the
  # cerberus SSO (found 2026-12-11). The client id is exported the same way
  # (it is public, so not sensitive). docs/manual.md "Pocket ID" has the command.
  output.forgejo_nix_client_secret = {
    value = "\${pocketid_client.forgejo_nix.client_secret}";
    sensitive = true;
  };

  output.forgejo_nix_client_id = {
    value = "\${pocketid_client.forgejo_nix.id}";
  };
}
