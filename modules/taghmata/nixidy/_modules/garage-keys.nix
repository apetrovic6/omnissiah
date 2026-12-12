# `garage.keys.<name>`: an S3 access key on one of the Garage clusters and the
# buckets it may use, declared by whichever application needs them.
#
#   garage.keys.pocket-id = {
#     cluster = "backup";
#     secret.namespace = "pocket-id";
#   };
#
# creates the bucket `pocket-id` and the key `pocket-id` on garage-backup, and has
# the operator write the credentials to the Secret `pocket-id-s3-secret-key`,
# which reflector copies into the pocket-id namespace.
#
# Wherever it is declared, the GarageKey and GarageBucket are rendered into the
# garage-operator application, next to the clusters. That is also where they
# have always been: with auto-sync and prune on, an object that changed
# application would be deleted from one and created in the other, and deleting
# a GarageBucket deletes the bucket.
#
# Migration away from reflector (retire-reflector plan): each key's `stage`
# moves it from the reflected layout to a native GarageKey in the consumer
# namespace. The old GarageKey is fenced before it is removed so that ArgoCD
# pruning it can never delete the real Garage key (a deleted Garage key's ID is
# a permanent tombstone).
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

        stage = mkOption {
          type = types.enum [
            "reflected"
            "fenced"
            "both"
            "native"
          ];
          default = "reflected";
          description = ''
            Where this key is in the reflector retirement:
            - reflected: as before, the GarageKey lives in garage-operator and
              reflector copies its Secret into the consumer namespace.
            - fenced: like reflected, plus the fence annotation on the old key
              and the GarageReferenceGrant the native key will need.
            - both: fenced plus the new native GarageKey in the consumer
              namespace (the Secret is not adopted yet, so it stays a mirror).
            - native: the old GarageKey and its reflector annotations are gone;
              the grant and the native key stay.
          '';
        };

        accessKeyId = mkOption {
          type = types.nullOr types.str;
          default = null;
          description = ''
            The key's Garage access key ID (public, not secret; e.g.
            GKadf12afc538a03eb9b97a3f5). Required when stage is fenced or both,
            where it is written into the fence annotation that stops the
            finalizer from deleting the Garage key.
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
          description = "Have the operator write the credentials to a Secret, reflected into the consumer's namespace.";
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
                    description = "Namespace reflector copies the Secret into (and, once native, where the GarageKey lives).";
                  };
                  application = mkOption {
                    type = types.str;
                    default = config.namespace;
                    defaultText = "secret.namespace";
                    description = ''
                      The ArgoCD application that renders the consumer namespace,
                      where the native GarageKey is rendered once stage is both or
                      native. Defaults to the namespace; differs when one app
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

  # ---- reflector retirement stages ----

  keys = config.garage.keys;

  # The old GarageKey in garage-operator, still rendered for these stages.
  oldKeys = filterAttrs (_: key: key.stage != "native") keys;

  # Keys that need a cross-namespace GarageReferenceGrant: everything that has
  # moved past "reflected".
  grantedKeys = filterAttrs (_: key: key.stage != "reflected") keys;

  # The native GarageKey in the consumer namespace, rendered for these stages.
  newKeys = filterAttrs (_: key: key.stage == "both" || key.stage == "native") keys;

  reflectorAnnotations = key: {
    "reflector.v1.k8s.emberstack.com/reflection-allowed" = "true";
    "reflector.v1.k8s.emberstack.com/reflection-allowed-namespaces" = key.secret.namespace;
    "reflector.v1.k8s.emberstack.com/reflection-auto-enabled" = "true";
    "reflector.v1.k8s.emberstack.com/reflection-auto-namespaces" = key.secret.namespace;
  };

  # The secretTemplate on the old (reflected) key: the template keys plus the
  # four reflector annotations.
  oldSecretTemplate =
    key:
    {
      inherit (key.secret) name;
      annotations = reflectorAnnotations key;
    }
    // optionalAttrs (key.secret.accessKeyIdKey != null) { inherit (key.secret) accessKeyIdKey; }
    // optionalAttrs (key.secret.secretAccessKeyKey != null) {
      inherit (key.secret) secretAccessKeyKey;
    };

  # The secretTemplate on the native key: identical to today minus the reflector
  # annotations, so the operator writes the Secret into the key's own namespace.
  nativeSecretTemplate =
    key:
    {
      inherit (key.secret) name;
    }
    // optionalAttrs (key.secret.accessKeyIdKey != null) { inherit (key.secret) accessKeyIdKey; }
    // optionalAttrs (key.secret.secretAccessKeyKey != null) {
      inherit (key.secret) secretAccessKeyKey;
    };

  # The old key's spec: clusterRef defaults to the key's namespace, buckets by
  # name, and optionally an import of the credentials from garage-operator.
  oldKeySpec =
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
    }
    // optionalAttrs (key.secret != null) {
      secretTemplate = oldSecretTemplate key;
    };

  # The old GarageKey, with the fence annotation once fenced/both. The fence
  # value must not equal the real ID; it stops the finalizer (and so the remote
  # DeleteKey) when ArgoCD eventually prunes the key, leaving the Garage key
  # intact for a human to recover.
  oldKey = key: {
    metadata = {
      inherit namespace;
    }
    // optionalAttrs (key.stage == "fenced" || key.stage == "both") {
      annotations."garage.rajsingh.info/resolved-import-access-key-id" = "FENCED-${key.accessKeyId}";
    };
    spec = oldKeySpec key;
  };

  # The native key imports the existing mirror Secret (same namespace, so
  # importKey.secretRef needs no namespace) and adopts the Garage key with the
  # same ID. The accessKeyIdKey / secretAccessKeyKey are the operator's
  # defaults when the template left them null.
  nativeKey = key: {
    metadata = {
      namespace = key.secret.namespace;
    }
    # Permanent fence (owner, 2026-12-12) once the native key owns its Secret:
    # a deleted GarageKey then refuses finalization instead of destroying the
    # Garage key, the Retain policy the operator lacks. Not at stage both: the
    # first import would reject a mismatching annotation. Disaster recovery onto a
    # fresh cluster must drop it for the first import (docs/manual.md "Garage keys").
    // optionalAttrs (key.stage == "native") {
      annotations."garage.rajsingh.info/resolved-import-access-key-id" = "FENCED-${key.accessKeyId}";
    };
    spec = {
      clusterRef = {
        name = "garage-${key.cluster}";
        inherit namespace;
      };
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
      bucketPermissions = map (bucket: {
        bucketRef = {
          name = bucket;
          inherit namespace;
        };
        inherit (key.permissions) read write;
        inherit (key) owner;
      }) key.buckets;
      secretTemplate = nativeSecretTemplate key;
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
    groupBy (key: key.secret.namespace) (attrValues grantedKeys)
  );

  newKeysByApp = groupBy (keyName: newKeys.${keyName}.secret.application) (attrNames newKeys);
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
        assertion = all (key: key.stage == "reflected" || key.accessKeyId != null) (attrValues keys);
        message = "garage.keys: stage fenced, both or native requires accessKeyId (the public key ID) for the fence annotation.";
      }
      {
        assertion = all (key: key.stage != "both" && key.stage != "native" || key.secret != null) (
          attrValues keys
        );
        message = "garage.keys: stage both or native requires secret (the native key imports the mirror Secret and must not be generated).";
      }
    ];

    applications = {
      garage-operator.resources = {
        garageKeys = mapAttrs (_: oldKey) oldKeys;

        garageBuckets =
          assert lib.assertMsg (duplicateBuckets == [ ])
            "garage.keys: each GarageBucket must be defined by only one key; duplicate buckets: ${lib.concatStringsSep ", " duplicateBuckets}";
          mapAttrs (_: defs: (builtins.head defs).value) bucketDefinitions;

        garageReferenceGrants = grants;
      };
    }
    // mapAttrs (app: keyNames: {
      resources.garageKeys = listToAttrs (
        map (keyName: nameValuePair keyName (nativeKey newKeys.${keyName})) keyNames
      );
    }) newKeysByApp;
  };
}
