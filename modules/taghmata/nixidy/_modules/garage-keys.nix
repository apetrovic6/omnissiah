# `garage.keys.<name>`: an S3 access key on one of the Garage clusters and the
# buckets it may use, declared by whichever application needs them.
#
#   garage.keys.pocket-id = {
#     cluster = "backup";
#     secret.namespace = "pocket-id";
#   };
#
# creates the bucket `pocket-id` and the key `pocket-id` on garage-backup, and
# has the operator write the credentials to the Secret `pocket-id-s3-secret-key`
# in the pocket-id namespace.
#
# A key is one of two kinds, decided by whether `secret` is set:
#
# - native (secret set): the GarageKey lives in `secret.namespace` and is
#   rendered into `applications.<secret.application>`. It imports its
#   credentials from the app Secret (importKey), writes that Secret into its own
#   namespace, and carries the permanent fence. A GarageReferenceGrant in
#   garage-operator lets it reference the GarageCluster and GarageBuckets across
#   namespaces.
#
# - operator-only (no secret): the GarageKey lives in garage-operator, next to
#   the clusters. Its credentials are either generated deterministically by the
#   operator or imported from a Secret in garage-operator (`importSecret`).
#
# GarageBuckets are always rendered in garage-operator, next to the clusters.
# That is also where they have always been: with auto-sync and prune on, an
# object that changed application would be deleted from one and created in the
# other, and deleting a GarageBucket deletes the bucket.
#
# New native keys (docs/manual.md "Garage keys"): a brand-new key has no app
# Secret to import from and no access key ID yet, so declare it with
# `importKey = false` and no `accessKeyId`. The operator then mints the key and
# writes the Secret. Once the key is Ready, add `accessKeyId` and KEEP
# `importKey = false`: the operator rejects adding importKey after creation,
# and the recorded id alone renders the permanent fence annotation.
{
  lib,
  config,
  ...
}:
let
  inherit (lib)
    mkOption
    types
    optionalAttrs
    mapAttrs
    mapAttrs'
    filterAttrs
    groupBy
    listToAttrs
    concatMap
    nameValuePair
    attrValues
    attrNames
    unique
    sort
    lessThan
    all
    ;

  namespace = "garage-operator";

  keyType = types.submodule (
    { name, ... }: {
      options = {
        cluster = mkOption {
          type = types.enum [
            "main"
            "backup"
          ];
          description = "The Garage cluster: garage-main (application data) or garage-backup (database backups).";
        };

        buckets = mkOption {
          type = types.listOf types.str;
          default = [ name ];
          description = "Buckets to create and give this key access to.";
        };

        bucketSpec = mkOption {
          type = types.attrsOf types.attrs;
          default = { };
          description = "Further GarageBucket spec per bucket, such as quotas or lifecycle rules.";
        };

        permissions = mkOption {
          type = types.submodule {
            options = {
              read = mkOption {
                type = types.bool;
                default = true;
                description = "Whether this key can read objects in its buckets.";
              };
              write = mkOption {
                type = types.bool;
                default = true;
                description = "Whether this key can write objects in its buckets.";
              };
            };
          };
          default = { };
          description = ''
            Object access granted to this key on each of its listed buckets.
            This does not change owner (default: true). Set owner = false
            as well for a read-only key that must not administer the bucket.
          '';
        };

        owner = mkOption {
          type = types.bool;
          default = true;
          description = ''
            Whether the key owns its buckets. Ownership is what authorises
            bucket-level calls such as PutBucketCors; reading and writing objects
            does not need it.
          '';
        };

        accessKeyId = mkOption {
          type = types.nullOr types.str;
          default = null;
          description = ''
            The key's Garage access key ID (public, not secret; e.g.
            GKadf12afc538a03eb9b97a3f5). Required on native keys that import
            their credentials: it is written into the permanent fence annotation.
            Leave unset on a brand-new native key (`importKey = false`).
          '';
        };

        importKey = mkOption {
          type = types.bool;
          default = true;
          description = ''
            Whether a native key imports its credentials from the app Secret
            named in `secret`. When false (a brand-new key with no Secret and no
            ID yet), the key is rendered without the import and without the
            fence, and the operator mints the key and writes the Secret. Once it
            is Ready, add `accessKeyId` for the fence and keep
            `importKey = false`. Ignored for operator-only keys (no `secret`).
          '';
        };

        importSecret = mkOption {
          type = types.nullOr types.str;
          default = null;
          description = ''
            Import the key pair from this Secret in the garage-operator namespace
            (keys access-key-id and secret-access-key) and do not generate one.
            For consumers outside the cluster, whose credentials come from a clan
            var.
          '';
        };

        secret = mkOption {
          default = null;
          description = "Have the operator write the credentials to a Secret in the key's own namespace (a native key).";
          type = types.nullOr (
            types.submodule (
              { config, ... }: {
                options = {
                  name = mkOption {
                    type = types.str;
                    default = "${name}-s3-secret-key";
                  };
                  namespace = mkOption {
                    type = types.str;
                    description = "Namespace the native GarageKey lives in and where the operator writes the Secret.";
                  };
                  application = mkOption {
                    type = types.str;
                    default = config.namespace;
                    defaultText = "secret.namespace";
                    description = ''
                      The ArgoCD application that renders the native GarageKey's
                      namespace. Defaults to the namespace; differs when one app
                      renders several namespaces (yarr is rendered by seerr,
                      observability by victoria-metrics).
                    '';
                  };
                  accessKeyIdKey = mkOption {
                    type = types.nullOr types.str;
                    default = "MINIO_ACCESS_KEY_ID";
                    description = "Key of the access key id in the Secret; null for the operator's default (access-key-id).";
                  };
                  secretAccessKeyKey = mkOption {
                    type = types.nullOr types.str;
                    default = "MINIO_SECRET_ACCESS_KEY";
                    description = "Key of the secret access key in the Secret; null for the operator's default (secret-access-key).";
                  };
                };
              }
            )
          );
        };
      };
    }
  );

  clusterRef = key: { name = "garage-${key.cluster}"; };

  bucketDefinitions = lib.groupBy (entry: entry.name) (
    concatMap (
      key:
      map (
        bucket:
        nameValuePair bucket {
          metadata = { inherit namespace; };
          spec = {
            clusterRef = clusterRef key;
          }
          // (key.bucketSpec.${bucket} or { });
        }
      ) key.buckets
    ) (attrValues config.garage.keys)
  );

  duplicateBuckets = builtins.attrNames (
    lib.filterAttrs (_: defs: builtins.length defs > 1) bucketDefinitions
  );

  keys = config.garage.keys;

  # Keys whose GarageKey lives in the app namespace (secret set).
  nativeKeys = filterAttrs (_: key: key.secret != null) keys;

  # Keys whose GarageKey stays in garage-operator (no secret).
  operatorKeys = filterAttrs (_: key: key.secret == null) keys;

  # The secretTemplate on the native key: the operator writes the Secret into
  # the key's own namespace.
  nativeSecretTemplate =
    key:
    {
      inherit (key.secret) name;
    }
    // optionalAttrs (key.secret.accessKeyIdKey != null) { inherit (key.secret) accessKeyIdKey; }
    // optionalAttrs (key.secret.secretAccessKeyKey != null) {
      inherit (key.secret) secretAccessKeyKey;
    };

  # The operator-only key's spec: clusterRef defaults to the key's namespace,
  # buckets by name, and optionally an import of the credentials from
  # garage-operator.
  operatorKeySpec =
    key:
    {
      clusterRef = clusterRef key;
      bucketPermissions = map (bucket: {
        bucketRef.name = bucket;
        inherit (key.permissions) read write;
        inherit (key) owner;
      }) key.buckets;
    }
    // optionalAttrs (key.importSecret != null) {
      importKey.secretRef = {
        name = key.importSecret;
        inherit namespace;
      };
    };

  # The operator-only GarageKey, rendered in garage-operator.
  operatorKey = key: {
    metadata = {
      inherit namespace;
    };
    spec = operatorKeySpec key;
  };

  # The native key imports the existing app Secret (same namespace, so
  # importKey.secretRef needs no namespace) and adopts the Garage key with the
  # same ID. The accessKeyIdKey / secretAccessKeyKey are the operator's
  # defaults when the template left them null. With `importKey = false` (a
  # brand-new key) there is no import and no fence: the operator mints the key
  # and writes the Secret.
  nativeKey = key: {
    metadata = {
      namespace = key.secret.namespace;
    }
    # Permanent fence (owner, 2026-12-12) once the native key owns its Secret:
    # a deleted GarageKey then refuses finalization instead of destroying the
    # Garage key, the Retain policy the operator lacks. Not on a brand-new key:
    # the first import would reject a mismatching annotation. Disaster recovery
    # onto a fresh cluster must drop it for the first import (docs/manual.md
    # "Garage keys").
    #
    # Also on an operator-minted key (`importKey = false`) once its id is
    # recorded: the operator rejects adding `importKey` after creation
    # ("importKey is immutable", zot 2026-12-14), but the annotation alone is
    # the fence (Batch 0). So such keys keep `importKey = false` and get
    # `accessKeyId`.
    // optionalAttrs (key.importKey || key.accessKeyId != null) {
      annotations."garage.rajsingh.info/resolved-import-access-key-id" = "FENCED-${key.accessKeyId}";
    };
    spec = {
      clusterRef = {
        name = "garage-${key.cluster}";
        inherit namespace;
      };
      bucketPermissions = map (bucket: {
        bucketRef = {
          name = bucket;
          inherit namespace;
        };
        inherit (key.permissions) read write;
        inherit (key) owner;
      }) key.buckets;
      secretTemplate = nativeSecretTemplate key;
    }
    // optionalAttrs key.importKey {
      importKey = {
        secretRef.name = key.secret.name;
        accessKeyIdKey =
          if key.secret.accessKeyIdKey != null then key.secret.accessKeyIdKey else "access-key-id";
        secretAccessKeyKey =
          if key.secret.secretAccessKeyKey != null then
            key.secret.secretAccessKeyKey
          else
            "secret-access-key";
      };
    };
  };

  # One GarageReferenceGrant per consumer namespace, in garage-operator. It
  # allows a GarageKey in that namespace to reference the GarageCluster and the
  # GarageBuckets the keys there use (bucketScope defaults to Referenced, so
  # each bucket needs its own entry).
  grant =
    ns: keysInNs:
    let
      clusters = sort lessThan (unique (map (key: "garage-${key.cluster}") keysInNs));
      buckets = sort lessThan (unique (concatMap (key: key.buckets) keysInNs));
    in
    {
      metadata = { inherit namespace; };
      spec = {
        from = [
          {
            kind = "GarageKey";
            namespace = ns;
          }
        ];
        to =
          map (c: {
            kind = "GarageCluster";
            name = c;
          }) clusters
          ++ map (b: {
            kind = "GarageBucket";
            name = b;
          }) buckets;
      };
    };

  grants = mapAttrs' (ns: keysInNs: nameValuePair "garagekeys-from-${ns}" (grant ns keysInNs)) (
    groupBy (key: key.secret.namespace) (attrValues nativeKeys)
  );

  nativeKeysByApp = groupBy (keyName: nativeKeys.${keyName}.secret.application) (
    attrNames nativeKeys
  );
in
{
  options.garage.keys = mkOption {
    type = types.attrsOf keyType;
    default = { };
    description = "Garage access keys and their buckets.";
  };

  config = {
    nixidy.assertions = [
      {
        assertion = all (key: key.secret == null || !key.importKey || key.accessKeyId != null) (
          attrValues keys
        );
        message = "garage.keys: a native key that imports its credentials (importKey) requires accessKeyId (the public key ID) for the fence annotation; set importKey = false for a brand-new key that has no ID yet.";
      }
    ];

    applications = {
      garage-operator.resources = {
        garageKeys = mapAttrs (_: operatorKey) operatorKeys;

        garageBuckets =
          assert lib.assertMsg (duplicateBuckets == [ ])
            "garage.keys: each GarageBucket must be defined by only one key; duplicate buckets: ${lib.concatStringsSep ", " duplicateBuckets}";
          mapAttrs (_: defs: (builtins.head defs).value) bucketDefinitions;

        garageReferenceGrants = grants;
      };
    }
    // mapAttrs (app: keyNames: {
      resources.garageKeys = listToAttrs (
        map (keyName: nameValuePair keyName (nativeKey nativeKeys.${keyName})) keyNames
      );
    }) nativeKeysByApp;
  };
}
