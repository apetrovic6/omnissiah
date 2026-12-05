# Eval check for the HOM-64 review loop's security-relevant config (README "Hermes review loop").
# Runs as the flake check checks.x86_64-linux.hermes-review-loop. Only evaluates; the package build
# runs the behavioural tests (_hermes-review-loop/test_review_loop.py).
{ ryza, cerberus }:
let
  inherit (ryza.pkgs) lib;
  extend = module: (ryza.extendModules { modules = [ module ]; }).config;
  failed = module: map (a: a.message) (builtins.filter (a: !a.assertion) (extend module).assertions);
  hermes = ryza.config.services.imperium.hermes;
  rl = ryza.config.system.build.hermesReviewLoop;
  secrets = {
    cerberus = "/run/secrets/test/review-cerberus";
    noosphere = "/run/secrets/test/review-noosphere";
  };
  # The listener as the later PR will turn it on, with dummy secret paths.
  receiver = extend {
    services.imperium.hermes.reviewLoop.receiver = {
      enable = true;
      secretFiles = secrets;
    };
  };
  rlOn = receiver.system.build.hermesReviewLoop;
  webhook = rlOn.webhook;
  routes = webhook.extra.routes;
  events = [
    "pull_request_approved"
    "pull_request_rejected"
    "pull_request_comment"
  ];
  firewall = receiver.networking.firewall.extraCommands;
  rules = lib.filter (lib.hasInfix "hermes-review-webhook") (lib.splitString "\n" firewall);
  sources = with ryza.config.services.imperium.hermes.reviewLoop.receiver; allowedSources;
  refused = {
    autoApprove = {
      module.services.imperium.hermes.reviewLoop.autoApprove = true;
      expect = "no auto lane";
    };
    sharedSecret = {
      module.services.imperium.hermes.reviewLoop.receiver = {
        enable = true;
        secretFiles = {
          cerberus = "/same";
          noosphere = "/same";
        };
      };
      expect = "one distinct file per forge";
    };
    openPort = {
      module = { lib, ... }: {
        services.imperium.hermes.reviewLoop.receiver = {
          enable = true;
          secretFiles = secrets;
          allowedSources = lib.mkForce [ ];
        };
      };
      expect = "no open port";
    };
  };
  missed = lib.filterAttrs (
    _: case: !lib.any (lib.hasInfix case.expect) (failed case.module)
  ) refused;
  gateway = ryza.config.systemd.services.hermes-gateway;
  tmp = ryza.config.systemd.tmpfiles.settings.hermes-review-loop."/run/hermes-review-loop".d;
  # ntfy: a dedicated write-only publisher on one topic, the phone read-only, each host its own half.
  reviewVarCerberus = cerberus.config.clan.core.vars.generators."ntfy-hermes-review";
  reviewVarRyza = ryza.config.clan.core.vars.generators."ntfy-hermes-review";
  ntfy = cerberus.config.services.ntfy-sh;
  compose = cerberus.config.systemd.services.ntfy-auth-compose;
  check = cond: msg: lib.assertMsg cond "hermes-review-loop: ${msg}";
in
assert check (
  !hermes.reviewLoop.autoApprove && rl.config.auto_approve == false
) "autoApprove must be false";
assert check (missed == { }) "guard not enforced for: ${toString (lib.attrNames missed)}";
assert check (rl.webhook == null) "the listener must stay off on ryza until the hooks PR";
assert check (
  rl.profileSettings._nixos_plugins == [ "review-loop" ]
  && rl.profileSettings.plugins.entries.review-loop.allow_gateway_injection
) "the coder plugin must be enabled with injection consent";
assert check (
  gateway.environment.HERMES_REVIEW_LOOP_CONFIG == "${rl.configFile}"
) "the gateway must read the store config";
assert check (
  tmp.user == "root" && tmp.group == "root" && tmp.mode == "0755"
) "the pause dir must be root-owned and not writable by the gateway";
assert check (rl.config.pause_file == "/run/hermes-review-loop/pause") "pause file path";
assert check (lib.all (
  forge: lib.all (repo: lib.hasPrefix "!" repo.room) (lib.attrValues forge.repos)
) (lib.attrValues rl.config.forges)) "only Matrix-origin projects (with a room) are served";
assert check (
  webhook.enabled
  && webhook.extra.nixos_review_loop == true
  && webhook.extra.host == "192.168.1.45"
  && webhook.extra.port == 8644
  && !(webhook.extra ? secret)
) "listener: managed, explicit IPv4 bind, no global secret";
assert check (
  lib.attrNames routes == [
    "nixos-review-cerberus"
    "nixos-review-noosphere"
  ]
) "exactly the two static routes";
assert check (lib.all (
  name:
  let
    route = routes.${name};
  in
  route.queue_only == "review-loop"
  && route.profile == "coder"
  && !(route ? secret)
  && route.events == events
  && route.deliver == "log"
  && route.secret_file == secrets.${lib.removePrefix "nixos-review-" name}
) (lib.attrNames routes)) "routes: queue-only, coder, per-forge secret files, review events only";
assert check (
  lib.length rules == lib.length sources
  && lib.all (ip: lib.any (lib.hasInfix "-d 192.168.1.45 --dport 8644 -s ${ip}/32 ") rules) sources
) "the listener port is open to the forge sources only";
assert check (
  lib.hasInfix "NTFY_AUTH_ACCESS='hermes-review:hermes-review-approvals:wo,apetrovic:hermes-review-approvals:ro'" reviewVarCerberus.script
  && !(lib.hasInfix "homelab-alerts" reviewVarCerberus.script)
) "ntfy ACL: publisher write-only and phone read-only on hermes-review-approvals only";
assert check (
  !reviewVarCerberus.files.publisher-token.deploy
  && reviewVarCerberus.files."server.env".deploy
  && reviewVarRyza.files.publisher-token.deploy
  && !reviewVarRyza.files."server.env".deploy
) "each host gets only its half of ntfy-hermes-review";
assert check (
  ntfy.environmentFile == "/run/ntfy-auth/ntfy.env"
  &&
    lib.hasInfix cerberus.config.clan.core.vars.generators."ntfy-access".files."ntfy.env".path
      compose.serviceConfig.ExecStart
  && lib.hasInfix reviewVarCerberus.files."server.env".path compose.serviceConfig.ExecStart
  && lib.elem "ntfy-sh.service" compose.requiredBy
) "cerberus composes both vars into one EnvironmentFile before ntfy-sh";
{
  inherit (rl) config;
  listener = webhook;
  firewall = rules;
}
