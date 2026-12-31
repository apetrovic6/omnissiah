# forge.noosphere.uk, the cluster forge: its organisation, its repositories and
# where each is mirrored (./../patterns/repos.nix).
{
  config,
  lib,
  noosphere,
  ref,
  relic,
  vars,
  ...
}:
let
  inherit (config.scriptorium) owner;
  bot = "hermes";
  passwordCredential = "tofunix-hermes-noosphere-password";
  manageBot = builtins.pathExists (vars.shared passwordCredential passwordCredential);
  # The checks a pull request into master must pass, by repo; none if not listed.
  # Each is `<workflow> / <job> (<event>)`: renaming a job means changing it here
  # too, or no pull request can be merged.
  requiredChecks.auspex = [
    "ci / ci-pure-check (pull_request)"
    "ci / ci-pure-test (pull_request)"
    "ci / ci-impure (pull_request)"
  ];
  # Explicit upstream read grants, one repo each, listed in ./_hermes-repos.nix
  # (plain data, also read by the Glance Hermes card). Once the fork token
  # exists, each also gets its hermes/<repo> fork.
  #
  # lustrum (was vir): the repo, its grant and the fork existed before they were
  # declared and were adopted, not recreated (233 is the fork's repo ID):
  #   nix run .#tofunix -- import forgejo_repository.vir manjo/vir
  #   nix run .#tofunix -- import gitea_repository_collaborator.vir-hermes-noosphere manjo/vir/hermes
  #   nix run .#tofunix -- import gitea_fork.vir-noosphere 233
  hermesRepoData = (import ./_hermes-repos.nix).noosphere;
  hermesRepos = map (r: r.repo) hermesRepoData;
  # The data file's literal owners must be what tofunix grants on: `owner`
  # for a repo with no `org`, else the declared organization of that name.
  ownersMatchData = lib.assertMsg (lib.all
    (
      r:
      let
        org = (config.scriptorium.repos.${r.repo} or { }).org or null;
      in
      if r.owner == owner then
        org == null
      else
        org == ref.forgejo_organization.${r.owner}.name
        && (config.resource.forgejo_organization.${r.owner}.name or null) == r.owner
    )
    hermesRepoData
  ) "forge-noosphere.nix: an owner in _hermes-repos.nix noosphere is not the one tofunix grants on";
  # glance-reader: a restricted, non-admin account that only reads the repos
  # Hermes works on (the same list), for the Glance Homelab Hermes card. Its
  # token is minted below, logged in as glance-reader with the generated
  # password, and goes straight into a Secret in the glance namespace.
  #
  # First apply: the provider logs in when it is configured, so create the
  # account alone first:
  #   nix run .#tofunix -- apply -target=gitea_user.glance_reader_noosphere
  reader = "glance-reader";
  readerCredential = "tofunix-glance-reader-noosphere-password";
  manageReader = builtins.pathExists (vars.shared readerCredential readerCredential);
  forkCredential = "tofunix-hermes-noosphere-forks";
  manageForks = manageBot && builtins.pathExists (vars.shared forkCredential forkCredential);
  # The upstream owner: the repo's org (scriptorium.repos.<repo>.org) or manjo.
  upstreamOwner =
    repo:
    let
      org = (config.scriptorium.repos.${repo} or { }).org or null;
    in
    if org != null then org else owner;
  # review-bot posts the automatic PR reviews from ryza
  # (machines/ryza/ocr-reviewer.nix), here as on forge.ugalabugala.org
  # (./forge-cerberus.nix), with the same password: the shared
  # `ocr-review-bot` var, so ryza logs in to both with one file. Restricted
  # and read only: it sees just the repos granted here. Owner: the repo's org,
  # else manjo (upstreamOwner); keep the ryza `repos` list the same.
  reviewBot = "review-bot";
  manageReviewBot = builtins.pathExists (vars.shared "ocr-review-bot" "ocr-review-bot");
  reviewRepos = [
    "lustrum"
    "auspex"
    "tally"
    "inanna"
    "mushroom-farmer"
    "macropad"
    "sabnzbd-tui"
    "logios"
  ];
in
{
  reliquary.hermes_noosphere_password = lib.mkIf manageBot {
    generator = passwordCredential;
  };

  resource.gitea_user =
    lib.optionalAttrs manageBot {
      hermes_noosphere = {
        provider = "gitea.noosphere";
        username = bot;
        login_name = bot;
        email = "hermes@forge.${noosphere.domain}";
        password = relic "hermes_noosphere_password" "password";
        # Unrestricted for "Approve always", as on cerberus (forge-cerberus.nix).
        restricted = false;
        admin = false;
        active = true;
        # Caps its forks too: the forge sets ALLOW_FORK_WITHOUT_MAXIMUM_LIMIT =
        # false (nixidy apps/scriptorium/forgejo).
        max_repo_creation = builtins.length hermesRepos;
        allow_create_organization = false;
        allow_git_hook = false;
        allow_import_local = false;
        send_notification = false;
        must_change_password = false;
        lifecycle.ignore_changes = [ "password" ];
      };
    }
    // lib.optionalAttrs manageReader {
      glance_reader_noosphere = {
        provider = "gitea.noosphere";
        username = reader;
        login_name = reader;
        email = "glance-reader@forge.${noosphere.domain}";
        password = relic "glance_reader_noosphere_password" "password";
        # Restricted: it sees only the repositories it is a collaborator of.
        restricted = true;
        admin = false;
        active = true;
        max_repo_creation = 0;
        allow_create_organization = false;
        allow_git_hook = false;
        allow_import_local = false;
        send_notification = false;
        must_change_password = false;
        lifecycle.ignore_changes = [ "password" ];
      };
    }
    // lib.optionalAttrs manageReviewBot {
      review_bot_noosphere = {
        provider = "gitea.noosphere";
        username = reviewBot;
        login_name = reviewBot;
        email = "review-bot@forge.${noosphere.domain}";
        # Defined in ./forge-cerberus.nix (generator ocr-review-bot).
        password = relic "review_bot_password" "password";
        restricted = true;
        admin = false;
        active = true;
        max_repo_creation = 0;
        allow_create_organization = false;
        allow_git_hook = false;
        allow_import_local = false;
        send_notification = false;
        must_change_password = false;
        lifecycle.ignore_changes = [ "password" ];
      };
    };

  # The master rule the CI dispatcher requires before it trusts a repo's
  # default-branch runs (docs/manual.md "Precondition for `trust.repos`"): merges and
  # pushes by manjo alone, no teams, no unprotected files. Keep this list
  # equal to the noosphere-user pool's trust.repos in
  # modules/rites/forgejo-runner-ephemeral.nix; a repo listed there without
  # its rule here just stays untrusted. Hermes has read access and pushes
  # to its forks, so it needs no push rights.
  # A rule that already exists (made by hand) must be imported once:
  #   nix run .#tofunix -- import gitea_repository_branch_protection.<repo> manjo/<repo>/master
  # Required checks gate pull request merges only, not the owner's pushes;
  # see the omnissiah rule in ./forge-cerberus.nix.
  resource.gitea_repository_branch_protection =
    lib.genAttrs [ "auspex" "mushroom-farmer" "logios" ]
      (repo: {
        provider = "gitea.noosphere";
        name = repo;
        username = owner;
        rule_name = "master";
        # Forgejo's CanUserPush denies even the owner when pushes are disabled,
        # so pushes stay enabled for the owner only.
        enable_push = true;
        push_whitelist_users = [ owner ];
        merge_whitelist_users = [ owner ];
        required_approvals = 0;
        status_check_patterns = requiredChecks.${repo} or [ ];
        depends_on = lib.optional (config.scriptorium.repos ? ${repo}) "forgejo_repository.${repo}";
      });

  resource.gitea_repository_collaborator =
    assert ownersMatchData;
    lib.optionalAttrs manageBot (
      builtins.listToAttrs (
        map (
          repo:
          lib.nameValuePair "${repo}-hermes-noosphere" {
            provider = "gitea.noosphere";
            owner = upstreamOwner repo;
            inherit repo;
            # A repo declared here must exist before it can be granted.
            depends_on = lib.optional (config.scriptorium.repos ? ${repo}) "forgejo_repository.${repo}";
            inherit (ref.gitea_user.hermes_noosphere) username;
            permission = "read";
          }
        ) hermesRepos
      )
    )
    // lib.optionalAttrs manageReader (
      builtins.listToAttrs (
        map (
          repo:
          lib.nameValuePair "${repo}-glance-reader" {
            provider = "gitea.noosphere";
            owner = upstreamOwner repo;
            inherit repo;
            depends_on = lib.optional (config.scriptorium.repos ? ${repo}) "forgejo_repository.${repo}";
            inherit (ref.gitea_user.glance_reader_noosphere) username;
            permission = "read";
          }
        ) hermesRepos
      )
    )
    # Read only: enough to fetch PRs and post reviews.
    // lib.optionalAttrs manageReviewBot (
      builtins.listToAttrs (
        map (
          repo:
          lib.nameValuePair "${repo}-review-bot-noosphere" {
            provider = "gitea.noosphere";
            owner = upstreamOwner repo;
            inherit repo;
            depends_on = [
              "gitea_user.review_bot_noosphere"
            ]
            ++ lib.optional (config.scriptorium.repos ? ${repo}) "forgejo_repository.${repo}";
            inherit (ref.gitea_user.review_bot_noosphere) username;
            permission = "read";
          }
        ) reviewRepos
      )
    );

  reliquary.glance_reader_noosphere_password = lib.mkIf manageReader {
    generator = readerCredential;
  };
  # Logs in as glance-reader (basic auth) only to mint its token. Configuring
  # it fails until the account exists, hence the targeted first apply.
  provider.gitea.glance_reader = lib.mkIf manageReader {
    inherit (config.provider.gitea.noosphere) base_url;
    username = reader;
    password = relic "glance_reader_noosphere_password" "password";
  };
  # read:repository only; the restricted account's read grants bound it to
  # Hermes's repos (pulls, Actions tasks). Forgejo access tokens carry no
  # expiry (neither its API nor this resource has one), unlike DevZero's.
  resource.gitea_token = lib.optionalAttrs manageReader {
    glance-reader-noosphere = {
      provider = "gitea.glance_reader";
      depends_on = map (repo: "gitea_repository_collaborator.${repo}-glance-reader") hermesRepos;
      name = "glance-hermes-card";
      scopes = [ "read:repository" ];
    };
  };
  # Straight from state into the glance namespace (like the Pocket ID client
  # secrets, ../pharos/clients.nix). The Glance Deployment reads it through
  # envFrom (optional); the key is the variable the Hermes card interpolates.
  # glance's createNamespace makes the namespace; ArgoCD does not track or
  # prune this Secret.
  resource.kubernetes_secret_v1 = lib.optionalAttrs manageReader {
    glance-forgejo-noosphere = {
      metadata = {
        name = "glance-forgejo-noosphere";
        namespace = "glance";
      };
      data.GLANCE_NOOSPHERE_FORGE_TOKEN = "\${gitea_token.glance-reader-noosphere.token}";
    };
  };

  # Forks are created as hermes, with an operator-only hermes PAT that never
  # reaches Stygies. Omit the alias and the forks together until it exists.
  reliquary.hermes_noosphere_fork_secrets = lib.mkIf manageForks {
    generator = forkCredential;
  };
  provider.gitea.hermes-noosphere = lib.mkIf manageForks {
    inherit (config.provider.gitea.noosphere) base_url;
    token = relic "hermes_noosphere_fork_secrets" "forgejo_token";
  };
  resource.gitea_fork = lib.optionalAttrs manageForks (
    builtins.listToAttrs (
      map (
        repo:
        lib.nameValuePair "${repo}-noosphere" {
          provider = "gitea.hermes-noosphere";
          depends_on = [ "gitea_repository_collaborator.${repo}-hermes-noosphere" ];
          owner = upstreamOwner repo;
          inherit repo;
          lifecycle.prevent_destroy = true;
        }
      ) hermesRepos
    )
  );

  resource.forgejo_organization.monolith-softworks = {
    name = "monolith-softworks";
    full_name = "Monolith Softworks";
  };

  scriptorium.repos = {
    inanna = {
      org = ref.forgejo_organization.monolith-softworks.name;
      description = "portfolio tracker";
    };

    tally = {
      org = ref.forgejo_organization.monolith-softworks.name;
      description = "tally";
    };

    # The Rust rewrite. The key `nopresh` is the Go version, manjo/nopresh on
    # forge.ugalabugala.org (./forge-cerberus.nix); renaming that key would
    # delete that repository.
    # Goes public before users move to it, because the AGPL source link in the
    # app points here. The organisation itself isn't public either.
    nopresh-rust = {
      name = "nopresh";
      org = ref.forgejo_organization.monolith-softworks.name;
      description = "Blood pressure and medication tracker";
      private = true;
    };

    nvf.description = "Neovim NVF";
    chirp-backend.description = "Chirp backend";
    chirp-client = {
      description = "Chirp client";
      defaultBranch = "main";
    };

    sabnzbd-tui = {
      description = "TUI for SABnzbd";
      mirrors.github.remote_address = "https://github.com/apetrovic6/sabnzbd-tui";
      mirrors.codeberg.remote_address = "https://codeberg.org/apetrovic/sabnzbd-tui";
    };

    haskell-course = {
      defaultBranch = "master";
      description = "Haskell tutorials and excercises";
    };

    lustrum = {
      defaultBranch = "master";
      description = "Helix inspired window manager for wayland";
    };

    logios = {
      defaultBranch = "master";
      description = "Hermes interface";
    };

    # A TUI that scans the Clan fleet (reachability, drift, deploys). A
    # rust-app-template product (`cli new auspex`), developed here, pushed with
    # AGit only, and mirrored to github.com/apetrovic6/auspex.
    auspex = {
      description = "Fleet scanner TUI for Clan: reachability, drift, previews and deploys";
      mirrors.github = {
        # References, not literal names, so the mirror is created after both repositories.
        repository = ref.forgejo_repository.auspex.name;
        remote_address = ref.github_repository.auspex.http_clone_url;
        # HTTPS with the token instead of SSH: an SSH mirror needs its generated key added on
        # GitHub by hand, and the forgejo provider does not expose that key.
        use_ssh = false;
        remote_username = "apetrovic6";
        remote_password = relic "github_secrets" "github_token";
      };
    };
  };

  # The GitHub side of the auspex mirror, created here so nothing is set up by
  # hand on either forge.
  resource.github_repository.auspex = {
    name = "auspex";
    description = "Mirror of forge.noosphere.uk/manjo/auspex. Fleet scanner TUI for Clan.";
    visibility = "public";
    # The forge is the source of truth: issues and PRs live there, not on the mirror.
    has_issues = false;
    has_projects = false;
    has_wiki = false;
    # An empty repository, so the first mirror push isn't rejected by an initial commit.
    auto_init = false;
  };
}
