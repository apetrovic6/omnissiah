# Forgejo repositories and their push mirrors.
#
#   scriptorium.repos.sabnzbd-tui = {
#     description = "TUI for SABnzbd";
#     mirrors.github.remote_address = "https://github.com/apetrovic6/sabnzbd-tui";
#   };
#
# declares `forgejo_repository.sabnzbd-tui` and
# `forgejo_repository_push_mirror.sabnzbd-tui-github`. Every repository gets the same
# settings: pull requests, actions and issues; public unless `private`.
{
  config,
  lib,
  ...
}:
let
  inherit (lib) mkOption types;
  inherit (import ../../../cartographa/_cartographa.nix) lab;
  cfg = config.scriptorium;
  # `ref` does not cover providers, so the alias is spelled out.
  onForge = forge: lib.optionalAttrs (forge == "cerberus") { provider = "forgejo.cerberus"; };
in
{
  options.scriptorium = {
    owner = mkOption {
      type = types.str;
      default = "manjo";
      description = "The Forgejo user that owns the repositories.";
    };
    repos = mkOption {
      default = { };
      description = "Repositories, by name.";
      type = types.attrsOf (
        types.submodule (
          { name, ... }:
          {
            options = {
              name = mkOption {
                type = types.str;
                default = name;
                description = ''
                  The repository's name, if it isn't the key: two forges can both
                  have a repository of the same name.
                '';
              };
              forge = mkOption {
                type = types.enum [
                  "noosphere"
                  "cerberus"
                ];
                default = "noosphere";
                description = "forge.noosphere.uk (the cluster) or forge.${lab.domain} (cerberus).";
              };
              org = mkOption {
                type = types.nullOr types.raw;
                default = null;
                # A bare `ref.forgejo_organization.<org>` means its name.
                apply = org: if builtins.isAttrs org && org ? name then org.name else org;
                description = ''
                  The organisation that owns the repository, as a name or
                  `ref.forgejo_organization.<org>` (which also orders the
                  repository after the organisation); null means the
                  provider's user (`owner`). Set it only when creating the
                  repository: the provider may replace a repository whose owner
                  changes, which deletes it.
                '';
              };
              description = mkOption { type = types.str; };
              private = mkOption {
                type = types.bool;
                default = false;
                description = ''
                  Hide the repository. Under `owner` that also means no CI: the
                  dispatcher's token for that account sees public repositories
                  only. In the organisation monolith-softworks CI works.
                '';
              };
              defaultBranch = mkOption {
                type = types.str;
                default = "master";
              };
              mirrors = mkOption {
                type = types.attrsOf types.raw;
                default = { };
                description = ''
                  Push mirrors, by suffix of the resource name. Each is the mirror
                  resource itself and needs `remote_address`; the owner, repository,
                  sync on commit and SSH are filled in and can be overridden.
                '';
              };
            };
          }
        )
      );
    };
  };

  config.resource = {
    forgejo_repository = lib.mapAttrs (
      _: repo:
      {
        inherit (repo) name description private;
        default_branch = repo.defaultBranch;
        has_pull_requests = true;
        has_actions = true;
        has_issues = true;
      }
      // lib.optionalAttrs (repo.org != null) { owner = repo.org; }
      // onForge repo.forge
    ) cfg.repos;

    forgejo_repository_push_mirror = lib.concatMapAttrs (
      name: repo:
      lib.mapAttrs' (
        suffix: mirror:
        lib.nameValuePair "${name}-${suffix}" (
          {
            owner = if repo.org != null then repo.org else cfg.owner;
            repository = repo.name;
            sync_on_commit = true;
            use_ssh = true;
          }
          // onForge repo.forge
          // mirror
        )
      ) repo.mirrors
    ) cfg.repos;
  };
}
