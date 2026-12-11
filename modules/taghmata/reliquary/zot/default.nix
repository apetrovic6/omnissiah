# The CI push credential for the Zot trial registry (HOM-121).
#
# Zot authenticates against an htpasswd file (bcrypt only). One push user, `ci`,
# is minted here so the password is never written into git: the generator's
# output is a sops-encrypted SopsSecret that sops-secrets-operator turns into the
# Secret `zot-push-auth` in namespace `zot`. The Zot app mounts its `htpasswd`
# key at /etc/zot/htpasswd; `username`/`password` are there for the owner (or a
# later CI hook) to read with `clan vars get` / `kubectl get secret`.
#
# Imported by the taghmata servers (stc/taghmata.nix imports nixosModules.reliquary),
# so `clan vars generate terra --generator zot-push-auth` creates it. Anonymous
# access is off: the Zot config has no anonymousPolicy, only this user.
{ self, ... }: {
  flake.nixosModules.reliquary = { pkgs, ... }: {
    clan.core.vars.generators = self.lib.mkSopsGenerators pkgs {
      zot-push-auth = {
        namespace = "zot";
        # Hex so nothing in it needs quoting in an htpasswd line or a URL.
        random.password = "-hex 32";
        setup = ''
          htpwd="$(htpasswd -nbB ci "$password")"
        '';
        data = {
          username = "ci";
          password = "$password";
          htpasswd = "$htpwd";
        };
        # htpasswd comes from apache httpd utils.
        runtimeInputs = [ pkgs.apacheHttpd ];
      };
    };
  };
}
