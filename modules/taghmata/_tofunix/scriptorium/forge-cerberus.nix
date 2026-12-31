# forge.ugalabugala.org, the cerberus forge. The product repositories on it
# are declared by ../fabricata.nix; this file holds the rest.
#
# omnissiah, this repository, is not created here; only what its CI needs is
# managed.
{
  config,
  lib,
  ref,
  relic,
  vars,
  ...
}:
let
  inherit (config.scriptorium) owner;
  bot = "hermes";
  # Keep the grant explicit; a new product must not inherit Hermes access.
  # Adding a repo here is all it takes: a read grant, its branch rule, a fork
  # under hermes, and one more allowed repo for the bot. Its runtime token
  # (All repositories) reaches the new pair without changes. Set
  # `protect = false` to skip the branch rule; `branch`, `directPush` and
  # `checks` are then unused.
  # The grants are read-only: Hermes is unrestricted, so the account no
  # longer bounds what it reads, but write here would also be Actions write,
  # i.e. dispatching runs with secrets (HOM-32 D9).
  repos = {
    # omnissiah = {
    #   name = "omnissiah";
    #   # Its master rule is the standalone one at the end of this file, so
    #   # Hermes gets nothing there. Enrolling it here means moving that rule
    #   # in: branch = "master"; directPush = true; checks = [];
    # };
    rust-app-template = {
      name = "rust-app-template";
      branch = "master";
      # Changes reach master only through PRs, as before the rule was adopted:
      # no direct pushes, not even from the owner.
      directPush = false;
      # Preserve the template's existing PR checks when adopting its rule.
      checks = [
        # Split in two parallel jobs by rust-app-template #226 (RT-159; was ci-pure).
        "ci / ci-pure-check (pull_request)"
        "ci / ci-pure-test (pull_request)"
        "ci / ci-impure (pull_request)"
        "ci / ci-android (pull_request)"
        # Its own job since rust-app-template #176 (was part of ci-pure).
        "ci / ci-archetypes (pull_request)"
        # Builds the shared dependency layers before the jobs above (rust-app-template #180).
        "ci / ci-deps (pull_request)"
        # The NixOS VM tests, on nix-kvm runners (rust-app-template #188).
        "ci / ci-vm (pull_request)"
        # Generates a new product and updates an existing one, so a failure here
        # would reach every product.
        "ci / ci-round-trips (pull_request)"
      ];
    };
    pilot = {
      inherit (ref.forgejo_repository.pilot) name;
      branch = ref.forgejo_repository.pilot.default_branch;
      # pilot had no rule before; the owner keeps pushing to master directly.
      directPush = true;
      checks = [ ];
    };
  };
  # The same list as plain data (./_hermes-repos.nix), for readers outside
  # tofunix. Checked where the grants are made: same repos, all owned by
  # `owner`.
  hermesRepoData = (import ./_hermes-repos.nix).cerberus;
  reposMatchData = lib.assertMsg (
    lib.sort lib.lessThan (builtins.attrNames repos)
    == lib.sort lib.lessThan (map (r: r.repo) hermesRepoData)
    && lib.all (r: r.owner == owner) hermesRepoData
  ) "forge-cerberus.nix: `repos` and _hermes-repos.nix cerberus differ; change both together";
  passwordCredential = "tofunix-hermes-forgejo-password";
  manageBot = builtins.pathExists (vars.shared passwordCredential passwordCredential);
  publicKey = vars.machine "stygies" "hermes-forgejo-ssh" "id_ed25519.pub";
  manageKey = manageBot && builtins.pathExists publicKey;
  forkCredential = "tofunix-hermes-forgejo-forks";
  manageForks = manageBot && builtins.pathExists (vars.shared forkCredential forkCredential);

  # advisory-bot opens the template's nightly advisory pull requests from its
  # own fork (rust-app-template RT-122), so it can read the base repository but
  # not write it. A write collaborator outside the trusted-CI users makes every
  # master run untrusted (HOM-32). The read grant applies without the
  # credential; the account, the fork, the token and the job's secret wait for
  # it. Like ci-bot below: a generated password, and tofunix logs in as
  # advisory-bot to fork and to mint the PAT, so none is made by hand.
  advisoryBot = "advisory-bot";
  advisoryRepo = repos.rust-app-template.name;
  advisoryCredential = "tofunix-advisory-bot-forgejo-password";
  manageAdvisory = builtins.pathExists (vars.shared advisoryCredential advisoryCredential);

  # ci-bot opens omnissiah's CI pull requests (flake.lock, rendered
  # manifests) with an AGit push. The Actions token can't: Forgejo 15's AGit
  # looks the pusher up with GetUserByID (services/agit/agit.go), which has
  # no row for the Actions user (-2). ci-bot reads omnissiah and writes
  # nothing there, so the HOM-32 trust check still sees manjo as its only
  # writer. Its PAT is minted here, logged in as ci-bot with the generated
  # password, and goes straight into the CI_PUSH_TOKEN secret.
  #
  # First apply: the provider logs in when it is configured, so create the
  # account alone first (docs/manual.md, "Machines pull requests"):
  #   nix run .#tofunix -- apply -target=gitea_user.ci-bot
  ciBot = "ci-bot";
  ciCredential = "tofunix-ci-bot-forgejo-password";
  manageCiBot = builtins.pathExists (vars.shared ciCredential ciCredential);

  # fishing (ci.yml) and nopresh (build.yaml) push images to
  # forge.<domain>/manjo/ with REGISTRY_TOKEN. One PAT of manjo's for both;
  # it can't be minted here (see the var's generator). Before the var exists
  # the secrets stay hand-made.
  registryCredential = "tofunix-forgejo-registry-token";
  manageRegistry = builtins.pathExists (vars.shared registryCredential registryCredential);

  # review-bot posts the automatic PR reviews from ryza
  # (machines/ryza/ocr-reviewer.nix). Restricted, so it sees only the repos it
  # is granted read on here: list each repo the reviewer covers. Read only: a
  # writer would make every master run of that repo untrusted (HOM-32). It
  # logs in with its password (Forgejo's API takes basic auth), from the
  # `ocr-review-bot` var that ryza also deploys, so no token is minted.
  reviewBot = "review-bot";
  reviewCredential = "ocr-review-bot";
  manageReviewBot = builtins.pathExists (vars.shared reviewCredential reviewCredential);
  # nopresh isn't in `repos` (no Hermes grant, no branch rule).
  reviewRepos = [
    repos.rust-app-template.name
    "nopresh"
  ];

  # renovate-bot opens weekly dependency pull requests from ryza
  # (machines/ryza/renovate.nix). It works in its OWN forks: Renovate pushes
  # renovate/* branches and opens its pull requests and Dependency Dashboard
  # there, and renovate-mirror mirrors those pull requests upstream as
  # cross-repository (fork) pull requests. Upstream it only READS, like every
  # other bot here: a writer outside trust.users would make upstream runs
  # untrusted, and on Forgejo 15 a plain writer can even rename master
  # through the API (docs/manual.md "Precondition for trust.repos").
  # Its pull request runs upstream are fork runs: untrusted, and they wait for
  # an Approve click (restricted users are never trusted with PR runs).
  #
  # Like advisory-bot, tofunix logs in as it (basic auth, the password from the
  # shared `renovate-bot` var that ryza also deploys) to make the forks; the
  # service on ryza mints a short-lived token per run with the same password.
  # The provider logs in on every plan, so never regenerate the var alone
  # (docs/manual.md "Renovate"). First apply: create the account alone, like ci-bot:
  #   nix run .#tofunix -- apply -target=gitea_user.renovate-bot
  # gitea_fork has no Actions setting. For a newly applied omnissiah fork,
  # disable Actions immediately, before the first sync (docs/manual.md "Omnissiah
  # fork setup"); dry-run mode deliberately never calls prepare. Normal
  # renovate-mirror prepare enforces the fork's units before each sync.
  renovateBot = "renovate-bot";
  renovateCredential = "renovate-bot";
  manageRenovateBot = builtins.pathExists (vars.shared renovateCredential renovateCredential);
  renovateRepos = [
    repos.rust-app-template.name
    "omnissiah"
  ];

  # One account per OpenRig instance on stygies (rites/openrig.nix): the
  # identity its full-permission agents push with, so they never hold the
  # owner's key (on Forgejo 15 the owner can push past required checks and
  # force-merge). Restricted, read on the repos in `repos` like Hermes, no
  # forks: read is all AGit needs, as for ci-bot, and its pull request runs are
  # untrusted and wait for an Approve click. Its SSH key is the stygies Clan
  # var the guest receives; the password is generated and only lets tofunix
  # make the account. An instance is managed once both exist (docs/manual.md
  # "OpenRig"); the names come from the same list stygies applies.
  rigInstances = builtins.attrNames (import ../../../rites/_openrig-instances.nix);
  rigAccount = name: "rig-${name}";
  rigCredential = name: "tofunix-rig-${name}-forgejo-password";
  # Also the account's provider alias (gitea.rig_<name>) and its token's
  # output name (rig_<name>_forgejo_token).
  rigProvider = name: "rig_${lib.replaceStrings [ "-" ] [ "_" ] name}";
  rigRelic = name: "${rigProvider name}_password";
  rigPublicKey = name: vars.machine "stygies" "openrig-${name}-forgejo-ssh" "id_ed25519.pub";
  managedRigs = builtins.filter (
    name:
    builtins.pathExists (vars.shared (rigCredential name) (rigCredential name))
    && builtins.pathExists (rigPublicKey name)
  ) rigInstances;
  forEachRig = f: lib.listToAttrs (lib.concatMap f managedRigs);
in
{
  reliquary.ntfy_access = {
    generator = "ntfy-access";
    file = "alertmanager-ntfy";
  };

  # The workstations' CUDA builds (llama.cpp, Strata), built by its own CI on
  # the HOM-32 large slots and uploaded to ncps; omnissiah consumes it as the
  # `cuda-packages` flake input. Public, so machines and CI slots fetch it
  # without a token. Not in `repos`: no Hermes grant or fork. Its master rule
  # is the standalone one at the end of this file, which its trust.repos
  # entry (modules/rites/forgejo-runner-ephemeral.nix) depends on.
  scriptorium.repos.cuda-packages = {
    forge = "cerberus";
    description = "CUDA builds for the omnissiah workstations, built in CI and served from ncps";
  };

  # An existing repository, adopted 2026-12-04 with
  #   nix run .#tofunix -- import forgejo_repository.nopresh manjo/nopresh
  # Not in `repos` either (no Hermes grant); review-bot reads it (reviewRepos).
  scriptorium.repos.nopresh = {
    forge = "cerberus";
    description = "";
  };

  # Unrelated plans must still work before the bot password is generated.
  reliquary.hermes_password = lib.mkIf manageBot {
    generator = passwordCredential;
  };

  resource.gitea_user =
    lib.optionalAttrs manageBot {
      hermes = {
        provider = "gitea.cerberus";
        username = bot;
        login_name = bot;
        email = "hermes@forge.ugalabugala.org";
        password = relic "hermes_password" "password";
        # Unrestricted so "Approve always" can trust it per repo: Forgejo
        # ignores that trust for restricted users (services/actions/trust.go).
        # It still writes nothing upstream: its grants below stay at read, and
        # its fork PR runs get no secrets either way (HOM-32 step 17).
        restricted = false;
        admin = false;
        active = true;
        # One fork per repo in `repos`, so adding a repo there is all it takes.
        # It caps forks only because cerberus sets
        # ALLOW_FORK_WITHOUT_MAXIMUM_LIMIT = false (machines/cerberus/forgejo.nix).
        max_repo_creation = builtins.length (builtins.attrNames repos);
        allow_create_organization = false;
        allow_git_hook = false;
        allow_import_local = false;
        send_notification = false;
        must_change_password = false;
        # Forgejo never returns passwords; the provider only sets this on create.
        lifecycle.ignore_changes = [ "password" ];
      };
    }
    // lib.optionalAttrs manageCiBot {
      ${ciBot} = {
        provider = "gitea.cerberus";
        username = ciBot;
        login_name = ciBot;
        email = "ci-bot@forge.ugalabugala.org";
        password = relic "ci_bot_password" "password";
        # Not restricted: Forgejo 15 ignores "Approve always" for restricted users
        # (services/actions/trust.go), and the owner approves every ci-bot pull
        # request run otherwise. Unrestricted, it can also SEE public and internal
        # repositories (never private ones); its only grant stays read on
        # omnissiah, so HOM-32 trust still sees manjo as the only writer, and its
        # pull request runs stay untrusted AGit runs (no secrets, read-only token).
        restricted = false;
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
    # advisory-bot existed before tofunix managed it (made by hand, user id 3),
    # so its first apply is an import, not a create (docs/manual.md "Advisory bot").
    # Unrestricted as it was made; it writes only its own fork, and its
    # template grant stays at read.
    // lib.optionalAttrs manageAdvisory {
      ${advisoryBot} = {
        provider = "gitea.cerberus";
        username = advisoryBot;
        login_name = advisoryBot;
        email = "advisory-bot@forge.ugalabugala.org";
        password = relic "advisory_bot_password" "password";
        restricted = false;
        admin = false;
        active = true;
        # Its one fork. Caps forks only because cerberus sets
        # ALLOW_FORK_WITHOUT_MAXIMUM_LIMIT = false (machines/cerberus/forgejo.nix).
        max_repo_creation = 1;
        allow_create_organization = false;
        allow_git_hook = false;
        allow_import_local = false;
        send_notification = false;
        must_change_password = false;
        lifecycle.ignore_changes = [ "password" ];
      };
    }
    // lib.optionalAttrs manageReviewBot {
      ${reviewBot} = {
        provider = "gitea.cerberus";
        username = reviewBot;
        login_name = reviewBot;
        email = "review-bot@forge.ugalabugala.org";
        password = relic "review_bot_password" "password";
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
    // lib.optionalAttrs manageRenovateBot {
      ${renovateBot} = {
        provider = "gitea.cerberus";
        username = renovateBot;
        login_name = renovateBot;
        # Renovate's commit author too (gitAuthor on ryza).
        email = "renovate-bot@forge.ugalabugala.org";
        password = relic "renovate_bot_password" "password";
        # Restricted: it sees only the repositories it is a collaborator of,
        # and its own forks.
        restricted = true;
        admin = false;
        active = true;
        # One fork per upstream. Caps forks only because cerberus sets
        # ALLOW_FORK_WITHOUT_MAXIMUM_LIMIT = false (machines/cerberus/forgejo.nix).
        max_repo_creation = 2;
        allow_create_organization = false;
        allow_git_hook = false;
        allow_import_local = false;
        send_notification = false;
        must_change_password = false;
        lifecycle.ignore_changes = [ "password" ];
      };
    }
    // forEachRig (name: [
      (lib.nameValuePair (rigAccount name) {
        provider = "gitea.cerberus";
        username = rigAccount name;
        login_name = rigAccount name;
        # The guest's commit author too (rites/openrig.nix).
        email = "${rigAccount name}@forge.ugalabugala.org";
        password = relic (rigRelic name) "password";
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
      })
    ]);

  reliquary.review_bot_password = lib.mkIf manageReviewBot {
    generator = reviewCredential;
  };

  reliquary.renovate_bot_password = lib.mkIf manageRenovateBot {
    generator = renovateCredential;
  };

  # Generated per instance, so in a module of its own: this file already sets
  # `reliquary.<name>` one attribute at a time.
  imports = [
    {
      reliquary = forEachRig (name: [
        (lib.nameValuePair (rigRelic name) { generator = rigCredential name; })
      ]);
    }
    # The instance's Forgejo token, for `fj` in the guest (docs/manual.md "OpenRig",
    # Forgejo token). Minted logged in as the account (basic auth, its
    # generated password), like ci-bot's: the provider logs in on every plan,
    # so a new instance's account must exist first
    #   nix run .#tofunix -- apply -target=gitea_user.rig-<name>
    # and its password var must never be regenerated alone (if it ever
    # differs, every plan fails: reset the account's password to the var
    # with `forgejo admin user change-password`). The guest pushes over SSH
    # with its key; the token is for the API: write:repository for editing
    # its pull requests (title, description: a PATCH under the repository
    # scope), write:issue for comments on them, read:user for
    # GET /api/v1/user. The account bounds it (restricted, read grants only,
    # no repos or forks of its own, its runs wait for an Approve). tofunix
    # doesn't deliver it; export it into the stygies var, refusing an empty
    # one (docs/manual.md "OpenRig", Forgejo token):
    #   t=$(nix run .#tofunix -- output -raw rig_<name>_forgejo_token) && [ -n "$t" ] \
    #     && printf %s "$t" | clan vars set stygies openrig-<name>-forgejo-token/token
    # Rotate with `apply -replace=gitea_token.rig-<name>`, then the export
    # again, deploy stygies and restart the VM.
    {
      provider.gitea = forEachRig (name: [
        (lib.nameValuePair (rigProvider name) {
          inherit (config.provider.gitea.cerberus) base_url;
          username = rigAccount name;
          password = relic (rigRelic name) "password";
        })
      ]);
      resource.gitea_token = forEachRig (name: [
        (lib.nameValuePair (rigAccount name) {
          provider = "gitea.${rigProvider name}";
          depends_on = [ "gitea_user.${rigAccount name}" ];
          name = "openrig-${name}-seats";
          scopes = [
            "write:repository"
            "write:issue"
            "read:user"
          ];
        })
      ]);
      output = forEachRig (name: [
        (lib.nameValuePair "${rigProvider name}_forgejo_token" {
          value = "\${gitea_token.${rigAccount name}.token}";
          sensitive = true;
        })
      ]);
    }
  ];

  reliquary.ci_bot_password = lib.mkIf manageCiBot {
    generator = ciCredential;
  };
  # Logs in as ci-bot (basic auth) only to mint its token. Configuring it
  # fails until the account exists, hence the targeted first apply.
  provider.gitea.ci_bot = lib.mkIf manageCiBot {
    inherit (config.provider.gitea.cerberus) base_url;
    username = ciBot;
    password = relic "ci_bot_password" "password";
  };
  # write:repository is what a push needs, AGit included (Forgejo checks
  # it in githttp for receive-pack); nothing else. The account's read grant
  # bounds it to opening pull requests on omnissiah.
  resource.gitea_token =
    lib.optionalAttrs manageCiBot {
      ci-bot-omnissiah = {
        provider = "gitea.ci_bot";
        depends_on = [ "gitea_repository_collaborator.omnissiah-ci-bot" ];
        name = "omnissiah-machines-ci";
        scopes = [ "write:repository" ];
      };
    }
    # The scopes advisories.yaml asks for and nothing more: write:repository
    # for the push to the fork and the pull request's POST and PATCH here,
    # read:user for GET /api/v1/user. It can't merge (ADR 0023). Rotating it
    # is `-replace=gitea_token.advisory-bot-rust-app-template`.
    // lib.optionalAttrs manageAdvisory {
      "advisory-bot-${advisoryRepo}" = {
        provider = "gitea.advisory";
        depends_on = [ "gitea_user.${advisoryBot}" ];
        name = "${advisoryRepo}-advisories";
        scopes = [
          "write:repository"
          "read:user"
        ];
      };
    };

  # Gitea forks into the authenticated user's namespace, not the upstream
  # owner's. Keep the operator token separate from the token on Stygies.
  reliquary.hermes_fork_secrets = lib.mkIf manageForks {
    generator = forkCredential;
  };
  provider.gitea.hermes = lib.mkIf manageForks {
    inherit (config.provider.gitea.cerberus) base_url;
    token = relic "hermes_fork_secrets" "forgejo_token";
  };

  # Logs in as advisory-bot (basic auth) to fork the template and to mint the
  # nightly's PAT. Like ci-bot's provider it logs in on every plan, so the
  # account's password must match the var: never regenerate the var alone
  # (docs/manual.md "Machines pull requests", same rule).
  reliquary.advisory_bot_password = lib.mkIf manageAdvisory {
    generator = advisoryCredential;
  };
  provider.gitea.advisory = lib.mkIf manageAdvisory {
    inherit (config.provider.gitea.cerberus) base_url;
    username = advisoryBot;
    password = relic "advisory_bot_password" "password";
  };
  # Logs in as renovate-bot (basic auth) only to make its fork. Logs in on
  # every plan, like advisory's: the account's password must match the var.
  provider.gitea.renovate = lib.mkIf manageRenovateBot {
    inherit (config.provider.gitea.cerberus) base_url;
    username = renovateBot;
    password = relic "renovate_bot_password" "password";
  };
  resource.forgejo_repository_actions_secret."${advisoryRepo}-advisory-pr-token" =
    lib.mkIf manageAdvisory
      {
        provider = "forgejo.cerberus";
        inherit owner;
        repository = advisoryRepo;
        name = "ADVISORY_PR_TOKEN";
        data = "\${gitea_token.advisory-bot-${advisoryRepo}.token}";
      };

  # NTFY_TOKEN lets the Machines workflow announce the "render manifests" pull
  # request (rituals/render-manifests-pr.sh) on ntfy. It is the publisher token
  # of the `ntfy-access` clan var (taghmata/reliquary/ntfy): write-only on the
  # homelab-alerts topic, the same credential Alertmanager publishes with. Read
  # from the var, so rotating the var and applying again updates the secret and
  # nothing is copied by hand.
  resource.forgejo_repository_actions_secret.omnissiah-ntfy-token = {
    provider = "forgejo.cerberus";
    inherit (config.scriptorium) owner;
    repository = "omnissiah";
    name = "NTFY_TOKEN";
    # The var is a SopsSecret manifest; the token is in its one secret template.
    data = "\${yamldecode(data.sops_file.ntfy_access.raw).spec.secretTemplates[0].stringData.token}";
  };

  # ci-bot's token for the Machines workflow's AGit pull requests. Read only
  # from tofunix state: rotating it is `-replace=gitea_token.ci-bot-omnissiah`.
  resource.forgejo_repository_actions_secret.omnissiah-ci-push-token = lib.mkIf manageCiBot {
    provider = "forgejo.cerberus";
    inherit (config.scriptorium) owner;
    repository = "omnissiah";
    name = "CI_PUSH_TOKEN";
    data = "\${gitea_token.ci-bot-omnissiah.token}";
  };

  # REGISTRY_TOKEN for fishing and nopresh, from the one hand-made PAT.
  # Rotating it: mint a new PAT, `clan vars set` it, apply, revoke the old one.
  reliquary.registry_token = lib.mkIf manageRegistry {
    generator = registryCredential;
  };
  resource.forgejo_repository_actions_secret.fishing-registry-token = lib.mkIf manageRegistry {
    provider = "forgejo.cerberus";
    inherit (config.scriptorium) owner;
    repository = "fishing";
    name = "REGISTRY_TOKEN";
    data = relic "registry_token" "forgejo_token";
  };
  resource.forgejo_repository_actions_secret.nopresh-registry-token = lib.mkIf manageRegistry {
    provider = "forgejo.cerberus";
    inherit (config.scriptorium) owner;
    repository = "nopresh";
    name = "REGISTRY_TOKEN";
    data = relic "registry_token" "forgejo_token";
  };

  # The public key is absent until stygies has generated its Clan vars.
  variable = lib.optionalAttrs manageKey {
    hermes_forgejo_public_key = {
      type = "string";
      nullable = false;
      description = "The public stygies hermes-forgejo-ssh Clan var.";
      default = lib.trim (builtins.readFile publicKey);
    };
  };

  resource.gitea_public_key =
    lib.optionalAttrs manageKey {
      hermes = {
        provider = "gitea.cerberus";
        inherit (ref.gitea_user.hermes) username;
        title = "hermes@stygies";
        key = ref.var.hermes_forgejo_public_key;
        read_only = false;
      };
    }
    # Write, so AGit pushes work; the account's read grants bound what it can do.
    // forEachRig (name: [
      (lib.nameValuePair (rigAccount name) {
        provider = "gitea.cerberus";
        depends_on = [ "gitea_user.${rigAccount name}" ];
        username = rigAccount name;
        title = "${rigAccount name}@stygies";
        key = lib.trim (builtins.readFile (rigPublicKey name));
        read_only = false;
      })
    ]);

  resource.gitea_repository_collaborator =
    assert reposMatchData;
    lib.optionalAttrs manageBot (
      lib.mapAttrs' (
        name: repo:
        lib.nameValuePair "${name}-hermes" {
          provider = "gitea.cerberus";
          # Keep the default branch protected before admitting the bot.
          depends_on = lib.optional (repo.protect or true) "gitea_repository_branch_protection.${name}";
          inherit owner;
          repo = repo.name;
          inherit (ref.gitea_user.hermes) username;
          permission = "read";
        }
      ) repos
    )
    // {
      # Already a collaborator (with write); creating this downgrades it in place.
      "${advisoryRepo}-advisory-bot" = {
        provider = "gitea.cerberus";
        depends_on = [ "gitea_repository_branch_protection.${advisoryRepo}" ];
        inherit owner;
        repo = advisoryRepo;
        username = advisoryBot;
        permission = "read";
      };
    }
    # Read only, like ci-bot: a writer would make the repo's master runs
    # untrusted. Read is enough to fetch, and to post reviews and comments.
    // lib.optionalAttrs manageReviewBot (
      lib.listToAttrs (
        map (
          repo:
          lib.nameValuePair "${repo}-review-bot" {
            provider = "gitea.cerberus";
            depends_on = [
              "gitea_user.${reviewBot}"
            ]
            # After the rule or the repository, whichever tofunix manages.
            ++ lib.optional (repos ? ${repo}) "gitea_repository_branch_protection.${repo}"
            ++ lib.optional (config.scriptorium.repos ? ${repo}) "forgejo_repository.${repo}";
            inherit owner repo;
            username = reviewBot;
            permission = "read";
          }
        ) reviewRepos
      )
    )
    # Read, like every bot here: Renovate's branches live in its own fork, and
    # read is all a cross-repository pull request needs.
    // lib.optionalAttrs manageRenovateBot (
      lib.listToAttrs (
        map (
          repo:
          lib.nameValuePair "${repo}-renovate-bot" {
            provider = "gitea.cerberus";
            depends_on = [
              "gitea_user.${renovateBot}"
              "gitea_repository_branch_protection.${repo}"
            ];
            inherit owner repo;
            username = renovateBot;
            permission = "read";
          }
        ) renovateRepos
      )
    )
    // lib.optionalAttrs manageCiBot {
      # Read is all AGit needs; anything more would make ci-bot a writer and
      # every omnissiah run untrusted.
      omnissiah-ci-bot = {
        provider = "gitea.cerberus";
        depends_on = [
          "gitea_user.${ciBot}"
          "gitea_repository_branch_protection.omnissiah"
        ];
        inherit owner;
        repo = "omnissiah";
        username = ciBot;
        permission = "read";
      };
    }
    # Read, like Hermes: a writer would make the repo's master runs untrusted.
    // forEachRig (
      name:
      lib.mapAttrsToList (
        key: repo:
        lib.nameValuePair "${key}-${rigAccount name}" {
          provider = "gitea.cerberus";
          depends_on = [
            "gitea_user.${rigAccount name}"
          ]
          ++ lib.optional (repo.protect or true) "gitea_repository_branch_protection.${key}";
          inherit owner;
          repo = repo.name;
          username = rigAccount name;
          permission = "read";
        }
      ) repos
    );

  # Omit the alias and resources together before enrollment. If the credential
  # is later removed, OpenTofu cannot delete stateful forks via another alias.
  resource.gitea_fork =
    lib.optionalAttrs manageForks (
      lib.mapAttrs (name: repo: {
        provider = "gitea.hermes";
        depends_on = [ "gitea_repository_collaborator.${name}-hermes" ];
        inherit owner;
        repo = repo.name;
        lifecycle.prevent_destroy = true;
      }) repos
    )
    // lib.optionalAttrs manageAdvisory {
      "${advisoryRepo}-advisory-bot" = {
        provider = "gitea.advisory";
        depends_on = [ "gitea_repository_collaborator.${advisoryRepo}-advisory-bot" ];
        inherit owner;
        repo = advisoryRepo;
        lifecycle.prevent_destroy = true;
      };
    }
    # Renovate's working copies hold its branches, pull requests and Dashboards.
    // lib.optionalAttrs manageRenovateBot (
      lib.listToAttrs (
        map (
          repo:
          lib.nameValuePair "${repo}-renovate-bot" {
            provider = "gitea.renovate";
            depends_on = [ "gitea_repository_collaborator.${repo}-renovate-bot" ];
            inherit owner repo;
            lifecycle.prevent_destroy = true;
          }
        ) renovateRepos
      )
    );

  resource.gitea_repository_branch_protection =
    lib.mapAttrs (_: repo: {
      provider = "gitea.cerberus";
      inherit (repo) name;
      username = owner;
      rule_name = repo.branch;
      # Forgejo's CanUserPush denies even the owner when pushes are disabled,
      # so a repo that keeps direct pushes allows them for the owner only.
      # Hermes never needs them: it has read access and pushes to its forks.
      enable_push = repo.directPush;
      push_whitelist_users = lib.optional repo.directPush owner;
      merge_whitelist_users = [ owner ];
      required_approvals = 0;
      status_check_patterns = repo.checks;
    }) (lib.filterAttrs (_: repo: repo.protect or true) repos)
    # Enrolling omnissiah or cuda-packages in `repos` would make its rule here
    # silently replace the generic one: move it there instead.
    //
      lib.throwIf (repos ? omnissiah || repos ? cuda-packages)
        "forge-cerberus.nix: omnissiah and cuda-packages have standalone branch rules; move one into `repos` before enrolling it there"
        {
          # omnissiah, not in `repos`: no Hermes grant or fork. The HOM-32
          # dispatcher trusts its runs (uploads to ncps, the Machines closure
          # check) only while master has exactly this kind of rule: pushes and
          # merges by manjo alone. manjo keeps pushing master directly, vars
          # commits included; the Machines workflow's flake.lock goes through a
          # pull request opened by ci-bot (.forgejo/workflows/machines.yml).
          # Forgejo also refuses every force push to a protected branch, manjo's
          # included.
          #
          # One required status check, the Secret scan workflow's pull request
          # job (.forgejo/workflows/secret-scan.yml). The context is exactly what
          # Forgejo reports, `<workflow name> / <job name> (<event>)` (read from
          # PR #177's run); renaming the workflow or the job means changing it
          # here too, or no pull request can be merged. The provider derives
          # enable_status_check from a non-empty list (it is computed only).
          # What it does and doesn't do, checked in Forgejo 15.0.12:
          # - it gates pull request merges only: a direct push manjo may make
          #   never evaluates status checks (routers/private/hook_pre_receive.go),
          #   so vars commits and the like are unaffected;
          # - the owner can still force-merge past it (no apply_to_admins in
          #   this provider);
          # - the HOM-32 dispatcher's protection_gap reads only the push/merge
          #   allowlists, enable_push and unprotected files, so trust is
          #   unaffected;
          # - ci-bot's pull requests need an Approve click before the scan runs
          #   (restricted users are never trusted with PR runs), so they stay
          #   unmergeable until someone approves the run.
          omnissiah = {
            provider = "gitea.cerberus";
            name = "omnissiah";
            username = owner;
            rule_name = "master";
            enable_push = true;
            push_whitelist_users = [ owner ];
            merge_whitelist_users = [ owner ];
            required_approvals = 0;
            status_check_patterns = [ "Secret scan / scan (pull_request)" ];
          };

          # The same rule for cuda-packages, for the same reason: the
          # dispatcher trusts its master runs (the only ones that upload CUDA
          # builds to ncps, weekly schedule included) only while manjo alone
          # pushes and merges there. Its pull requests run but only evaluate,
          # so no status checks are required. The reference orders the rule
          # after the repository.
          cuda-packages = {
            provider = "gitea.cerberus";
            inherit (ref.forgejo_repository.cuda-packages) name;
            username = owner;
            rule_name = "master";
            enable_push = true;
            push_whitelist_users = [ owner ];
            merge_whitelist_users = [ owner ];
            required_approvals = 0;
            status_check_patterns = [ ];
          };
        };
}
