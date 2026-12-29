{
  artifactCommand,
  phase ? "pilot",
}:
let
  pilot = phase == "pilot";
  tofu = phase == "tofu";
  apps = "modules/taghmata/nixidy/apps";
  appFiles = "${apps}/**/*.nix";
  vllmFile = "machines/phalanx/vllm.nix";
  providerFile = "modules/taghmata/tofunix.nix";
  workflows = ''/^\.forgejo\/workflows\/[^/]+\.ya?ml$/'';
  searxng = "docker.io/searxng/searxng";
  searxngFile = "${apps}/lexicanum/searxng/default.nix";
  obsidianFile = "${apps}/cogitator/obsidian/default.nix";
  ordinaryUpdates = [
    "minor"
    "patch"
    "pin"
    "pinDigest"
    "digest"
  ];

  regexManager = managerFilePatterns: matchString: {
    customType = "regex";
    inherit managerFilePatterns;
    matchStrings = [ matchString ];
    matchStringsStrategy = "any";
  };
  dockerManager =
    paths: pattern:
    (regexManager paths pattern)
    // {
      datasourceTemplate = "docker";
      versioningTemplate = "docker";
    };

  # A: retain the consumed line separator as part of indentation. A failed
  # digest lookup must not silently unpin an existing ref or pair a new tag
  # with an old digest; leave the old ref so Renovate's update check fails.
  literalImages =
    (dockerManager ([ appFiles ] ++ (if pilot then [ ] else [ vllmFile ]))
      ''(?<indentation>(?:^|\r?\n)[ \t]*)image[ \t]*=[ \t]*"(?<depName>[a-z0-9][a-z0-9._/-]*(?::[0-9]+/[a-z0-9._/-]+)?):(?<currentValue>v?[0-9][A-Za-z0-9_.-]*)(?:@(?<currentDigest>sha256:[a-f0-9]{64}))?";''
    )
    // {
      depTypeTemplate = "nix-image";
      autoReplaceStringTemplate = ''{{{indentation}}}image = "{{{depName}}}:{{#if newDigest}}{{{newValue}}}@{{{newDigest}}}{{else}}{{#if currentDigest}}{{{currentValue}}}@{{{currentDigest}}}{{else}}{{{newValue}}}{{/if}}{{/if}}";'';
    };

  # B: only the known adjacent repository/tag values (comments may intervene).
  helmRepositories =
    (dockerManager
      [
        obsidianFile
        "${apps}/munitorum/yarr/_seerr/default.nix"
      ]
      ''(?:^|\r?\n)[ \t]*repository[ \t]*=[ \t]*"(?<depName>[a-z0-9][a-z0-9._/-]*)";[ \t]*(?:\r?\n[ \t]*#[^\r\n]*)*\r?\n[ \t]*tag[ \t]*=[ \t]*"(?<currentValue>v?[0-9][A-Za-z0-9_.-]*)";''
    )
    // {
      depTypeTemplate = "helm-image";
    };

  # C: a lone tag has meaning only in its specific chart values file.
  helmTag =
    path: depNameTemplate:
    (dockerManager [ "${apps}/${path}" ]
      ''(?:^|\r?\n)[ \t]*(?:image\.tag|imageTag|tag)[ \t]*=[ \t]*"(?<currentValue>v?[0-9][A-Za-z0-9_.-]*)";''
    )
    // {
      inherit depNameTemplate;
      depTypeTemplate = "helm-image";
    };

  # D: only the source pin table, not provider configuration or generated files.
  providerPins =
    (regexManager [ providerFile ]
      ''(?:^|\r?\n)[ \t]*"(?<depName>[a-z0-9-]+/[a-z0-9-]+)"[ \t]*=[ \t]*\{\r?\n[ \t]*version[ \t]*=[ \t]*"(?<currentValue>[0-9]+\.[0-9]+\.[0-9]+)";''
    )
    // {
      datasourceTemplate = "terraform-provider";
      versioningTemplate = "hashicorp";
      registryUrlTemplate = "https://registry.opentofu.org";
    };

  postUpgradeTasks = verb: fileFilters: {
    commands = [ "${artifactCommand} ${verb}" ];
    executionMode = "branch";
    inherit fileFilters;
  };
  matchDocker = {
    matchDatasources = [ "docker" ];
  };
  imageApp = matchDocker // {
    matchFileNames = [ appFiles ];
  };
  matchSearxng = matchDocker // {
    matchFileNames = [ searxngFile ];
    matchPackageNames = [ searxng ];
  };
  matchProvider = {
    matchDatasources = [ "terraform-provider" ];
  };

  # The first two directories identify an app even when dependencies live in
  # imported submodules. Scope branch names as well as groups: two apps can
  # use the same image, including on separately proposed major upgrades.
  appKey = "{{{replace '^${apps}/([^/]+)/([^/]+)/.*$' '$1-$2' packageFile}}}";
  imageGroup = {
    groupName = "${appKey} images";
    groupSlug = "images";
  };
in
assert builtins.elem phase [
  "pilot"
  "images"
  "tofu"
];
{
  enabledManagers = [ "custom.regex" ] ++ (if pilot then [ ] else [ "github-actions" ]);
  # Built-in manager patterns are additive; keep the repo's workflow scope
  # explicit rather than relying on github-actions.managerFilePatterns alone.
  includePaths = [
    appFiles
  ]
  ++ (
    if pilot then
      [ ]
    else
      [
        vllmFile
        ".forgejo/workflows/*.{yml,yaml}"
      ]
  )
  ++ (if tofu then [ providerFile ] else [ ]);
  github-actions.managerFilePatterns = [ workflows ];

  prConcurrentLimit = if pilot then 1 else 2;
  prHourlyLimit = if pilot then 1 else 2;
  dependencyDashboard.enabled = true;
  labels = [ "dependencies" ];
  automerge = false;
  rebaseWhen = "conflicted";
  minimumReleaseAge = "14 days";
  internalChecksFilter = "strict";
  separateMajorMinor = true;
  separateMinorPatch = false;
  major.dependencyDashboardApproval = true;

  customManagers = [
    literalImages
    helmRepositories
    (helmTag "cogitator/kaneo/default.nix" "ghcr.io/usekaneo/kaneo")
    (helmTag "enginarium/redis-operator/default.nix" "quay.io/opstree/redis-operator")
    (helmTag "pharos/pocket-id/default.nix" "ghcr.io/pocket-id/pocket-id")
  ]
  ++ (if tofu then [ providerPins ] else [ ]);

  packageRules = [
    (
      matchDocker
      // {
        addLabels = [ "container" ];
        # Many OCI registry tag APIs (including GHCR/Quay) give no timestamp.
        minimumReleaseAgeBehaviour = "timestamp-optional";
      }
    )
    (
      matchDocker
      // {
        matchDepTypes = [ "nix-image" ];
        pinDigests = true;
      }
    )
    (
      matchDocker
      // {
        matchDepTypes = [ "helm-image" ];
        pinDigests = false;
      }
    )
    (
      imageApp
      // {
        additionalBranchPrefix = "${appKey}-";
        postUpgradeTasks = postUpgradeTasks "render" [
          "modules/noosphere/taghmata/nixidy/manifests/prod/**/*.yaml"
        ];
      }
    )
    (imageApp // imageGroup // { matchUpdateTypes = ordinaryUpdates; })
    (
      matchDocker
      // {
        matchFileNames = [ vllmFile ];
        additionalBranchPrefix = "phalanx-vllm-";
      }
    )
    (
      matchSearxng
      // imageGroup
      // {
        versioning = ''regex:^(?<major>[0-9]{4})\.(?<minor>[0-9]{1,2})\.(?<patch>[0-9]{1,2})-[0-9a-f]{7,12}$'';
        separateMajorMinor = false;
      }
    )
    (
      matchSearxng
      // {
        matchUpdateTypes = [ "major" ];
        dependencyDashboardApproval = false;
      }
    )
    {
      matchManagers = [ "github-actions" ];
      matchDepTypes = [
        "!action"
        "!workflow"
      ];
      enabled = false;
    }
    {
      matchManagers = [ "github-actions" ];
      matchDepTypes = [
        "action"
        "workflow"
      ];
      pinDigests = true;
      # Tag refs can lack timestamps when the digest source only gets a ref.
      minimumReleaseAgeBehaviour = "timestamp-optional";
    }
    (
      matchDocker
      // {
        description = "Keep coupled release pins and migration-sensitive apps owner-led";
        matchPackageNames = [
          "/(^|/)glance-k8s$/"
          "/(^|/)tautulli$/"
          "/(^|/)dxflrs/garage$/"
          "/(^|/)usekaneo/kaneo$/"
          "/(^|/)usememos/memos$/"
          "/(^|/)seerr/seerr$/"
          "/(^|/)pocket-id/pocket-id$/"
          "/(^|/)opstree/(redis-operator|redis|redis-sentinel)$/"
        ];
        enabled = false;
      }
    )
    (
      matchDocker
      // {
        description = "Forgejo and CNPG/Postgres majors require a migration or switchover";
        matchPackageNames = [
          "/(^|/)forgejo$/"
          "/(^|/)(cloudnative-pg|postgres(ql)?)$/"
        ];
        matchUpdateTypes = [ "major" ];
        enabled = false;
      }
    )
    (
      matchDocker
      // {
        matchPackageNames = [ "/(^|/)valkey$/" ];
        pinDigests = false;
      }
    )
    (
      matchDocker
      // {
        matchPackageNames = [ "/(^|/)valkey$/" ];
        matchUpdateTypes = [
          "major"
          "pinDigest"
          "digest"
        ];
        enabled = false;
      }
    )
    (
      matchDocker
      // {
        matchPackageNames = [ "/(^|/)couchdb$/" ];
        allowedVersions = ''/^3\.5\.[0-9]+$/'';
      }
    )
    (
      matchDocker
      // {
        description = "A stray tag, not a Lidarr release: it would win as the newest";
        matchPackageNames = [ "/(^|/)linuxserver/lidarr$/" ];
        allowedVersions = ''!/^8\.1\.2135$/'';
      }
    )
  ]
  ++ (
    if pilot then
      [
        (matchDocker // { enabled = false; })
        (matchSearxng // { enabled = true; })
        (
          matchDocker
          // {
            matchDepTypes = [ "helm-image" ];
            matchFileNames = [ obsidianFile ];
            matchPackageNames = [ "busybox" ];
            enabled = true;
          }
        )
      ]
    else
      [ ]
  )
  ++ (
    if tofu then
      [
        (
          matchProvider
          // {
            dependencyDashboardApproval = true;
            # Even non-breaking provider updates touch the same source and lock.
            # Keep each provider and its artifact refresh independently approvable.
            postUpgradeTasks = postUpgradeTasks "tofu" [
              providerFile
              ".terraform.lock.hcl"
            ];
          }
        )
        (
          matchProvider
          // {
            matchUpdateTypes = [ "major" ];
            enabled = false;
          }
        )
        (
          matchProvider
          // {
            # Keep the patch candidate visible when a newer 0.x minor is held.
            matchCurrentVersion = ''/^0\./'';
            separateMinorPatch = true;
          }
        )
        (
          matchProvider
          // {
            matchCurrentVersion = ''/^0\./'';
            matchUpdateTypes = [ "minor" ];
            enabled = false;
          }
        )
      ]
    else
      [ ]
  );
}
