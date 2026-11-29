# Password of the ncps-redis RedisReplication (apps/scriptorium/ncps/_redis.nix).
#
# One key, `password`: the operator reads it through
# kubernetesConfig.redisSecret for requirepass/masterauth on every Redis pod
# and for the Sentinels' auth towards the master. Hex, so it needs no escaping
# when it later goes into a redis:// URL for ncps.
#
#   clan vars generate terra --generator ncps-redis-password
{ self, ... }:
{
  flake.nixosModules.reliquary =
    { pkgs, ... }:
    {
      clan.core.vars.generators = self.lib.mkSopsGenerators pkgs {
        ncps-redis-password = {
          namespace = "ncps";
          random.secret = "-hex 32";
          data.password = "$secret";
        };
      };
    };
}
