# This file was generated with nixidy resource generator, do not edit.
{
  lib,
  options,
  config,
  ...
}:

with lib;

let
  hasAttrNotNull = attr: set: hasAttr attr set && set.${attr} != null;

  attrsToList =
    values:
    if values != null then
      sort (
        a: b:
        if (hasAttrNotNull "_priority" a && hasAttrNotNull "_priority" b) then
          a._priority < b._priority
        else
          false
      ) (mapAttrsToList (n: v: v) values)
    else
      values;

  getDefaults =
    resource: group: version: kind:
    catAttrs "default" (
      filter (
        default:
        (default.resource == null || default.resource == resource)
        && (default.group == null || default.group == group)
        && (default.version == null || default.version == version)
        && (default.kind == null || default.kind == kind)
      ) config.defaults
    );

  types = lib.types // rec {
    str = mkOptionType {
      name = "str";
      description = "string";
      check = isString;
      merge = mergeEqualOption;
    };

    # Either value of type `finalType` or `coercedType`, the latter is
    # converted to `finalType` using `coerceFunc`.
    coercedTo =
      coercedType: coerceFunc: finalType:
      mkOptionType rec {
        inherit (finalType) getSubOptions getSubModules;

        name = "coercedTo";
        description = "${finalType.description} or ${coercedType.description}";
        check = x: finalType.check x || coercedType.check x;
        merge =
          loc: defs:
          let
            coerceVal =
              val:
              if finalType.check val then
                val
              else
                let
                  coerced = coerceFunc val;
                in
                assert finalType.check coerced;
                coerced;

          in
          finalType.merge loc (map (def: def // { value = coerceVal def.value; }) defs);
        substSubModules = m: coercedTo coercedType coerceFunc (finalType.substSubModules m);
        typeMerge = t1: t2: null;
        functor = (defaultFunctor name) // {
          wrapped = finalType;
        };
      };

    # Numeric bounds.
    withMinimum =
      min: base:
      lib.types.addCheck base (x: x >= min)
      // {
        description = "${base.description} (minimum ${toString min})";
      };
    withMaximum =
      max: base:
      lib.types.addCheck base (x: x <= max)
      // {
        description = "${base.description} (maximum ${toString max})";
      };
    withExclusiveMinimum =
      min: base:
      lib.types.addCheck base (x: x > min)
      // {
        description = "${base.description} (exclusive minimum ${toString min})";
      };
    withExclusiveMaximum =
      max: base:
      lib.types.addCheck base (x: x < max)
      // {
        description = "${base.description} (exclusive maximum ${toString max})";
      };
    withMultipleOf =
      m: base:
      lib.types.addCheck base (x: mod x m == 0)
      // {
        description = "${base.description} (multiple of ${toString m})";
      };

    # String constraints.
    withMinLength =
      n: base:
      lib.types.addCheck base (x: stringLength x >= n)
      // {
        description = "${base.description} (min length ${toString n})";
      };
    withMaxLength =
      n: base:
      lib.types.addCheck base (x: stringLength x <= n)
      // {
        description = "${base.description} (max length ${toString n})";
      };
  };

  mkOptionDefault = mkOverride 1001;

  mergeValuesByKey =
    attrMergeKey: listMergeKeys: values:
    listToAttrs (
      imap0 (
        i: value:
        nameValuePair (
          if hasAttr attrMergeKey value then
            if isAttrs value.${attrMergeKey} then
              toString value.${attrMergeKey}.content
            else
              (toString value.${attrMergeKey})
          else
            # generate merge key for list elements if it's not present
            "__kubenix_list_merge_key_"
            + (concatStringsSep "" (
              map (
                key: if isAttrs value.${key} then toString value.${key}.content else (toString value.${key})
              ) listMergeKeys
            ))
        ) (value // { _priority = i; })
      ) values
    );

  submoduleOf =
    ref:
    types.submodule (
      { name, ... }: {
        options = definitions."${ref}".options or { };
        config = definitions."${ref}".config or { };
      }
    );

  globalSubmoduleOf =
    ref:
    types.submodule (
      { name, ... }: {
        options = config.definitions."${ref}".options or { };
        config = config.definitions."${ref}".config or { };
      }
    );

  submoduleWithMergeOf =
    ref: mergeKey:
    types.submodule (
      { name, ... }:
      let
        convertName =
          name: if definitions."${ref}".options.${mergeKey}.type == types.int then toInt name else name;
      in
      {
        options = definitions."${ref}".options // {
          # position in original array
          _priority = mkOption {
            type = types.nullOr types.int;
            default = null;
            internal = true;
          };
        };
        config = definitions."${ref}".config // {
          ${mergeKey} = mkOverride 1002 (
            # use name as mergeKey only if it is not coming from mergeValuesByKey
            if (!hasPrefix "__kubenix_list_merge_key_" name) then convertName name else null
          );
        };
      }
    );

  submoduleForDefinition =
    ref: resource: kind: group: version:
    let
      apiVersion = if group == "core" then version else "${group}/${version}";
    in
    types.submodule (
      { name, ... }: {
        inherit (definitions."${ref}") options;

        imports = getDefaults resource group version kind;
        config = mkMerge [
          definitions."${ref}".config
          {
            kind = mkOptionDefault kind;
            apiVersion = mkOptionDefault apiVersion;

            # metdata.name cannot use option default, due deep config
            metadata.name = mkOptionDefault name;
          }
        ];
      }
    );

  coerceAttrsOfSubmodulesToListByKey =
    ref: attrMergeKey: listMergeKeys:
    (types.coercedTo (types.listOf (submoduleOf ref)) (mergeValuesByKey attrMergeKey listMergeKeys) (
      types.attrsOf (submoduleWithMergeOf ref attrMergeKey)
    ));

  definitions = {
    "kaniop.rs.v1alpha1.KanidmBackup" = {

      options = {
        "apiVersion" = mkOption {
          description = "\nAPIVersion defines the versioned schema of this representation of an object.\nServers should convert recognized schemas to the latest internal value, and\nmay reject unrecognized values.\nMore info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#resources\n";
          type = (types.nullOr types.str);
        };
        "kind" = mkOption {
          description = "\nKind is a string value representing the REST resource this object represents.\nServers may infer this from the endpoint the client submits requests to.\nCannot be updated.\nIn CamelCase.\nMore info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#types-kinds\n";
          type = (types.nullOr types.str);
        };
        "metadata" = mkOption {
          description = "Standard object's metadata. More info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#metadata";
          type = (types.nullOr (globalSubmoduleOf "io.k8s.apimachinery.pkg.apis.meta.v1.ObjectMeta"));
        };
        "spec" = mkOption {
          description = "";
          type = (submoduleOf "kaniop.rs.v1alpha1.KanidmBackupSpec");
        };
        "status" = mkOption {
          description = "";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1alpha1.KanidmBackupStatus"));
        };
      };

      config = {
        "apiVersion" = mkOverride 1002 null;
        "kind" = mkOverride 1002 null;
        "metadata" = mkOverride 1002 null;
        "status" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1alpha1.KanidmBackupRepository" = {

      options = {
        "apiVersion" = mkOption {
          description = "\nAPIVersion defines the versioned schema of this representation of an object.\nServers should convert recognized schemas to the latest internal value, and\nmay reject unrecognized values.\nMore info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#resources\n";
          type = (types.nullOr types.str);
        };
        "kind" = mkOption {
          description = "\nKind is a string value representing the REST resource this object represents.\nServers may infer this from the endpoint the client submits requests to.\nCannot be updated.\nIn CamelCase.\nMore info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#types-kinds\n";
          type = (types.nullOr types.str);
        };
        "metadata" = mkOption {
          description = "Standard object's metadata. More info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#metadata";
          type = (types.nullOr (globalSubmoduleOf "io.k8s.apimachinery.pkg.apis.meta.v1.ObjectMeta"));
        };
        "spec" = mkOption {
          description = "";
          type = (submoduleOf "kaniop.rs.v1alpha1.KanidmBackupRepositorySpec");
        };
        "status" = mkOption {
          description = "";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1alpha1.KanidmBackupRepositoryStatus"));
        };
      };

      config = {
        "apiVersion" = mkOverride 1002 null;
        "kind" = mkOverride 1002 null;
        "metadata" = mkOverride 1002 null;
        "status" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1alpha1.KanidmBackupRepositorySpec" = {

      options = {
        "authentication" = mkOption {
          description = "Authentication configuration for writer, reader, and deleter roles. These fields are mutable and can be updated to rotate credentials.";
          type = (submoduleOf "kaniop.rs.v1alpha1.KanidmBackupRepositorySpecAuthentication");
        };
        "encryption" = mkOption {
          description = "Encryption configuration for backup payloads. Supports provider-managed SSE (providerManaged),\nprovider KMS SSE (providerKms), and client-side envelope encryption (clientSide). When absent, no encryption is applied.\nThis field is mutable, but once a backup has been created with a given encryption configuration, the mode, keyId, and keyRef sub-fields become immutable.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1alpha1.KanidmBackupRepositorySpecEncryption"));
        };
        "limits" = mkOption {
          description = "Transport limits and safety retention. This field is mutable.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1alpha1.KanidmBackupRepositorySpecLimits"));
        };
        "s3" = mkOption {
          description = "S3-compatible storage configuration. The bucket, prefix, and endpoint fields are immutable after the repository has been used.";
          type = (submoduleOf "kaniop.rs.v1alpha1.KanidmBackupRepositorySpecS3");
        };
      };

      config = {
        "encryption" = mkOverride 1002 null;
        "limits" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1alpha1.KanidmBackupRepositorySpecAuthentication" = {

      options = {
        "deleter" = mkOption {
          description = "";
          type = (submoduleOf "kaniop.rs.v1alpha1.KanidmBackupRepositorySpecAuthenticationDeleter");
        };
        "reader" = mkOption {
          description = "";
          type = (submoduleOf "kaniop.rs.v1alpha1.KanidmBackupRepositorySpecAuthenticationReader");
        };
        "writer" = mkOption {
          description = "";
          type = (submoduleOf "kaniop.rs.v1alpha1.KanidmBackupRepositorySpecAuthenticationWriter");
        };
      };

      config = { };

    };
    "kaniop.rs.v1alpha1.KanidmBackupRepositorySpecAuthenticationDeleter" = {

      options = {
        "secretRef" = mkOption {
          description = "";
          type = (
            types.nullOr (
              submoduleOf "kaniop.rs.v1alpha1.KanidmBackupRepositorySpecAuthenticationDeleterSecretRef"
            )
          );
        };
        "workloadIdentity" = mkOption {
          description = "";
          type = (
            types.nullOr (
              submoduleOf "kaniop.rs.v1alpha1.KanidmBackupRepositorySpecAuthenticationDeleterWorkloadIdentity"
            )
          );
        };
      };

      config = {
        "secretRef" = mkOverride 1002 null;
        "workloadIdentity" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1alpha1.KanidmBackupRepositorySpecAuthenticationDeleterSecretRef" = {

      options = {
        "name" = mkOption {
          description = "";
          type = types.str;
        };
      };

      config = { };

    };
    "kaniop.rs.v1alpha1.KanidmBackupRepositorySpecAuthenticationDeleterWorkloadIdentity" = {

      options = {
        "audience" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "audience" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1alpha1.KanidmBackupRepositorySpecAuthenticationReader" = {

      options = {
        "secretRef" = mkOption {
          description = "";
          type = (
            types.nullOr (
              submoduleOf "kaniop.rs.v1alpha1.KanidmBackupRepositorySpecAuthenticationReaderSecretRef"
            )
          );
        };
        "workloadIdentity" = mkOption {
          description = "";
          type = (
            types.nullOr (
              submoduleOf "kaniop.rs.v1alpha1.KanidmBackupRepositorySpecAuthenticationReaderWorkloadIdentity"
            )
          );
        };
      };

      config = {
        "secretRef" = mkOverride 1002 null;
        "workloadIdentity" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1alpha1.KanidmBackupRepositorySpecAuthenticationReaderSecretRef" = {

      options = {
        "name" = mkOption {
          description = "";
          type = types.str;
        };
      };

      config = { };

    };
    "kaniop.rs.v1alpha1.KanidmBackupRepositorySpecAuthenticationReaderWorkloadIdentity" = {

      options = {
        "audience" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "audience" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1alpha1.KanidmBackupRepositorySpecAuthenticationWriter" = {

      options = {
        "secretRef" = mkOption {
          description = "";
          type = (
            types.nullOr (
              submoduleOf "kaniop.rs.v1alpha1.KanidmBackupRepositorySpecAuthenticationWriterSecretRef"
            )
          );
        };
        "workloadIdentity" = mkOption {
          description = "";
          type = (
            types.nullOr (
              submoduleOf "kaniop.rs.v1alpha1.KanidmBackupRepositorySpecAuthenticationWriterWorkloadIdentity"
            )
          );
        };
      };

      config = {
        "secretRef" = mkOverride 1002 null;
        "workloadIdentity" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1alpha1.KanidmBackupRepositorySpecAuthenticationWriterSecretRef" = {

      options = {
        "name" = mkOption {
          description = "";
          type = types.str;
        };
      };

      config = { };

    };
    "kaniop.rs.v1alpha1.KanidmBackupRepositorySpecAuthenticationWriterWorkloadIdentity" = {

      options = {
        "audience" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "audience" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1alpha1.KanidmBackupRepositorySpecEncryption" = {

      options = {
        "keyId" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "keyRef" = mkOption {
          description = "";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1alpha1.KanidmBackupRepositorySpecEncryptionKeyRef"));
        };
        "mode" = mkOption {
          description = "";
          type = (
            types.enum [
              "providerManaged"
              "providerKms"
              "clientSide"
            ]
          );
        };
      };

      config = {
        "keyId" = mkOverride 1002 null;
        "keyRef" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1alpha1.KanidmBackupRepositorySpecEncryptionKeyRef" = {

      options = {
        "key" = mkOption {
          description = "Key in the Secret containing the 32-byte KEK, raw or base64-encoded.";
          type = (types.nullOr types.str);
        };
        "name" = mkOption {
          description = "Name of the Secret containing the client-side key encryption key (KEK).";
          type = types.str;
        };
      };

      config = {
        "key" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1alpha1.KanidmBackupRepositorySpecLimits" = {

      options = {
        "maxConcurrentParts" = mkOption {
          description = "";
          type = (types.nullOr (types.withMinimum 0.000000 types.int));
        };
        "maxDownloadBytesPerSecond" = mkOption {
          description = "";
          type = (types.nullOr (types.withMinimum 0.000000 types.int));
        };
        "maxUploadBytesPerSecond" = mkOption {
          description = "";
          type = (types.nullOr (types.withMinimum 0.000000 types.int));
        };
        "safetyBackupMinRetention" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "maxConcurrentParts" = mkOverride 1002 null;
        "maxDownloadBytesPerSecond" = mkOverride 1002 null;
        "maxUploadBytesPerSecond" = mkOverride 1002 null;
        "safetyBackupMinRetention" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1alpha1.KanidmBackupRepositorySpecS3" = {

      options = {
        "bucket" = mkOption {
          description = "S3 bucket name. Must not be empty.\n\nThis field is immutable after the repository has been used. To use a different bucket, delete this Repository and create a new one.";
          type = types.str;
        };
        "caBundleRef" = mkOption {
          description = "Reference to a same-namespace ConfigMap containing a PEM-encoded CA bundle.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1alpha1.KanidmBackupRepositorySpecS3CaBundleRef"));
        };
        "endpoint" = mkOption {
          description = "S3 endpoint URL. Must use HTTPS unless insecure is enabled.\n\nThis field is immutable after the repository has been used. To use a different endpoint, delete this Repository and create a new one.";
          type = types.str;
        };
        "forcePathStyle" = mkOption {
          description = "Use path-style addressing (http://endpoint/bucket) instead of virtual-hosted-style (http://bucket.endpoint).";
          type = (types.nullOr types.bool);
        };
        "insecure" = mkOption {
          description = "Allow HTTP endpoints. Not recommended for production use.";
          type = (types.nullOr types.bool);
        };
        "prefix" = mkOption {
          description = "Prefix within the bucket. Must not contain path traversal segments (..).\n\nThis field is immutable after the repository has been used. To use a different prefix, delete this Repository and create a new one.";
          type = types.str;
        };
        "region" = mkOption {
          description = "AWS region. Required for all S3-compatible providers.";
          type = types.str;
        };
      };

      config = {
        "caBundleRef" = mkOverride 1002 null;
        "forcePathStyle" = mkOverride 1002 null;
        "insecure" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1alpha1.KanidmBackupRepositorySpecS3CaBundleRef" = {

      options = {
        "key" = mkOption {
          description = "Key in the ConfigMap containing a PEM-encoded CA bundle.";
          type = types.str;
        };
        "name" = mkOption {
          description = "Name of the ConfigMap containing trusted CA certificates.";
          type = types.str;
        };
      };

      config = { };

    };
    "kaniop.rs.v1alpha1.KanidmBackupRepositoryStatus" = {

      options = {
        "conditions" = mkOption {
          description = "";
          type = (
            types.nullOr (
              types.listOf (submoduleOf "kaniop.rs.v1alpha1.KanidmBackupRepositoryStatusConditions")
            )
          );
        };
        "observedGeneration" = mkOption {
          description = "";
          type = (types.nullOr types.int);
        };
        "usageStarted" = mkOption {
          description = "Permanently locks the encryption identity once backup transport can start or\nan existing backup is observed. None preserves fail-closed legacy status.";
          type = (types.nullOr types.bool);
        };
      };

      config = {
        "conditions" = mkOverride 1002 null;
        "observedGeneration" = mkOverride 1002 null;
        "usageStarted" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1alpha1.KanidmBackupRepositoryStatusConditions" = {

      options = {
        "lastTransitionTime" = mkOption {
          description = "lastTransitionTime is the last time the condition transitioned from one status to another. This should be when the underlying condition changed.  If that is not known, then using the time when the API field changed is acceptable.";
          type = types.str;
        };
        "message" = mkOption {
          description = "message is a human readable message indicating details about the transition. This may be an empty string.";
          type = types.str;
        };
        "observedGeneration" = mkOption {
          description = "observedGeneration represents the .metadata.generation that the condition was set based upon. For instance, if .metadata.generation is currently 12, but the .status.conditions[x].observedGeneration is 9, the condition is out of date with respect to the current state of the instance.";
          type = (types.nullOr types.int);
        };
        "reason" = mkOption {
          description = "reason contains a programmatic identifier indicating the reason for the condition's last transition. Producers of specific condition types may define expected values and meanings for this field, and whether the values are considered a guaranteed API. The value should be a CamelCase string. This field may not be empty.";
          type = types.str;
        };
        "status" = mkOption {
          description = "status of the condition, one of True, False, Unknown.";
          type = types.str;
        };
        "type" = mkOption {
          description = "type of condition in CamelCase or in foo.example.com/CamelCase.";
          type = types.str;
        };
      };

      config = {
        "observedGeneration" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1alpha1.KanidmBackupSchedule" = {

      options = {
        "apiVersion" = mkOption {
          description = "\nAPIVersion defines the versioned schema of this representation of an object.\nServers should convert recognized schemas to the latest internal value, and\nmay reject unrecognized values.\nMore info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#resources\n";
          type = (types.nullOr types.str);
        };
        "kind" = mkOption {
          description = "\nKind is a string value representing the REST resource this object represents.\nServers may infer this from the endpoint the client submits requests to.\nCannot be updated.\nIn CamelCase.\nMore info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#types-kinds\n";
          type = (types.nullOr types.str);
        };
        "metadata" = mkOption {
          description = "Standard object's metadata. More info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#metadata";
          type = (types.nullOr (globalSubmoduleOf "io.k8s.apimachinery.pkg.apis.meta.v1.ObjectMeta"));
        };
        "spec" = mkOption {
          description = "";
          type = (submoduleOf "kaniop.rs.v1alpha1.KanidmBackupScheduleSpec");
        };
        "status" = mkOption {
          description = "";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1alpha1.KanidmBackupScheduleStatus"));
        };
      };

      config = {
        "apiVersion" = mkOverride 1002 null;
        "kind" = mkOverride 1002 null;
        "metadata" = mkOverride 1002 null;
        "status" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1alpha1.KanidmBackupScheduleSpec" = {

      options = {
        "concurrencyPolicy" = mkOption {
          description = "Concurrency policy. Must be 'Forbid'.";
          type = (types.nullOr types.str);
        };
        "jitterSeconds" = mkOption {
          description = "Random jitter in seconds added to the schedule to avoid thundering herd.";
          type = (types.nullOr (types.withMinimum 0.000000 types.int));
        };
        "kanidmRef" = mkOption {
          description = "Reference to the Kanidm instance to back up. Only one KanidmBackupSchedule may target a given Kanidm at a time.\n\nThis field is immutable after creation. To target a different Kanidm, delete this Schedule and create a new one.\nExisting Backup CRs and remote S3 data are not affected by Schedule deletion.";
          type = (submoduleOf "kaniop.rs.v1alpha1.KanidmBackupScheduleSpecKanidmRef");
        };
        "localVersions" = mkOption {
          description = "Number of local backup versions to retain on the Kanidm PVC under /data/backups.\n\nMinimum 2: with a single version Kanidm deletes each backup file when it writes the next one, before the\ntransport sidecar can upload it.";
          type = (types.nullOr (types.withMinimum 0.000000 types.int));
        };
        "repositoryRef" = mkOption {
          description = "Reference to the KanidmBackupRepository where backups will be stored.\n\nThis field is immutable after creation. To use a different repository, delete this Schedule and create a new one.\nExisting Backup CRs and remote S3 data are not affected by Schedule deletion.";
          type = (submoduleOf "kaniop.rs.v1alpha1.KanidmBackupScheduleSpecRepositoryRef");
        };
        "retention" = mkOption {
          description = "Retention policy for remote backups in the repository. Applied at discovery time based on the current Schedule spec.\n\nThis field is immutable after creation. To change retention policy, delete this Schedule and create a new one.\nExisting Backup CRs and remote S3 data are not affected by Schedule deletion; retention is applied at discovery\ntime based on the current Schedule spec.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1alpha1.KanidmBackupScheduleSpecRetention"));
        };
        "schedule" = mkOption {
          description = "Cron schedule for Kanidm's online backup. Kaniop renders this into Kanidm's [online_backup] configuration.\n\nAccepts 5 fields (min hour dom month dow), 6 fields (sec min hour dom month dow), 7 fields (with year) or a\nshorthand such as `@daily`. The expression must match at least one future date: Kanidm refuses to start with a\nschedule that never fires (for example `0 0 31 2 *`), so such schedules are rejected.\n\nThis field is immutable after creation. To change the schedule, delete this KanidmBackupSchedule and create a new one.\nExisting Backup CRs and remote S3 data are not affected by Schedule deletion.\n\nThe online backup transport is experimental (see TransportExperimental condition). Kanidm has no documented\ncompletion contract; Kaniop does not report production backup success based on file stability heuristics alone.";
          type = types.str;
        };
        "suspend" = mkOption {
          description = "Suspend the backup schedule. When true, Kaniop pauses the online backup configuration on the Kanidm primary.\nThis field is mutable and can be changed at any time.";
          type = (types.nullOr types.bool);
        };
        "timeZone" = mkOption {
          description = "Time zone for the cron schedule. Defaults to UTC.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "concurrencyPolicy" = mkOverride 1002 null;
        "jitterSeconds" = mkOverride 1002 null;
        "localVersions" = mkOverride 1002 null;
        "retention" = mkOverride 1002 null;
        "suspend" = mkOverride 1002 null;
        "timeZone" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1alpha1.KanidmBackupScheduleSpecKanidmRef" = {

      options = {
        "name" = mkOption {
          description = "";
          type = types.str;
        };
      };

      config = { };

    };
    "kaniop.rs.v1alpha1.KanidmBackupScheduleSpecRepositoryRef" = {

      options = {
        "name" = mkOption {
          description = "";
          type = types.str;
        };
      };

      config = { };

    };
    "kaniop.rs.v1alpha1.KanidmBackupScheduleSpecRetention" = {

      options = {
        "daily" = mkOption {
          description = "";
          type = (types.nullOr (types.withMinimum 0.000000 types.int));
        };
        "keepLast" = mkOption {
          description = "";
          type = (types.nullOr (types.withMinimum 0.000000 types.int));
        };
        "minAge" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "monthly" = mkOption {
          description = "";
          type = (types.nullOr (types.withMinimum 0.000000 types.int));
        };
        "weekly" = mkOption {
          description = "";
          type = (types.nullOr (types.withMinimum 0.000000 types.int));
        };
      };

      config = {
        "daily" = mkOverride 1002 null;
        "keepLast" = mkOverride 1002 null;
        "minAge" = mkOverride 1002 null;
        "monthly" = mkOverride 1002 null;
        "weekly" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1alpha1.KanidmBackupScheduleStatus" = {

      options = {
        "conditions" = mkOption {
          description = "";
          type = (
            types.nullOr (types.listOf (submoduleOf "kaniop.rs.v1alpha1.KanidmBackupScheduleStatusConditions"))
          );
        };
        "discovery" = mkOption {
          description = "";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1alpha1.KanidmBackupScheduleStatusDiscovery"));
        };
        "lastDiscoveredBackupRef" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "lastSuccessfulBackupTime" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "observedGeneration" = mkOption {
          description = "";
          type = (types.nullOr types.int);
        };
      };

      config = {
        "conditions" = mkOverride 1002 null;
        "discovery" = mkOverride 1002 null;
        "lastDiscoveredBackupRef" = mkOverride 1002 null;
        "lastSuccessfulBackupTime" = mkOverride 1002 null;
        "observedGeneration" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1alpha1.KanidmBackupScheduleStatusConditions" = {

      options = {
        "lastTransitionTime" = mkOption {
          description = "lastTransitionTime is the last time the condition transitioned from one status to another. This should be when the underlying condition changed.  If that is not known, then using the time when the API field changed is acceptable.";
          type = types.str;
        };
        "message" = mkOption {
          description = "message is a human readable message indicating details about the transition. This may be an empty string.";
          type = types.str;
        };
        "observedGeneration" = mkOption {
          description = "observedGeneration represents the .metadata.generation that the condition was set based upon. For instance, if .metadata.generation is currently 12, but the .status.conditions[x].observedGeneration is 9, the condition is out of date with respect to the current state of the instance.";
          type = (types.nullOr types.int);
        };
        "reason" = mkOption {
          description = "reason contains a programmatic identifier indicating the reason for the condition's last transition. Producers of specific condition types may define expected values and meanings for this field, and whether the values are considered a guaranteed API. The value should be a CamelCase string. This field may not be empty.";
          type = types.str;
        };
        "status" = mkOption {
          description = "status of the condition, one of True, False, Unknown.";
          type = types.str;
        };
        "type" = mkOption {
          description = "type of condition in CamelCase or in foo.example.com/CamelCase.";
          type = types.str;
        };
      };

      config = {
        "observedGeneration" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1alpha1.KanidmBackupScheduleStatusDiscovery" = {

      options = {
        "conditions" = mkOption {
          description = "";
          type = (
            types.nullOr (
              types.listOf (submoduleOf "kaniop.rs.v1alpha1.KanidmBackupScheduleStatusDiscoveryConditions")
            )
          );
        };
        "lastDiscoveredCount" = mkOption {
          description = "";
          type = (types.nullOr (types.withMinimum 0.000000 types.int));
        };
        "lastError" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "lastScanTime" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "lastSuccessfulScanTime" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "conditions" = mkOverride 1002 null;
        "lastDiscoveredCount" = mkOverride 1002 null;
        "lastError" = mkOverride 1002 null;
        "lastScanTime" = mkOverride 1002 null;
        "lastSuccessfulScanTime" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1alpha1.KanidmBackupScheduleStatusDiscoveryConditions" = {

      options = {
        "lastTransitionTime" = mkOption {
          description = "lastTransitionTime is the last time the condition transitioned from one status to another. This should be when the underlying condition changed.  If that is not known, then using the time when the API field changed is acceptable.";
          type = types.str;
        };
        "message" = mkOption {
          description = "message is a human readable message indicating details about the transition. This may be an empty string.";
          type = types.str;
        };
        "observedGeneration" = mkOption {
          description = "observedGeneration represents the .metadata.generation that the condition was set based upon. For instance, if .metadata.generation is currently 12, but the .status.conditions[x].observedGeneration is 9, the condition is out of date with respect to the current state of the instance.";
          type = (types.nullOr types.int);
        };
        "reason" = mkOption {
          description = "reason contains a programmatic identifier indicating the reason for the condition's last transition. Producers of specific condition types may define expected values and meanings for this field, and whether the values are considered a guaranteed API. The value should be a CamelCase string. This field may not be empty.";
          type = types.str;
        };
        "status" = mkOption {
          description = "status of the condition, one of True, False, Unknown.";
          type = types.str;
        };
        "type" = mkOption {
          description = "type of condition in CamelCase or in foo.example.com/CamelCase.";
          type = types.str;
        };
      };

      config = {
        "observedGeneration" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1alpha1.KanidmBackupSpec" = {

      options = {
        "backupId" = mkOption {
          description = "";
          type = types.str;
        };
        "kanidmRef" = mkOption {
          description = "";
          type = (submoduleOf "kaniop.rs.v1alpha1.KanidmBackupSpecKanidmRef");
        };
        "manifestKey" = mkOption {
          description = "";
          type = types.str;
        };
        "repositoryRef" = mkOption {
          description = "";
          type = (submoduleOf "kaniop.rs.v1alpha1.KanidmBackupSpecRepositoryRef");
        };
      };

      config = { };

    };
    "kaniop.rs.v1alpha1.KanidmBackupSpecKanidmRef" = {

      options = {
        "name" = mkOption {
          description = "";
          type = types.str;
        };
        "uid" = mkOption {
          description = "";
          type = types.str;
        };
      };

      config = { };

    };
    "kaniop.rs.v1alpha1.KanidmBackupSpecRepositoryRef" = {

      options = {
        "name" = mkOption {
          description = "";
          type = types.str;
        };
      };

      config = { };

    };
    "kaniop.rs.v1alpha1.KanidmBackupStatus" = {

      options = {
        "conditions" = mkOption {
          description = "";
          type = (
            types.nullOr (types.listOf (submoduleOf "kaniop.rs.v1alpha1.KanidmBackupStatusConditions"))
          );
        };
        "consistency" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "createdAt" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "imageDigest" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "kanidmVersion" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "observedGeneration" = mkOption {
          description = "";
          type = (types.nullOr types.int);
        };
        "payloadSha256" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "phase" = mkOption {
          description = "";
          type = (
            types.nullOr (
              types.enum [
                "Discovering"
                "Ready"
                "Deleting"
                "Deleted"
                "Invalid"
              ]
            )
          );
        };
        "reason" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "sizeBytes" = mkOption {
          description = "";
          type = (types.nullOr (types.withMinimum 0.000000 types.int));
        };
      };

      config = {
        "conditions" = mkOverride 1002 null;
        "consistency" = mkOverride 1002 null;
        "createdAt" = mkOverride 1002 null;
        "imageDigest" = mkOverride 1002 null;
        "kanidmVersion" = mkOverride 1002 null;
        "observedGeneration" = mkOverride 1002 null;
        "payloadSha256" = mkOverride 1002 null;
        "phase" = mkOverride 1002 null;
        "reason" = mkOverride 1002 null;
        "sizeBytes" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1alpha1.KanidmBackupStatusConditions" = {

      options = {
        "lastTransitionTime" = mkOption {
          description = "lastTransitionTime is the last time the condition transitioned from one status to another. This should be when the underlying condition changed.  If that is not known, then using the time when the API field changed is acceptable.";
          type = types.str;
        };
        "message" = mkOption {
          description = "message is a human readable message indicating details about the transition. This may be an empty string.";
          type = types.str;
        };
        "observedGeneration" = mkOption {
          description = "observedGeneration represents the .metadata.generation that the condition was set based upon. For instance, if .metadata.generation is currently 12, but the .status.conditions[x].observedGeneration is 9, the condition is out of date with respect to the current state of the instance.";
          type = (types.nullOr types.int);
        };
        "reason" = mkOption {
          description = "reason contains a programmatic identifier indicating the reason for the condition's last transition. Producers of specific condition types may define expected values and meanings for this field, and whether the values are considered a guaranteed API. The value should be a CamelCase string. This field may not be empty.";
          type = types.str;
        };
        "status" = mkOption {
          description = "status of the condition, one of True, False, Unknown.";
          type = types.str;
        };
        "type" = mkOption {
          description = "type of condition in CamelCase or in foo.example.com/CamelCase.";
          type = types.str;
        };
      };

      config = {
        "observedGeneration" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.Kanidm" = {

      options = {
        "apiVersion" = mkOption {
          description = "\nAPIVersion defines the versioned schema of this representation of an object.\nServers should convert recognized schemas to the latest internal value, and\nmay reject unrecognized values.\nMore info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#resources\n";
          type = (types.nullOr types.str);
        };
        "kind" = mkOption {
          description = "\nKind is a string value representing the REST resource this object represents.\nServers may infer this from the endpoint the client submits requests to.\nCannot be updated.\nIn CamelCase.\nMore info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#types-kinds\n";
          type = (types.nullOr types.str);
        };
        "metadata" = mkOption {
          description = "Standard object's metadata. More info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#metadata";
          type = (types.nullOr (globalSubmoduleOf "io.k8s.apimachinery.pkg.apis.meta.v1.ObjectMeta"));
        };
        "spec" = mkOption {
          description = "Specification of the desired behavior of the Kanidm cluster. More info:\nhttps://github.com/kubernetes/community/blob/master/contributors/devel/sig-architecture/api-conventions.md#spec-and-status";
          type = (submoduleOf "kaniop.rs.v1beta1.KanidmSpec");
        };
        "status" = mkOption {
          description = "Most recent observed status of the Kanidm cluster. Read-only.\nMore info:\nhttps://github.com/kubernetes/community/blob/master/contributors/devel/sig-architecture/api-conventions.md#spec-and-status";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmStatus"));
        };
      };

      config = {
        "apiVersion" = mkOverride 1002 null;
        "kind" = mkOverride 1002 null;
        "metadata" = mkOverride 1002 null;
        "status" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmGroup" = {

      options = {
        "apiVersion" = mkOption {
          description = "\nAPIVersion defines the versioned schema of this representation of an object.\nServers should convert recognized schemas to the latest internal value, and\nmay reject unrecognized values.\nMore info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#resources\n";
          type = (types.nullOr types.str);
        };
        "kind" = mkOption {
          description = "\nKind is a string value representing the REST resource this object represents.\nServers may infer this from the endpoint the client submits requests to.\nCannot be updated.\nIn CamelCase.\nMore info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#types-kinds\n";
          type = (types.nullOr types.str);
        };
        "metadata" = mkOption {
          description = "Standard object's metadata. More info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#metadata";
          type = (types.nullOr (globalSubmoduleOf "io.k8s.apimachinery.pkg.apis.meta.v1.ObjectMeta"));
        };
        "spec" = mkOption {
          description = "Groups are a collection of other entities that exist within Kanidm.\nMore info:\nhttps://github.com/kubernetes/community/blob/master/contributors/devel/sig-architecture/api-conventions.md#spec-and-status";
          type = (submoduleOf "kaniop.rs.v1beta1.KanidmGroupSpec");
        };
        "status" = mkOption {
          description = "Most recent observed status of the Kanidm Group. Read-only.\n\nMore info:\nhttps://github.com/kubernetes/community/blob/master/contributors/devel/sig-architecture/api-conventions.md#spec-and-status";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmGroupStatus"));
        };
      };

      config = {
        "apiVersion" = mkOverride 1002 null;
        "kind" = mkOverride 1002 null;
        "metadata" = mkOverride 1002 null;
        "status" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmGroupSpec" = {

      options = {
        "accountPolicy" = mkOption {
          description = "Account policy settings for the group.\n\nWhen set, the operator will enable account policy on this group and configure the specified\nsettings. Account policy defines security requirements that accounts must meet when they are\nmembers of this group.\n\nWhen an account is affected by multiple policies, the strictest component from each policy\nis applied.\n\nMore info: https://kanidm.github.io/kanidm/stable/accounts/account_policy.html";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmGroupSpecAccountPolicy"));
        };
        "description" = mkOption {
          description = "Set the group's description in Kanidm. If omitted, Kaniop does not manage it.\nSet to an empty string to clear the existing description.";
          type = (types.nullOr types.str);
        };
        "entryManagedBy" = mkOption {
          description = "Optional name/spn of a group or account that have entry manager rights over this group.";
          type = (types.nullOr types.str);
        };
        "kanidmName" = mkOption {
          description = "The name of the entity in Kanidm. If not specified, the Kubernetes resource name is used.\nUse this field to manage Kanidm entities with names that don't conform to Kubernetes naming rules\n(e.g., entities with underscores like `idm_admin` or `idm_all_persons`).\nThis field is immutable and cannot be changed after creation.";
          type = (types.nullOr types.str);
        };
        "kanidmRef" = mkOption {
          description = "KanidmRef is a reference to a Kanidm object in the same cluster. It is used to specify where\nthe object is stored.";
          type = (submoduleOf "kaniop.rs.v1beta1.KanidmGroupSpecKanidmRef");
        };
        "mail" = mkOption {
          description = "Set the exact list of mail addresses that this group is associated with. The first mail\naddress in the list is the `primary` and the remainder are aliases. Setting an empty list\nwill clear the mail attribute.";
          type = (types.nullOr (types.listOf types.str));
        };
        "members" = mkOption {
          description = "Name or SPN of group members. Set the exact list of members that this group should contain,\nremoving any not listed in the set operation.\nIf you want to manage members from the database, do not set them here.";
          type = (types.nullOr (types.listOf types.str));
        };
        "posixAttributes" = mkOption {
          description = "POSIX attributes for the group account. When specified, the operator will activate them.\nIf omitted, the operator retains the attributes in the database but ceases to manage them.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmGroupSpecPosixAttributes"));
        };
      };

      config = {
        "accountPolicy" = mkOverride 1002 null;
        "description" = mkOverride 1002 null;
        "entryManagedBy" = mkOverride 1002 null;
        "kanidmName" = mkOverride 1002 null;
        "mail" = mkOverride 1002 null;
        "members" = mkOverride 1002 null;
        "posixAttributes" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmGroupSpecAccountPolicy" = {

      options = {
        "allowPrimaryCredFallback" = mkOption {
          description = "Allow authenticating with the primary account password when logging in via LDAP.\nIf both an LDAP and primary password are specified, Kanidm will only accept the LDAP\npassword.";
          type = (types.nullOr types.bool);
        };
        "authSessionExpiry" = mkOption {
          description = "Maximum length in seconds that an authentication session may exist for.\nAfter this time, the user must reauthenticate.\n\nThis value provides a difficult balance - forcing frequent re-authentications can frustrate\nand annoy users. However extremely long sessions allow a stolen or disclosed session\ntoken/device to read data for an extended period.";
          type = (types.nullOr (types.withMinimum 0.000000 types.int));
        };
        "credentialTypeMinimum" = mkOption {
          description = "Minimum security strength of credentials that may be assigned to accounts affected by this\npolicy. In order from weakest to strongest: any < mfa < passkey < attested_passkey.\n\n`attested_passkey` requires configuring `webauthnAttestationCaList`.";
          type = (
            types.nullOr (
              types.enum [
                "any"
                "mfa"
                "passkey"
                "attested_passkey"
              ]
            )
          );
        };
        "limitSearchMaxFilterTest" = mkOption {
          description = "Maximum number of filter tests allowed in a search operation.";
          type = (types.nullOr (types.withMinimum 0.000000 types.int));
        };
        "limitSearchMaxResults" = mkOption {
          description = "Maximum number of results returned from a search operation.";
          type = (types.nullOr (types.withMinimum 0.000000 types.int));
        };
        "passwordMinimumLength" = mkOption {
          description = "Minimum length for passwords (if they are allowed by credential_type_minimum).";
          type = (types.nullOr (types.withMinimum 0.000000 types.int));
        };
        "privilegeExpiry" = mkOption {
          description = "Maximum length in seconds that privileges will exist after reauthentication for a read/write\nsession. After this time, the session returns to read-only mode.\n\nMaximum allowed value is 3600 (1 hour).";
          type = (types.nullOr (types.withMinimum 0.000000 types.int));
        };
        "webauthnAttestationCaList" = mkOption {
          description = "WebAuthn attestation CA list. This is the list of certificate authorities and device AAGUIDs\nthat must be used by members of this policy. This allows limiting devices to specific models.\n\nGenerate this list using `fido-mds-tool` from the webauthn-rs project.\n\nMore info:\nhttps://kanidm.github.io/kanidm/stable/accounts/account_policy.html#setting-webauthn-attestation-ca-lists";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "allowPrimaryCredFallback" = mkOverride 1002 null;
        "authSessionExpiry" = mkOverride 1002 null;
        "credentialTypeMinimum" = mkOverride 1002 null;
        "limitSearchMaxFilterTest" = mkOverride 1002 null;
        "limitSearchMaxResults" = mkOverride 1002 null;
        "passwordMinimumLength" = mkOverride 1002 null;
        "privilegeExpiry" = mkOverride 1002 null;
        "webauthnAttestationCaList" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmGroupSpecKanidmRef" = {

      options = {
        "name" = mkOption {
          description = "";
          type = types.str;
        };
        "namespace" = mkOption {
          description = "For cross-namespace resources. Reference Kanidm namespace. If omitted, the namespace of the\nresource will be used.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "namespace" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmGroupSpecPosixAttributes" = {

      options = {
        "gidnumber" = mkOption {
          description = "The group ID number (GID) for the group account.\n\nIf omitted, Kanidm will generate it automatically.";
          type = (types.nullOr (types.withMinimum 0.000000 types.int));
        };
      };

      config = {
        "gidnumber" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmGroupStatus" = {

      options = {
        "conditions" = mkOption {
          description = "";
          type = (types.nullOr (types.listOf (submoduleOf "kaniop.rs.v1beta1.KanidmGroupStatusConditions")));
        };
        "gid" = mkOption {
          description = "";
          type = (types.nullOr (types.withMinimum 0.000000 types.int));
        };
        "kanidmRef" = mkOption {
          description = "";
          type = types.str;
        };
        "ready" = mkOption {
          description = "";
          type = types.bool;
        };
      };

      config = {
        "conditions" = mkOverride 1002 null;
        "gid" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmGroupStatusConditions" = {

      options = {
        "lastTransitionTime" = mkOption {
          description = "lastTransitionTime is the last time the condition transitioned from one status to another. This should be when the underlying condition changed.  If that is not known, then using the time when the API field changed is acceptable.";
          type = types.str;
        };
        "message" = mkOption {
          description = "message is a human readable message indicating details about the transition. This may be an empty string.";
          type = types.str;
        };
        "observedGeneration" = mkOption {
          description = "observedGeneration represents the .metadata.generation that the condition was set based upon. For instance, if .metadata.generation is currently 12, but the .status.conditions[x].observedGeneration is 9, the condition is out of date with respect to the current state of the instance.";
          type = (types.nullOr types.int);
        };
        "reason" = mkOption {
          description = "reason contains a programmatic identifier indicating the reason for the condition's last transition. Producers of specific condition types may define expected values and meanings for this field, and whether the values are considered a guaranteed API. The value should be a CamelCase string. This field may not be empty.";
          type = types.str;
        };
        "status" = mkOption {
          description = "status of the condition, one of True, False, Unknown.";
          type = types.str;
        };
        "type" = mkOption {
          description = "type of condition in CamelCase or in foo.example.com/CamelCase.";
          type = types.str;
        };
      };

      config = {
        "observedGeneration" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmOAuth2Client" = {

      options = {
        "apiVersion" = mkOption {
          description = "\nAPIVersion defines the versioned schema of this representation of an object.\nServers should convert recognized schemas to the latest internal value, and\nmay reject unrecognized values.\nMore info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#resources\n";
          type = (types.nullOr types.str);
        };
        "kind" = mkOption {
          description = "\nKind is a string value representing the REST resource this object represents.\nServers may infer this from the endpoint the client submits requests to.\nCannot be updated.\nIn CamelCase.\nMore info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#types-kinds\n";
          type = (types.nullOr types.str);
        };
        "metadata" = mkOption {
          description = "Standard object's metadata. More info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#metadata";
          type = (types.nullOr (globalSubmoduleOf "io.k8s.apimachinery.pkg.apis.meta.v1.ObjectMeta"));
        };
        "spec" = mkOption {
          description = "The KanidmOAuth2Client custom resource definition (CRD) defines an OAuth2 client integration in\nKanidm. This resource allows you to configure OAuth2 clients that can interact with the Kanidm\nauthorization server. The CRD supports various configurations, including scope maps,\nclaim maps, and other OAuth2 client settings.\nMore info:\nhttps://github.com/kubernetes/community/blob/master/contributors/devel/sig-architecture/api-conventions.md#spec-and-status";
          type = (submoduleOf "kaniop.rs.v1beta1.KanidmOAuth2ClientSpec");
        };
        "status" = mkOption {
          description = "Most recent observed status of the Kanidm Group. Read-only.\nMore info:\nhttps://github.com/kubernetes/community/blob/master/contributors/devel/sig-architecture/api-conventions.md#spec-and-status";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmOAuth2ClientStatus"));
        };
      };

      config = {
        "apiVersion" = mkOverride 1002 null;
        "kind" = mkOverride 1002 null;
        "metadata" = mkOverride 1002 null;
        "status" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmOAuth2ClientSpec" = {

      options = {
        "allowInsecureClientDisablePkce" = mkOption {
          description = "Disable PKCE on this oauth2 client to work around insecure clients that may not support it.\nYou should request the client to enable PKCE!\n\nPublic clients cannot disable PKCE.\nPKCE is enabled by default.";
          type = (types.nullOr types.bool);
        };
        "allowLocalhostRedirect" = mkOption {
          description = "Allow public clients to redirect to localhost.\n\nJust public clients can allow localhost redirect.\nDisabled by default.";
          type = (types.nullOr types.bool);
        };
        "claimMap" = mkOption {
          description = "Mapping from a group to a custom claims that it provides to members.";
          type = (
            types.nullOr (
              coerceAttrsOfSubmodulesToListByKey "kaniop.rs.v1beta1.KanidmOAuth2ClientSpecClaimMap" "name" [ ]
            )
          );
          apply = attrsToList;
        };
        "description" = mkOption {
          description = "Native Kanidm description. Omit to leave unmanaged; use an empty string to clear.";
          type = (types.nullOr types.str);
        };
        "disableConsentPrompt" = mkOption {
          description = "Disable the consent prompt for this OAuth2 client. This allows skipping the user\nconsent screen for well-known admin-managed applications. When enabled, users will\nnot be prompted to grant consent when authorizing with this client.\n\nDisabled by default.";
          type = (types.nullOr types.bool);
        };
        "displayname" = mkOption {
          description = "Set the display name for the OAuth2 client.";
          type = types.str;
        };
        "image" = mkOption {
          description = "Optional URL to an image for the OAuth2 client application.\nThe image will be downloaded and set in Kanidm for display in the application portal.\nConstraints:\n- Maximum size: 256 KB\n- Maximum dimensions: 1024 x 1024 pixels\n- Supported formats: png, jpg, gif, svg, webp";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmOAuth2ClientSpecImage"));
        };
        "jwtLegacyCryptoEnable" = mkOption {
          description = "Enable legacy signing crypto on this oauth2 client. This defaults to being disabled.\nYou only need to enable this for openid clients that do not support modern cryptographic\noperations.\n\nDisabled by default.";
          type = (types.nullOr types.bool);
        };
        "kanidmName" = mkOption {
          description = "The name of the entity in Kanidm. If not specified, the Kubernetes resource name is used.\nUse this field to manage Kanidm entities with names that don't conform to Kubernetes naming rules\n(e.g., entities with underscores like `idm_admin` or `idm_all_persons`).\nThis field is immutable and cannot be changed after creation.";
          type = (types.nullOr types.str);
        };
        "kanidmRef" = mkOption {
          description = "KanidmRef is a reference to a Kanidm object in the same cluster. It is used to specify where\nthe object is stored.";
          type = (submoduleOf "kaniop.rs.v1beta1.KanidmOAuth2ClientSpecKanidmRef");
        };
        "origin" = mkOption {
          description = "Set the landing page (home page) of the client. The landing page is where users will be\nredirected to from the Kanidm application portal.";
          type = types.str;
        };
        "preferShortUsername" = mkOption {
          description = "Use the 'name' attribute instead of 'spn' for the preferred_username.\n\nDisabled by default.";
          type = (types.nullOr types.bool);
        };
        "public" = mkOption {
          description = "Create a new OAuth2 public client that requires PKCE. You should prefer using confidential\nclient types if possible over public ones.\n\nPublic clients have many limitations and can not access all API's of OAuth2. For example\nrfc7662 token introspection requires client authentication.\n\nThis cannot be changed after creation. Default value is false.\nThis field is immutable.\nIf public is false, the operator will create a secret containing the client secret with\nthe name `<oauth2-client-name>-kanidm-oauth2-credentials` in the same namespace as the OAuth2 client.";
          type = (types.nullOr types.bool);
        };
        "redirectUrl" = mkOption {
          description = "Set the URL where the application expects OAuth2 requests to be sent.";
          type = (types.listOf types.str);
        };
        "refreshTokenExpiry" = mkOption {
          description = "Refresh token lifetime in seconds for this OAuth2 client.\nIf omitted, Kaniop leaves the Kanidm attribute unchanged (and new clients use\nKanidm's default of 16 hours). Removing this field does not reset a value\npreviously managed by Kaniop. Longer lifetimes increase the impact of token theft.";
          type = (types.nullOr (types.withMinimum 1.000000 types.int));
        };
        "scopeMap" = mkOption {
          description = "Main scope map for the OAuth2 client. For an authorization to proceed, all scopes requested\nby the client must be available in the final scope set that is granted to the account.";
          type = (
            types.nullOr (types.listOf (submoduleOf "kaniop.rs.v1beta1.KanidmOAuth2ClientSpecScopeMap"))
          );
        };
        "secretKeyAliases" = mkOption {
          description = "Aliases for the canonical secret keys (CLIENT_ID and CLIENT_SECRET).\nAllows consumers that require different fixed key names to access the same credentials.\nThe canonical keys CLIENT_ID and CLIENT_SECRET are always present.\nOnly applies to confidential clients (public: false).";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmOAuth2ClientSpecSecretKeyAliases"));
        };
        "secretRotation" = mkOption {
          description = "Automatic rotation configuration for the OAuth2 client secret. Only applies to confidential\nclients (public: false). When enabled, the operator will regenerate the client secret\nperiodically based on the configured rotation period.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmOAuth2ClientSpecSecretRotation"));
        };
        "secretTemplate" = mkOption {
          description = "Template applied to the Secret created for confidential clients (public: false).\nAllows attaching custom annotations and labels to the generated Secret. The operator's own\nlabels and annotations take precedence over any conflicting keys in the template.\nChanges to this template are enforced on the next reconciliation, overwriting any manual\nmodifications made to the Secret";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmOAuth2ClientSpecSecretTemplate"));
        };
        "strictRedirectUrl" = mkOption {
          description = "Enable strict validation of redirect URLs. Previously redirect URLs only validated the\norigin of the URL matched. When enabled, redirect URLs must match exactly.\n\nEnabled by default.";
          type = (types.nullOr types.bool);
        };
        "supScopeMap" = mkOption {
          description = "Supplementary scope maps for the OAuth2 client. These function the same as scope maps where\nmembership of a group provides a set of scopes to the account.\nHowever these scopes are NOT consulted during authorization decisions made by Kanidm.\nThese scopes exist to allow optional properties to be provided (such as personal\ninformation about a subset of accounts to be revealed) or so that the service may make its\nown authorization decisions based on the provided scopes.";
          type = (
            types.nullOr (types.listOf (submoduleOf "kaniop.rs.v1beta1.KanidmOAuth2ClientSpecSupScopeMap"))
          );
        };
      };

      config = {
        "allowInsecureClientDisablePkce" = mkOverride 1002 null;
        "allowLocalhostRedirect" = mkOverride 1002 null;
        "claimMap" = mkOverride 1002 null;
        "description" = mkOverride 1002 null;
        "disableConsentPrompt" = mkOverride 1002 null;
        "image" = mkOverride 1002 null;
        "jwtLegacyCryptoEnable" = mkOverride 1002 null;
        "kanidmName" = mkOverride 1002 null;
        "preferShortUsername" = mkOverride 1002 null;
        "public" = mkOverride 1002 null;
        "refreshTokenExpiry" = mkOverride 1002 null;
        "scopeMap" = mkOverride 1002 null;
        "secretKeyAliases" = mkOverride 1002 null;
        "secretRotation" = mkOverride 1002 null;
        "secretTemplate" = mkOverride 1002 null;
        "strictRedirectUrl" = mkOverride 1002 null;
        "supScopeMap" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmOAuth2ClientSpecClaimMap" = {

      options = {
        "joinStrategy" = mkOption {
          description = "The strategy to join the values together.\nPossible strategies to join the values of a claim map:\n`csv` -> \"value_a,value_b\"\n`ssv` -> \"value_a value_b\"\n`array` -> [\"value_a\", \"value_b\"]";
          type = (
            types.nullOr (
              types.enum [
                "csv"
                "ssv"
                "array"
              ]
            )
          );
        };
        "name" = mkOption {
          description = "The name of the claim that will be provided to the client.";
          type = types.str;
        };
        "valuesMap" = mkOption {
          description = "";
          type = (types.listOf (submoduleOf "kaniop.rs.v1beta1.KanidmOAuth2ClientSpecClaimMapValuesMap"));
        };
      };

      config = {
        "joinStrategy" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmOAuth2ClientSpecClaimMapValuesMap" = {

      options = {
        "group" = mkOption {
          description = "The group name or SPN that will provide the claim.";
          type = types.str;
        };
        "values" = mkOption {
          description = "The values that will be provided to the client.";
          type = (types.listOf types.str);
        };
      };

      config = { };

    };
    "kaniop.rs.v1beta1.KanidmOAuth2ClientSpecImage" = {

      options = {
        "url" = mkOption {
          description = "URL to fetch the image from (HTTP/HTTPS only).\nThe operator will periodically check this URL for changes using HEAD requests\nand re-download the image when changes are detected.";
          type = types.str;
        };
      };

      config = { };

    };
    "kaniop.rs.v1beta1.KanidmOAuth2ClientSpecKanidmRef" = {

      options = {
        "name" = mkOption {
          description = "";
          type = types.str;
        };
        "namespace" = mkOption {
          description = "For cross-namespace resources. Reference Kanidm namespace. If omitted, the namespace of the\nresource will be used.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "namespace" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmOAuth2ClientSpecScopeMap" = {

      options = {
        "group" = mkOption {
          description = "Group name or SPN. Members of this group will be granted the scopes defined in the `scopes` field.";
          type = types.str;
        };
        "scopes" = mkOption {
          description = "A scope is a string that represents a specific permission or set of permissions that a\nclient application can request from an authorization server. Scopes define the level of\naccess that the client application is granted to the user's resources.\n\nOpenID Connect allows a number of scopes that affect the content of the resulting authorization\ntoken. If one of the following scopes is requested by the OpenID client, then the associated\nclaims may be added to the authorization token. It is not guaranteed that all of the associated\nclaims will be added.\n\n- `profile`: name, family_name, given_name, middle_name, nickname, preferred_username, profile,\n   picture, website, gender, birthdate, zoneinfo, locale, and updated_at\n- `email`: email, email_verified\n- `address`: address\n- `phone`: phone_number, phone_number_verified\n- `groups`: groups\n\nIf you are creating an OpenID Connect (OIDC) client, you MUST provide a scope map containing `openid`.\nWithout this, OpenID Connect clients WILL NOT WORK!";
          type = (types.listOf types.str);
        };
      };

      config = { };

    };
    "kaniop.rs.v1beta1.KanidmOAuth2ClientSpecSecretKeyAliases" = {

      options = {
        "clientId" = mkOption {
          description = "Aliases for the CLIENT_ID key.\nEach alias will be added as an additional key containing the same client ID value.";
          type = (types.nullOr (types.listOf types.str));
        };
        "clientSecret" = mkOption {
          description = "Aliases for the CLIENT_SECRET key.\nEach alias will be added as an additional key containing the same client secret value.";
          type = (types.nullOr (types.listOf types.str));
        };
      };

      config = {
        "clientId" = mkOverride 1002 null;
        "clientSecret" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmOAuth2ClientSpecSecretRotation" = {

      options = {
        "enabled" = mkOption {
          description = "Enable automatic secret rotation. Defaults to false (opt-in).";
          type = (types.nullOr types.bool);
        };
        "periodDays" = mkOption {
          description = "Rotation period in days. Secrets will be rotated when they are older than this period.\nDefaults to 90 days.";
          type = (types.nullOr (types.withMinimum 0.000000 types.int));
        };
      };

      config = {
        "enabled" = mkOverride 1002 null;
        "periodDays" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmOAuth2ClientSpecSecretTemplate" = {

      options = {
        "annotations" = mkOption {
          description = "Annotations to add to the object. The operator's own annotations take precedence over\nany keys specified here.";
          type = (types.nullOr (types.attrsOf types.str));
        };
        "labels" = mkOption {
          description = "Labels to add to the object. The operator's own labels take precedence over any keys\nspecified here.";
          type = (types.nullOr (types.attrsOf types.str));
        };
      };

      config = {
        "annotations" = mkOverride 1002 null;
        "labels" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmOAuth2ClientSpecSupScopeMap" = {

      options = {
        "group" = mkOption {
          description = "Group name or SPN. Members of this group will be granted the scopes defined in the `scopes` field.";
          type = types.str;
        };
        "scopes" = mkOption {
          description = "A scope is a string that represents a specific permission or set of permissions that a\nclient application can request from an authorization server. Scopes define the level of\naccess that the client application is granted to the user's resources.\n\nOpenID Connect allows a number of scopes that affect the content of the resulting authorization\ntoken. If one of the following scopes is requested by the OpenID client, then the associated\nclaims may be added to the authorization token. It is not guaranteed that all of the associated\nclaims will be added.\n\n- `profile`: name, family_name, given_name, middle_name, nickname, preferred_username, profile,\n   picture, website, gender, birthdate, zoneinfo, locale, and updated_at\n- `email`: email, email_verified\n- `address`: address\n- `phone`: phone_number, phone_number_verified\n- `groups`: groups\n\nIf you are creating an OpenID Connect (OIDC) client, you MUST provide a scope map containing `openid`.\nWithout this, OpenID Connect clients WILL NOT WORK!";
          type = (types.listOf types.str);
        };
      };

      config = { };

    };
    "kaniop.rs.v1beta1.KanidmOAuth2ClientStatus" = {

      options = {
        "claimsMap" = mkOption {
          description = "";
          type = (types.nullOr (types.listOf types.str));
        };
        "conditions" = mkOption {
          description = "";
          type = (
            types.nullOr (types.listOf (submoduleOf "kaniop.rs.v1beta1.KanidmOAuth2ClientStatusConditions"))
          );
        };
        "image" = mkOption {
          description = "Status of the OAuth2 client image.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmOAuth2ClientStatusImage"));
        };
        "kanidmRef" = mkOption {
          description = "";
          type = types.str;
        };
        "origin" = mkOption {
          description = "";
          type = (types.nullOr (types.listOf types.str));
        };
        "ready" = mkOption {
          description = "";
          type = types.bool;
        };
        "scopeMap" = mkOption {
          description = "";
          type = (types.nullOr (types.listOf types.str));
        };
        "secretName" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "supScopeMap" = mkOption {
          description = "";
          type = (types.nullOr (types.listOf types.str));
        };
      };

      config = {
        "claimsMap" = mkOverride 1002 null;
        "conditions" = mkOverride 1002 null;
        "image" = mkOverride 1002 null;
        "origin" = mkOverride 1002 null;
        "scopeMap" = mkOverride 1002 null;
        "secretName" = mkOverride 1002 null;
        "supScopeMap" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmOAuth2ClientStatusConditions" = {

      options = {
        "lastTransitionTime" = mkOption {
          description = "lastTransitionTime is the last time the condition transitioned from one status to another. This should be when the underlying condition changed.  If that is not known, then using the time when the API field changed is acceptable.";
          type = types.str;
        };
        "message" = mkOption {
          description = "message is a human readable message indicating details about the transition. This may be an empty string.";
          type = types.str;
        };
        "observedGeneration" = mkOption {
          description = "observedGeneration represents the .metadata.generation that the condition was set based upon. For instance, if .metadata.generation is currently 12, but the .status.conditions[x].observedGeneration is 9, the condition is out of date with respect to the current state of the instance.";
          type = (types.nullOr types.int);
        };
        "reason" = mkOption {
          description = "reason contains a programmatic identifier indicating the reason for the condition's last transition. Producers of specific condition types may define expected values and meanings for this field, and whether the values are considered a guaranteed API. The value should be a CamelCase string. This field may not be empty.";
          type = types.str;
        };
        "status" = mkOption {
          description = "status of the condition, one of True, False, Unknown.";
          type = types.str;
        };
        "type" = mkOption {
          description = "type of condition in CamelCase or in foo.example.com/CamelCase.";
          type = types.str;
        };
      };

      config = {
        "observedGeneration" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmOAuth2ClientStatusImage" = {

      options = {
        "contentHash" = mkOption {
          description = "Hash of the image content (SHA-256, for validation).";
          type = (types.nullOr types.str);
        };
        "contentLength" = mkOption {
          description = "Content-Length from the last fetch.";
          type = (types.nullOr (types.withMinimum 0.000000 types.int));
        };
        "etag" = mkOption {
          description = "ETag header from the last fetch (for change detection).";
          type = (types.nullOr types.str);
        };
        "lastModified" = mkOption {
          description = "Last-Modified header from the last fetch.";
          type = (types.nullOr types.str);
        };
        "url" = mkOption {
          description = "The URL from which the image was last fetched.";
          type = types.str;
        };
      };

      config = {
        "contentHash" = mkOverride 1002 null;
        "contentLength" = mkOverride 1002 null;
        "etag" = mkOverride 1002 null;
        "lastModified" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmPersonAccount" = {

      options = {
        "apiVersion" = mkOption {
          description = "\nAPIVersion defines the versioned schema of this representation of an object.\nServers should convert recognized schemas to the latest internal value, and\nmay reject unrecognized values.\nMore info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#resources\n";
          type = (types.nullOr types.str);
        };
        "kind" = mkOption {
          description = "\nKind is a string value representing the REST resource this object represents.\nServers may infer this from the endpoint the client submits requests to.\nCannot be updated.\nIn CamelCase.\nMore info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#types-kinds\n";
          type = (types.nullOr types.str);
        };
        "metadata" = mkOption {
          description = "Standard object's metadata. More info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#metadata";
          type = (types.nullOr (globalSubmoduleOf "io.k8s.apimachinery.pkg.apis.meta.v1.ObjectMeta"));
        };
        "spec" = mkOption {
          description = "A person represents a human's account in Kanidm. The majority of your users will be a person who\nwill use this account in their daily activities. These entries may contain personally\nidentifying information that is considered by Kanidm to be sensitive. Because of this, there\nare default limits to who may access these data.\nMore info:\nhttps://kanidm.github.io/kanidm/master/accounts/people_accounts.html";
          type = (submoduleOf "kaniop.rs.v1beta1.KanidmPersonAccountSpec");
        };
        "status" = mkOption {
          description = "Most recent observed status of the Kanidm Person Account. Read-only.\nMore info:\nhttps://github.com/kubernetes/community/blob/master/contributors/devel/sig-architecture/api-conventions.md#spec-and-status";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmPersonAccountStatus"));
        };
      };

      config = {
        "apiVersion" = mkOverride 1002 null;
        "kind" = mkOverride 1002 null;
        "metadata" = mkOverride 1002 null;
        "status" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmPersonAccountSpec" = {

      options = {
        "credentialBootstrapDelivery" = mkOption {
          description = "How to deliver initial credential bootstrap invitations. Defaults to Kubernetes Events.\nEmail delivery must be explicitly enabled per person. Re-sends use a metadata annotation.";
          type = (
            types.nullOr (
              types.enum [
                "event"
                "email"
              ]
            )
          );
        };
        "credentialsTokenTtl" = mkOption {
          description = "If credentials are not defined, Kaniop will generate a link accessible when describing\nthe person account. This link will be valid for the number of seconds defined here.\nThe default is 3600 seconds (1 hour).";
          type = (types.nullOr (types.withMinimum 0.000000 types.int));
        };
        "kanidmName" = mkOption {
          description = "The name of the entity in Kanidm. If not specified, the Kubernetes resource name is used.\nUse this field to manage Kanidm entities with names that don't conform to Kubernetes naming rules\n(e.g., entities with underscores like `idm_admin` or `idm_all_persons`).\nThis field is immutable and cannot be changed after creation.";
          type = (types.nullOr types.str);
        };
        "kanidmRef" = mkOption {
          description = "KanidmRef is a reference to a Kanidm object in the same cluster. It is used to specify where\nthe object is stored.";
          type = (submoduleOf "kaniop.rs.v1beta1.KanidmPersonAccountSpecKanidmRef");
        };
        "personAttributes" = mkOption {
          description = "Attributes that personally identify a person account.\n\nThe attributes defined here are set by the operator. If you want to manage those attributes\nfrom the database, do not set them here.\nAdditionally, if you unset them here, they will be kept in the database.";
          type = (submoduleOf "kaniop.rs.v1beta1.KanidmPersonAccountSpecPersonAttributes");
        };
        "posixAttributes" = mkOption {
          description = "POSIX attributes for the person account. When specified, the operator will activate them.\nIf omitted, the operator retains the attributes in the database but ceases to manage them.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmPersonAccountSpecPosixAttributes"));
        };
        "sshPublicKeys" = mkOption {
          description = "SSH public keys managed by Kaniop, indexed by their Kanidm tag.\nKeys added directly in Kanidm under other tags are preserved.\nIf omitted, SSH keys are not managed. An empty map removes previously managed keys.\nKanidm performs the validation of SSH key material.\nThe map is a single atomic unit for server-side apply ownership.";
          type = (types.nullOr (types.attrsOf types.str));
        };
      };

      config = {
        "credentialBootstrapDelivery" = mkOverride 1002 null;
        "credentialsTokenTtl" = mkOverride 1002 null;
        "kanidmName" = mkOverride 1002 null;
        "posixAttributes" = mkOverride 1002 null;
        "sshPublicKeys" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmPersonAccountSpecKanidmRef" = {

      options = {
        "name" = mkOption {
          description = "";
          type = types.str;
        };
        "namespace" = mkOption {
          description = "For cross-namespace resources. Reference Kanidm namespace. If omitted, the namespace of the\nresource will be used.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "namespace" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmPersonAccountSpecPersonAttributes" = {

      options = {
        "accountExpire" = mkOption {
          description = "Set an accounts expiry time.\n\nIf omitted, the account will not expire.";
          type = (types.nullOr types.str);
        };
        "accountValidFrom" = mkOption {
          description = "Set an account valid from time.\n\nIf omitted, the account will be valid from the time of creation.";
          type = (types.nullOr types.str);
        };
        "displayname" = mkOption {
          description = "Set the display name for the person.";
          type = types.str;
        };
        "legalname" = mkOption {
          description = "Set the legal name for the person.";
          type = (types.nullOr types.str);
        };
        "mail" = mkOption {
          description = "Set the mail address, can be set multiple times for multiple addresses. The first listed\nmail address is the 'primary'.";
          type = (types.nullOr (types.listOf types.str));
        };
      };

      config = {
        "accountExpire" = mkOverride 1002 null;
        "accountValidFrom" = mkOverride 1002 null;
        "legalname" = mkOverride 1002 null;
        "mail" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmPersonAccountSpecPosixAttributes" = {

      options = {
        "gidnumber" = mkOption {
          description = "The group ID number (GID) for the person account. In Kanidm there is no difference between\na UID and a GID number.\n\nIf omitted, Kanidm will generate it automatically.\n\nMore info:\nhttps://kanidm.github.io/kanidm/stable/accounts/posix_accounts_and_groups.html#uid-and-gid-numbers";
          type = (types.nullOr (types.withMinimum 0.000000 types.int));
        };
        "loginshell" = mkOption {
          description = "The login shell for the person account.\n\nThis sets the default shell that will be used when the user logs in via SSH or other\nmechanisms that require a shell. Common values include /bin/bash, /bin/zsh, /bin/sh.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "gidnumber" = mkOverride 1002 null;
        "loginshell" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmPersonAccountStatus" = {

      options = {
        "conditions" = mkOption {
          description = "";
          type = (
            types.nullOr (types.listOf (submoduleOf "kaniop.rs.v1beta1.KanidmPersonAccountStatusConditions"))
          );
        };
        "credentialBootstrap" = mkOption {
          description = "Persistent bootstrap state. Keeping the token expiry in status prevents operator restarts from\ngenerating duplicate reset tokens while preserving the existing retry-after-expiry behaviour.";
          type = (
            types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmPersonAccountStatusCredentialBootstrap")
          );
        };
        "credentialState" = mkOption {
          description = "Observed credential presence. `Unknown` is fail-closed: it must never trigger credential\nbootstrap or reset-token creation.";
          type = (
            types.nullOr (
              types.enum [
                "unknown"
                "present"
                "absent"
              ]
            )
          );
        };
        "gid" = mkOption {
          description = "";
          type = (types.nullOr (types.withMinimum 0.000000 types.int));
        };
        "kanidmRef" = mkOption {
          description = "";
          type = types.str;
        };
        "managedSshPublicKeyTags" = mkOption {
          description = "Tags claimed by this resource after successful synchronization with Kanidm.\nUsed to revoke only keys previously managed by Kaniop.";
          type = (types.nullOr (types.listOf types.str));
        };
        "ready" = mkOption {
          description = "";
          type = types.bool;
        };
      };

      config = {
        "conditions" = mkOverride 1002 null;
        "credentialBootstrap" = mkOverride 1002 null;
        "credentialState" = mkOverride 1002 null;
        "gid" = mkOverride 1002 null;
        "managedSshPublicKeyTags" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmPersonAccountStatusConditions" = {

      options = {
        "lastTransitionTime" = mkOption {
          description = "lastTransitionTime is the last time the condition transitioned from one status to another. This should be when the underlying condition changed.  If that is not known, then using the time when the API field changed is acceptable.";
          type = types.str;
        };
        "message" = mkOption {
          description = "message is a human readable message indicating details about the transition. This may be an empty string.";
          type = types.str;
        };
        "observedGeneration" = mkOption {
          description = "observedGeneration represents the .metadata.generation that the condition was set based upon. For instance, if .metadata.generation is currently 12, but the .status.conditions[x].observedGeneration is 9, the condition is out of date with respect to the current state of the instance.";
          type = (types.nullOr types.int);
        };
        "reason" = mkOption {
          description = "reason contains a programmatic identifier indicating the reason for the condition's last transition. Producers of specific condition types may define expected values and meanings for this field, and whether the values are considered a guaranteed API. The value should be a CamelCase string. This field may not be empty.";
          type = types.str;
        };
        "status" = mkOption {
          description = "status of the condition, one of True, False, Unknown.";
          type = types.str;
        };
        "type" = mkOption {
          description = "type of condition in CamelCase or in foo.example.com/CamelCase.";
          type = types.str;
        };
      };

      config = {
        "observedGeneration" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmPersonAccountStatusCredentialBootstrap" = {

      options = {
        "deliveryError" = mkOption {
          description = "A known blocking reason; cleared after a successful bootstrap request.";
          type = (types.nullOr types.str);
        };
        "deliveryMethod" = mkOption {
          description = "The successful delivery method for the current bootstrap attempt.";
          type = (
            types.nullOr (
              types.enum [
                "event"
                "email"
                null
              ]
            )
          );
        };
        "emailQueuedAt" = mkOption {
          description = "When Kanidm accepted an email into its outgoing queue (not SMTP delivery).";
          type = (types.nullOr types.str);
        };
        "lastQueuedResendRevision" = mkOption {
          description = "Highest resend revision whose email was accepted into Kanidm's queue.\nKept across changes to the configured delivery method.";
          type = (types.nullOr (types.withMinimum 0.000000 types.int));
        };
        "state" = mkOption {
          description = "Lifecycle of the initial credential bootstrap for a person account.";
          type = (
            types.nullOr (
              types.enum [
                "pending"
                "tokenIssued"
                "complete"
              ]
            )
          );
        };
        "tokenExpiresAt" = mkOption {
          description = "Time is a wrapper around time.Time which supports correct marshaling to YAML and JSON.  Wrappers are provided for many of the factory methods that the time package offers.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "deliveryError" = mkOverride 1002 null;
        "deliveryMethod" = mkOverride 1002 null;
        "emailQueuedAt" = mkOverride 1002 null;
        "lastQueuedResendRevision" = mkOverride 1002 null;
        "state" = mkOverride 1002 null;
        "tokenExpiresAt" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmRadiusServer" = {

      options = {
        "apiVersion" = mkOption {
          description = "\nAPIVersion defines the versioned schema of this representation of an object.\nServers should convert recognized schemas to the latest internal value, and\nmay reject unrecognized values.\nMore info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#resources\n";
          type = (types.nullOr types.str);
        };
        "kind" = mkOption {
          description = "\nKind is a string value representing the REST resource this object represents.\nServers may infer this from the endpoint the client submits requests to.\nCannot be updated.\nIn CamelCase.\nMore info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#types-kinds\n";
          type = (types.nullOr types.str);
        };
        "metadata" = mkOption {
          description = "Standard object's metadata. More info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#metadata";
          type = (types.nullOr (globalSubmoduleOf "io.k8s.apimachinery.pkg.apis.meta.v1.ObjectMeta"));
        };
        "spec" = mkOption {
          description = "An independently deployed Kanidm-backed RADIUS authentication endpoint.\n\nRADIUS user credentials are managed inside Kanidm by each account, not in\nthis resource. The operator creates one dedicated read-only service account,\nconfig Secret, Deployment and UDP Service per resource.";
          type = (submoduleOf "kaniop.rs.v1beta1.KanidmRadiusServerSpec");
        };
        "status" = mkOption {
          description = "Observed state, recomputed from Kanidm and Kubernetes on every reconcile.\n\nStatus is a report and cache only: the controller never reads it to decide\nwhat to do, so losing it changes nothing. It carries token **ids** only,\nnever token values or NAS secrets.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmRadiusServerStatus"));
        };
      };

      config = {
        "apiVersion" = mkOverride 1002 null;
        "kind" = mkOverride 1002 null;
        "metadata" = mkOverride 1002 null;
        "status" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmRadiusServerSpec" = {

      options = {
        "affinity" = mkOption {
          description = "Affinity is a group of affinity scheduling rules.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmRadiusServerSpecAffinity"));
        };
        "authorization" = mkOption {
          description = "Authorization groups and VLAN mapping. At least one required group must\nbe present to avoid inadvertently permitting all Kanidm users.";
          type = (submoduleOf "kaniop.rs.v1beta1.KanidmRadiusServerSpecAuthorization");
        };
        "clients" = mkOption {
          description = "Allowed NAS clients. Never put the RADIUS shared secret in the CRD:\nonly references to same-namespace Kubernetes Secret keys are accepted.";
          type = (
            coerceAttrsOfSubmodulesToListByKey "kaniop.rs.v1beta1.KanidmRadiusServerSpecClients" "name" [ ]
          );
          apply = attrsToList;
        };
        "image" = mkOption {
          description = "Optional RADIUS component image override, independent from the Kanidm\nserver image. Required if the Kanidm image uses a digest or an unknown\nregistry. Do not inherit the server image digest.";
          type = (types.nullOr types.str);
        };
        "kanidmRef" = mkOption {
          description = "Target Kanidm cluster. Cross-namespace access is subject to the\nreferenced Kanidm namespace selector. Immutable after creation.";
          type = (submoduleOf "kaniop.rs.v1beta1.KanidmRadiusServerSpecKanidmRef");
        };
        "kanidmTls" = mkOption {
          description = "Optional CA bundle for outbound Kanidm HTTPS certificate verification.\nVerification of TLS hostnames and certificates always remains enabled.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmRadiusServerSpecKanidmTls"));
        };
        "nodeSelector" = mkOption {
          description = "Optional scheduling controls.";
          type = (types.nullOr (types.attrsOf types.str));
        };
        "radiusTls" = mkOption {
          description = "User-managed EAP certificate and key. Required by upstream bootstrap.";
          type = (submoduleOf "kaniop.rs.v1beta1.KanidmRadiusServerSpecRadiusTls");
        };
        "replicas" = mkOption {
          description = "Number of RADIUS replicas, at least one. Defaults to two.";
          type = (types.nullOr types.int);
        };
        "resources" = mkOption {
          description = "Resource requests and limits for the official RADIUS container.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmRadiusServerSpecResources"));
        };
        "service" = mkOption {
          description = "UDP Service endpoint; defaults to ClusterIP:1812.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmRadiusServerSpecService"));
        };
        "tokenRotation" = mkOption {
          description = "Periodic API token rotation (disabled unless explicitly enabled). When\nenabled, the token is replaced after `periodDays` (default 90, accepted\nrange 1 to 365) and new tokens expire after twice that period.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmRadiusServerSpecTokenRotation"));
        };
        "tolerations" = mkOption {
          description = "";
          type = (
            types.nullOr (types.listOf (submoduleOf "kaniop.rs.v1beta1.KanidmRadiusServerSpecTolerations"))
          );
        };
        "topologySpreadConstraints" = mkOption {
          description = "";
          type = (
            types.nullOr (
              types.listOf (submoduleOf "kaniop.rs.v1beta1.KanidmRadiusServerSpecTopologySpreadConstraints")
            )
          );
        };
      };

      config = {
        "affinity" = mkOverride 1002 null;
        "image" = mkOverride 1002 null;
        "kanidmTls" = mkOverride 1002 null;
        "nodeSelector" = mkOverride 1002 null;
        "replicas" = mkOverride 1002 null;
        "resources" = mkOverride 1002 null;
        "service" = mkOverride 1002 null;
        "tokenRotation" = mkOverride 1002 null;
        "tolerations" = mkOverride 1002 null;
        "topologySpreadConstraints" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmRadiusServerSpecAffinity" = {

      options = {
        "nodeAffinity" = mkOption {
          description = "Describes node affinity scheduling rules for the pod.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmRadiusServerSpecAffinityNodeAffinity"));
        };
        "podAffinity" = mkOption {
          description = "Describes pod affinity scheduling rules (e.g. co-locate this pod in the same node, zone, etc. as some other pod(s)).";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmRadiusServerSpecAffinityPodAffinity"));
        };
        "podAntiAffinity" = mkOption {
          description = "Describes pod anti-affinity scheduling rules (e.g. avoid putting this pod in the same node, zone, etc. as some other pod(s)).";
          type = (
            types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmRadiusServerSpecAffinityPodAntiAffinity")
          );
        };
      };

      config = {
        "nodeAffinity" = mkOverride 1002 null;
        "podAffinity" = mkOverride 1002 null;
        "podAntiAffinity" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmRadiusServerSpecAffinityNodeAffinity" = {

      options = {
        "preferredDuringSchedulingIgnoredDuringExecution" = mkOption {
          description = "The scheduler will prefer to schedule pods to nodes that satisfy the affinity expressions specified by this field, but it may choose a node that violates one or more of the expressions. The node that is most preferred is the one with the greatest sum of weights, i.e. for each node that meets all of the scheduling requirements (resource request, requiredDuringScheduling affinity expressions, etc.), compute a sum by iterating through the elements of this field and adding \"weight\" to the sum if the node matches the corresponding matchExpressions; the node(s) with the highest sum are the most preferred.";
          type = (
            types.nullOr (
              types.listOf (
                submoduleOf "kaniop.rs.v1beta1.KanidmRadiusServerSpecAffinityNodeAffinityPreferredDuringSchedulingIgnoredDuringExecution"
              )
            )
          );
        };
        "requiredDuringSchedulingIgnoredDuringExecution" = mkOption {
          description = "If the affinity requirements specified by this field are not met at scheduling time, the pod will not be scheduled onto the node. If the affinity requirements specified by this field cease to be met at some point during pod execution (e.g. due to an update), the system may or may not try to eventually evict the pod from its node.";
          type = (
            types.nullOr (
              submoduleOf "kaniop.rs.v1beta1.KanidmRadiusServerSpecAffinityNodeAffinityRequiredDuringSchedulingIgnoredDuringExecution"
            )
          );
        };
      };

      config = {
        "preferredDuringSchedulingIgnoredDuringExecution" = mkOverride 1002 null;
        "requiredDuringSchedulingIgnoredDuringExecution" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmRadiusServerSpecAffinityNodeAffinityPreferredDuringSchedulingIgnoredDuringExecution" =
      {

        options = {
          "preference" = mkOption {
            description = "A node selector term, associated with the corresponding weight.";
            type = (
              submoduleOf "kaniop.rs.v1beta1.KanidmRadiusServerSpecAffinityNodeAffinityPreferredDuringSchedulingIgnoredDuringExecutionPreference"
            );
          };
          "weight" = mkOption {
            description = "Weight associated with matching the corresponding nodeSelectorTerm, in the range 1-100.";
            type = types.int;
          };
        };

        config = { };

      };
    "kaniop.rs.v1beta1.KanidmRadiusServerSpecAffinityNodeAffinityPreferredDuringSchedulingIgnoredDuringExecutionPreference" =
      {

        options = {
          "matchExpressions" = mkOption {
            description = "A list of node selector requirements by node's labels.";
            type = (
              types.nullOr (
                types.listOf (
                  submoduleOf "kaniop.rs.v1beta1.KanidmRadiusServerSpecAffinityNodeAffinityPreferredDuringSchedulingIgnoredDuringExecutionPreferenceMatchExpressions"
                )
              )
            );
          };
          "matchFields" = mkOption {
            description = "A list of node selector requirements by node's fields.";
            type = (
              types.nullOr (
                types.listOf (
                  submoduleOf "kaniop.rs.v1beta1.KanidmRadiusServerSpecAffinityNodeAffinityPreferredDuringSchedulingIgnoredDuringExecutionPreferenceMatchFields"
                )
              )
            );
          };
        };

        config = {
          "matchExpressions" = mkOverride 1002 null;
          "matchFields" = mkOverride 1002 null;
        };

      };
    "kaniop.rs.v1beta1.KanidmRadiusServerSpecAffinityNodeAffinityPreferredDuringSchedulingIgnoredDuringExecutionPreferenceMatchExpressions" =
      {

        options = {
          "key" = mkOption {
            description = "The label key that the selector applies to.";
            type = types.str;
          };
          "operator" = mkOption {
            description = "Represents a key's relationship to a set of values. Valid operators are In, NotIn, Exists, DoesNotExist. Gt, and Lt.";
            type = types.str;
          };
          "values" = mkOption {
            description = "An array of string values. If the operator is In or NotIn, the values array must be non-empty. If the operator is Exists or DoesNotExist, the values array must be empty. If the operator is Gt or Lt, the values array must have a single element, which will be interpreted as an integer. This array is replaced during a strategic merge patch.";
            type = (types.nullOr (types.listOf types.str));
          };
        };

        config = {
          "values" = mkOverride 1002 null;
        };

      };
    "kaniop.rs.v1beta1.KanidmRadiusServerSpecAffinityNodeAffinityPreferredDuringSchedulingIgnoredDuringExecutionPreferenceMatchFields" =
      {

        options = {
          "key" = mkOption {
            description = "The label key that the selector applies to.";
            type = types.str;
          };
          "operator" = mkOption {
            description = "Represents a key's relationship to a set of values. Valid operators are In, NotIn, Exists, DoesNotExist. Gt, and Lt.";
            type = types.str;
          };
          "values" = mkOption {
            description = "An array of string values. If the operator is In or NotIn, the values array must be non-empty. If the operator is Exists or DoesNotExist, the values array must be empty. If the operator is Gt or Lt, the values array must have a single element, which will be interpreted as an integer. This array is replaced during a strategic merge patch.";
            type = (types.nullOr (types.listOf types.str));
          };
        };

        config = {
          "values" = mkOverride 1002 null;
        };

      };
    "kaniop.rs.v1beta1.KanidmRadiusServerSpecAffinityNodeAffinityRequiredDuringSchedulingIgnoredDuringExecution" =
      {

        options = {
          "nodeSelectorTerms" = mkOption {
            description = "Required. A list of node selector terms. The terms are ORed.";
            type = (
              types.listOf (
                submoduleOf "kaniop.rs.v1beta1.KanidmRadiusServerSpecAffinityNodeAffinityRequiredDuringSchedulingIgnoredDuringExecutionNodeSelectorTerms"
              )
            );
          };
        };

        config = { };

      };
    "kaniop.rs.v1beta1.KanidmRadiusServerSpecAffinityNodeAffinityRequiredDuringSchedulingIgnoredDuringExecutionNodeSelectorTerms" =
      {

        options = {
          "matchExpressions" = mkOption {
            description = "A list of node selector requirements by node's labels.";
            type = (
              types.nullOr (
                types.listOf (
                  submoduleOf "kaniop.rs.v1beta1.KanidmRadiusServerSpecAffinityNodeAffinityRequiredDuringSchedulingIgnoredDuringExecutionNodeSelectorTermsMatchExpressions"
                )
              )
            );
          };
          "matchFields" = mkOption {
            description = "A list of node selector requirements by node's fields.";
            type = (
              types.nullOr (
                types.listOf (
                  submoduleOf "kaniop.rs.v1beta1.KanidmRadiusServerSpecAffinityNodeAffinityRequiredDuringSchedulingIgnoredDuringExecutionNodeSelectorTermsMatchFields"
                )
              )
            );
          };
        };

        config = {
          "matchExpressions" = mkOverride 1002 null;
          "matchFields" = mkOverride 1002 null;
        };

      };
    "kaniop.rs.v1beta1.KanidmRadiusServerSpecAffinityNodeAffinityRequiredDuringSchedulingIgnoredDuringExecutionNodeSelectorTermsMatchExpressions" =
      {

        options = {
          "key" = mkOption {
            description = "The label key that the selector applies to.";
            type = types.str;
          };
          "operator" = mkOption {
            description = "Represents a key's relationship to a set of values. Valid operators are In, NotIn, Exists, DoesNotExist. Gt, and Lt.";
            type = types.str;
          };
          "values" = mkOption {
            description = "An array of string values. If the operator is In or NotIn, the values array must be non-empty. If the operator is Exists or DoesNotExist, the values array must be empty. If the operator is Gt or Lt, the values array must have a single element, which will be interpreted as an integer. This array is replaced during a strategic merge patch.";
            type = (types.nullOr (types.listOf types.str));
          };
        };

        config = {
          "values" = mkOverride 1002 null;
        };

      };
    "kaniop.rs.v1beta1.KanidmRadiusServerSpecAffinityNodeAffinityRequiredDuringSchedulingIgnoredDuringExecutionNodeSelectorTermsMatchFields" =
      {

        options = {
          "key" = mkOption {
            description = "The label key that the selector applies to.";
            type = types.str;
          };
          "operator" = mkOption {
            description = "Represents a key's relationship to a set of values. Valid operators are In, NotIn, Exists, DoesNotExist. Gt, and Lt.";
            type = types.str;
          };
          "values" = mkOption {
            description = "An array of string values. If the operator is In or NotIn, the values array must be non-empty. If the operator is Exists or DoesNotExist, the values array must be empty. If the operator is Gt or Lt, the values array must have a single element, which will be interpreted as an integer. This array is replaced during a strategic merge patch.";
            type = (types.nullOr (types.listOf types.str));
          };
        };

        config = {
          "values" = mkOverride 1002 null;
        };

      };
    "kaniop.rs.v1beta1.KanidmRadiusServerSpecAffinityPodAffinity" = {

      options = {
        "preferredDuringSchedulingIgnoredDuringExecution" = mkOption {
          description = "The scheduler will prefer to schedule pods to nodes that satisfy the affinity expressions specified by this field, but it may choose a node that violates one or more of the expressions. The node that is most preferred is the one with the greatest sum of weights, i.e. for each node that meets all of the scheduling requirements (resource request, requiredDuringScheduling affinity expressions, etc.), compute a sum by iterating through the elements of this field and adding \"weight\" to the sum if the node has pods which matches the corresponding podAffinityTerm; the node(s) with the highest sum are the most preferred.";
          type = (
            types.nullOr (
              types.listOf (
                submoduleOf "kaniop.rs.v1beta1.KanidmRadiusServerSpecAffinityPodAffinityPreferredDuringSchedulingIgnoredDuringExecution"
              )
            )
          );
        };
        "requiredDuringSchedulingIgnoredDuringExecution" = mkOption {
          description = "If the affinity requirements specified by this field are not met at scheduling time, the pod will not be scheduled onto the node. If the affinity requirements specified by this field cease to be met at some point during pod execution (e.g. due to a pod label update), the system may or may not try to eventually evict the pod from its node. When there are multiple elements, the lists of nodes corresponding to each podAffinityTerm are intersected, i.e. all terms must be satisfied.";
          type = (
            types.nullOr (
              types.listOf (
                submoduleOf "kaniop.rs.v1beta1.KanidmRadiusServerSpecAffinityPodAffinityRequiredDuringSchedulingIgnoredDuringExecution"
              )
            )
          );
        };
      };

      config = {
        "preferredDuringSchedulingIgnoredDuringExecution" = mkOverride 1002 null;
        "requiredDuringSchedulingIgnoredDuringExecution" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmRadiusServerSpecAffinityPodAffinityPreferredDuringSchedulingIgnoredDuringExecution" =
      {

        options = {
          "podAffinityTerm" = mkOption {
            description = "Required. A pod affinity term, associated with the corresponding weight.";
            type = (
              submoduleOf "kaniop.rs.v1beta1.KanidmRadiusServerSpecAffinityPodAffinityPreferredDuringSchedulingIgnoredDuringExecutionPodAffinityTerm"
            );
          };
          "weight" = mkOption {
            description = "weight associated with matching the corresponding podAffinityTerm, in the range 1-100.";
            type = types.int;
          };
        };

        config = { };

      };
    "kaniop.rs.v1beta1.KanidmRadiusServerSpecAffinityPodAffinityPreferredDuringSchedulingIgnoredDuringExecutionPodAffinityTerm" =
      {

        options = {
          "labelSelector" = mkOption {
            description = "A label query over a set of resources, in this case pods. If it's null, this PodAffinityTerm matches with no Pods.";
            type = (
              types.nullOr (
                submoduleOf "kaniop.rs.v1beta1.KanidmRadiusServerSpecAffinityPodAffinityPreferredDuringSchedulingIgnoredDuringExecutionPodAffinityTermLabelSelector"
              )
            );
          };
          "matchLabelKeys" = mkOption {
            description = "MatchLabelKeys is a set of pod label keys to select which pods will be taken into consideration. The keys are used to lookup values from the incoming pod labels, those key-value labels are merged with `labelSelector` as `key in (value)` to select the group of existing pods which pods will be taken into consideration for the incoming pod's pod (anti) affinity. Keys that don't exist in the incoming pod labels will be ignored. The default value is empty. The same key is forbidden to exist in both matchLabelKeys and labelSelector. Also, matchLabelKeys cannot be set when labelSelector isn't set. This is a beta field and requires enabling MatchLabelKeysInPodAffinity feature gate (enabled by default).";
            type = (types.nullOr (types.listOf types.str));
          };
          "mismatchLabelKeys" = mkOption {
            description = "MismatchLabelKeys is a set of pod label keys to select which pods will be taken into consideration. The keys are used to lookup values from the incoming pod labels, those key-value labels are merged with `labelSelector` as `key notin (value)` to select the group of existing pods which pods will be taken into consideration for the incoming pod's pod (anti) affinity. Keys that don't exist in the incoming pod labels will be ignored. The default value is empty. The same key is forbidden to exist in both mismatchLabelKeys and labelSelector. Also, mismatchLabelKeys cannot be set when labelSelector isn't set. This is a beta field and requires enabling MatchLabelKeysInPodAffinity feature gate (enabled by default).";
            type = (types.nullOr (types.listOf types.str));
          };
          "namespaceSelector" = mkOption {
            description = "A label query over the set of namespaces that the term applies to. The term is applied to the union of the namespaces selected by this field and the ones listed in the namespaces field. null selector and null or empty namespaces list means \"this pod's namespace\". An empty selector ({}) matches all namespaces.";
            type = (
              types.nullOr (
                submoduleOf "kaniop.rs.v1beta1.KanidmRadiusServerSpecAffinityPodAffinityPreferredDuringSchedulingIgnoredDuringExecutionPodAffinityTermNamespaceSelector"
              )
            );
          };
          "namespaces" = mkOption {
            description = "namespaces specifies a static list of namespace names that the term applies to. The term is applied to the union of the namespaces listed in this field and the ones selected by namespaceSelector. null or empty namespaces list and null namespaceSelector means \"this pod's namespace\".";
            type = (types.nullOr (types.listOf types.str));
          };
          "topologyKey" = mkOption {
            description = "This pod should be co-located (affinity) or not co-located (anti-affinity) with the pods matching the labelSelector in the specified namespaces, where co-located is defined as running on a node whose value of the label with key topologyKey matches that of any node on which any of the selected pods is running. Empty topologyKey is not allowed.";
            type = types.str;
          };
        };

        config = {
          "labelSelector" = mkOverride 1002 null;
          "matchLabelKeys" = mkOverride 1002 null;
          "mismatchLabelKeys" = mkOverride 1002 null;
          "namespaceSelector" = mkOverride 1002 null;
          "namespaces" = mkOverride 1002 null;
        };

      };
    "kaniop.rs.v1beta1.KanidmRadiusServerSpecAffinityPodAffinityPreferredDuringSchedulingIgnoredDuringExecutionPodAffinityTermLabelSelector" =
      {

        options = {
          "matchExpressions" = mkOption {
            description = "matchExpressions is a list of label selector requirements. The requirements are ANDed.";
            type = (
              types.nullOr (
                types.listOf (
                  submoduleOf "kaniop.rs.v1beta1.KanidmRadiusServerSpecAffinityPodAffinityPreferredDuringSchedulingIgnoredDuringExecutionPodAffinityTermLabelSelectorMatchExpressions"
                )
              )
            );
          };
          "matchLabels" = mkOption {
            description = "matchLabels is a map of {key,value} pairs. A single {key,value} in the matchLabels map is equivalent to an element of matchExpressions, whose key field is \"key\", the operator is \"In\", and the values array contains only \"value\". The requirements are ANDed.";
            type = (types.nullOr (types.attrsOf types.str));
          };
        };

        config = {
          "matchExpressions" = mkOverride 1002 null;
          "matchLabels" = mkOverride 1002 null;
        };

      };
    "kaniop.rs.v1beta1.KanidmRadiusServerSpecAffinityPodAffinityPreferredDuringSchedulingIgnoredDuringExecutionPodAffinityTermLabelSelectorMatchExpressions" =
      {

        options = {
          "key" = mkOption {
            description = "key is the label key that the selector applies to.";
            type = types.str;
          };
          "operator" = mkOption {
            description = "operator represents a key's relationship to a set of values. Valid operators are In, NotIn, Exists and DoesNotExist.";
            type = types.str;
          };
          "values" = mkOption {
            description = "values is an array of string values. If the operator is In or NotIn, the values array must be non-empty. If the operator is Exists or DoesNotExist, the values array must be empty. This array is replaced during a strategic merge patch.";
            type = (types.nullOr (types.listOf types.str));
          };
        };

        config = {
          "values" = mkOverride 1002 null;
        };

      };
    "kaniop.rs.v1beta1.KanidmRadiusServerSpecAffinityPodAffinityPreferredDuringSchedulingIgnoredDuringExecutionPodAffinityTermNamespaceSelector" =
      {

        options = {
          "matchExpressions" = mkOption {
            description = "matchExpressions is a list of label selector requirements. The requirements are ANDed.";
            type = (
              types.nullOr (
                types.listOf (
                  submoduleOf "kaniop.rs.v1beta1.KanidmRadiusServerSpecAffinityPodAffinityPreferredDuringSchedulingIgnoredDuringExecutionPodAffinityTermNamespaceSelectorMatchExpressions"
                )
              )
            );
          };
          "matchLabels" = mkOption {
            description = "matchLabels is a map of {key,value} pairs. A single {key,value} in the matchLabels map is equivalent to an element of matchExpressions, whose key field is \"key\", the operator is \"In\", and the values array contains only \"value\". The requirements are ANDed.";
            type = (types.nullOr (types.attrsOf types.str));
          };
        };

        config = {
          "matchExpressions" = mkOverride 1002 null;
          "matchLabels" = mkOverride 1002 null;
        };

      };
    "kaniop.rs.v1beta1.KanidmRadiusServerSpecAffinityPodAffinityPreferredDuringSchedulingIgnoredDuringExecutionPodAffinityTermNamespaceSelectorMatchExpressions" =
      {

        options = {
          "key" = mkOption {
            description = "key is the label key that the selector applies to.";
            type = types.str;
          };
          "operator" = mkOption {
            description = "operator represents a key's relationship to a set of values. Valid operators are In, NotIn, Exists and DoesNotExist.";
            type = types.str;
          };
          "values" = mkOption {
            description = "values is an array of string values. If the operator is In or NotIn, the values array must be non-empty. If the operator is Exists or DoesNotExist, the values array must be empty. This array is replaced during a strategic merge patch.";
            type = (types.nullOr (types.listOf types.str));
          };
        };

        config = {
          "values" = mkOverride 1002 null;
        };

      };
    "kaniop.rs.v1beta1.KanidmRadiusServerSpecAffinityPodAffinityRequiredDuringSchedulingIgnoredDuringExecution" =
      {

        options = {
          "labelSelector" = mkOption {
            description = "A label query over a set of resources, in this case pods. If it's null, this PodAffinityTerm matches with no Pods.";
            type = (
              types.nullOr (
                submoduleOf "kaniop.rs.v1beta1.KanidmRadiusServerSpecAffinityPodAffinityRequiredDuringSchedulingIgnoredDuringExecutionLabelSelector"
              )
            );
          };
          "matchLabelKeys" = mkOption {
            description = "MatchLabelKeys is a set of pod label keys to select which pods will be taken into consideration. The keys are used to lookup values from the incoming pod labels, those key-value labels are merged with `labelSelector` as `key in (value)` to select the group of existing pods which pods will be taken into consideration for the incoming pod's pod (anti) affinity. Keys that don't exist in the incoming pod labels will be ignored. The default value is empty. The same key is forbidden to exist in both matchLabelKeys and labelSelector. Also, matchLabelKeys cannot be set when labelSelector isn't set. This is a beta field and requires enabling MatchLabelKeysInPodAffinity feature gate (enabled by default).";
            type = (types.nullOr (types.listOf types.str));
          };
          "mismatchLabelKeys" = mkOption {
            description = "MismatchLabelKeys is a set of pod label keys to select which pods will be taken into consideration. The keys are used to lookup values from the incoming pod labels, those key-value labels are merged with `labelSelector` as `key notin (value)` to select the group of existing pods which pods will be taken into consideration for the incoming pod's pod (anti) affinity. Keys that don't exist in the incoming pod labels will be ignored. The default value is empty. The same key is forbidden to exist in both mismatchLabelKeys and labelSelector. Also, mismatchLabelKeys cannot be set when labelSelector isn't set. This is a beta field and requires enabling MatchLabelKeysInPodAffinity feature gate (enabled by default).";
            type = (types.nullOr (types.listOf types.str));
          };
          "namespaceSelector" = mkOption {
            description = "A label query over the set of namespaces that the term applies to. The term is applied to the union of the namespaces selected by this field and the ones listed in the namespaces field. null selector and null or empty namespaces list means \"this pod's namespace\". An empty selector ({}) matches all namespaces.";
            type = (
              types.nullOr (
                submoduleOf "kaniop.rs.v1beta1.KanidmRadiusServerSpecAffinityPodAffinityRequiredDuringSchedulingIgnoredDuringExecutionNamespaceSelector"
              )
            );
          };
          "namespaces" = mkOption {
            description = "namespaces specifies a static list of namespace names that the term applies to. The term is applied to the union of the namespaces listed in this field and the ones selected by namespaceSelector. null or empty namespaces list and null namespaceSelector means \"this pod's namespace\".";
            type = (types.nullOr (types.listOf types.str));
          };
          "topologyKey" = mkOption {
            description = "This pod should be co-located (affinity) or not co-located (anti-affinity) with the pods matching the labelSelector in the specified namespaces, where co-located is defined as running on a node whose value of the label with key topologyKey matches that of any node on which any of the selected pods is running. Empty topologyKey is not allowed.";
            type = types.str;
          };
        };

        config = {
          "labelSelector" = mkOverride 1002 null;
          "matchLabelKeys" = mkOverride 1002 null;
          "mismatchLabelKeys" = mkOverride 1002 null;
          "namespaceSelector" = mkOverride 1002 null;
          "namespaces" = mkOverride 1002 null;
        };

      };
    "kaniop.rs.v1beta1.KanidmRadiusServerSpecAffinityPodAffinityRequiredDuringSchedulingIgnoredDuringExecutionLabelSelector" =
      {

        options = {
          "matchExpressions" = mkOption {
            description = "matchExpressions is a list of label selector requirements. The requirements are ANDed.";
            type = (
              types.nullOr (
                types.listOf (
                  submoduleOf "kaniop.rs.v1beta1.KanidmRadiusServerSpecAffinityPodAffinityRequiredDuringSchedulingIgnoredDuringExecutionLabelSelectorMatchExpressions"
                )
              )
            );
          };
          "matchLabels" = mkOption {
            description = "matchLabels is a map of {key,value} pairs. A single {key,value} in the matchLabels map is equivalent to an element of matchExpressions, whose key field is \"key\", the operator is \"In\", and the values array contains only \"value\". The requirements are ANDed.";
            type = (types.nullOr (types.attrsOf types.str));
          };
        };

        config = {
          "matchExpressions" = mkOverride 1002 null;
          "matchLabels" = mkOverride 1002 null;
        };

      };
    "kaniop.rs.v1beta1.KanidmRadiusServerSpecAffinityPodAffinityRequiredDuringSchedulingIgnoredDuringExecutionLabelSelectorMatchExpressions" =
      {

        options = {
          "key" = mkOption {
            description = "key is the label key that the selector applies to.";
            type = types.str;
          };
          "operator" = mkOption {
            description = "operator represents a key's relationship to a set of values. Valid operators are In, NotIn, Exists and DoesNotExist.";
            type = types.str;
          };
          "values" = mkOption {
            description = "values is an array of string values. If the operator is In or NotIn, the values array must be non-empty. If the operator is Exists or DoesNotExist, the values array must be empty. This array is replaced during a strategic merge patch.";
            type = (types.nullOr (types.listOf types.str));
          };
        };

        config = {
          "values" = mkOverride 1002 null;
        };

      };
    "kaniop.rs.v1beta1.KanidmRadiusServerSpecAffinityPodAffinityRequiredDuringSchedulingIgnoredDuringExecutionNamespaceSelector" =
      {

        options = {
          "matchExpressions" = mkOption {
            description = "matchExpressions is a list of label selector requirements. The requirements are ANDed.";
            type = (
              types.nullOr (
                types.listOf (
                  submoduleOf "kaniop.rs.v1beta1.KanidmRadiusServerSpecAffinityPodAffinityRequiredDuringSchedulingIgnoredDuringExecutionNamespaceSelectorMatchExpressions"
                )
              )
            );
          };
          "matchLabels" = mkOption {
            description = "matchLabels is a map of {key,value} pairs. A single {key,value} in the matchLabels map is equivalent to an element of matchExpressions, whose key field is \"key\", the operator is \"In\", and the values array contains only \"value\". The requirements are ANDed.";
            type = (types.nullOr (types.attrsOf types.str));
          };
        };

        config = {
          "matchExpressions" = mkOverride 1002 null;
          "matchLabels" = mkOverride 1002 null;
        };

      };
    "kaniop.rs.v1beta1.KanidmRadiusServerSpecAffinityPodAffinityRequiredDuringSchedulingIgnoredDuringExecutionNamespaceSelectorMatchExpressions" =
      {

        options = {
          "key" = mkOption {
            description = "key is the label key that the selector applies to.";
            type = types.str;
          };
          "operator" = mkOption {
            description = "operator represents a key's relationship to a set of values. Valid operators are In, NotIn, Exists and DoesNotExist.";
            type = types.str;
          };
          "values" = mkOption {
            description = "values is an array of string values. If the operator is In or NotIn, the values array must be non-empty. If the operator is Exists or DoesNotExist, the values array must be empty. This array is replaced during a strategic merge patch.";
            type = (types.nullOr (types.listOf types.str));
          };
        };

        config = {
          "values" = mkOverride 1002 null;
        };

      };
    "kaniop.rs.v1beta1.KanidmRadiusServerSpecAffinityPodAntiAffinity" = {

      options = {
        "preferredDuringSchedulingIgnoredDuringExecution" = mkOption {
          description = "The scheduler will prefer to schedule pods to nodes that satisfy the anti-affinity expressions specified by this field, but it may choose a node that violates one or more of the expressions. The node that is most preferred is the one with the greatest sum of weights, i.e. for each node that meets all of the scheduling requirements (resource request, requiredDuringScheduling anti-affinity expressions, etc.), compute a sum by iterating through the elements of this field and adding \"weight\" to the sum if the node has pods which matches the corresponding podAffinityTerm; the node(s) with the highest sum are the most preferred.";
          type = (
            types.nullOr (
              types.listOf (
                submoduleOf "kaniop.rs.v1beta1.KanidmRadiusServerSpecAffinityPodAntiAffinityPreferredDuringSchedulingIgnoredDuringExecution"
              )
            )
          );
        };
        "requiredDuringSchedulingIgnoredDuringExecution" = mkOption {
          description = "If the anti-affinity requirements specified by this field are not met at scheduling time, the pod will not be scheduled onto the node. If the anti-affinity requirements specified by this field cease to be met at some point during pod execution (e.g. due to a pod label update), the system may or may not try to eventually evict the pod from its node. When there are multiple elements, the lists of nodes corresponding to each podAffinityTerm are intersected, i.e. all terms must be satisfied.";
          type = (
            types.nullOr (
              types.listOf (
                submoduleOf "kaniop.rs.v1beta1.KanidmRadiusServerSpecAffinityPodAntiAffinityRequiredDuringSchedulingIgnoredDuringExecution"
              )
            )
          );
        };
      };

      config = {
        "preferredDuringSchedulingIgnoredDuringExecution" = mkOverride 1002 null;
        "requiredDuringSchedulingIgnoredDuringExecution" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmRadiusServerSpecAffinityPodAntiAffinityPreferredDuringSchedulingIgnoredDuringExecution" =
      {

        options = {
          "podAffinityTerm" = mkOption {
            description = "Required. A pod affinity term, associated with the corresponding weight.";
            type = (
              submoduleOf "kaniop.rs.v1beta1.KanidmRadiusServerSpecAffinityPodAntiAffinityPreferredDuringSchedulingIgnoredDuringExecutionPodAffinityTerm"
            );
          };
          "weight" = mkOption {
            description = "weight associated with matching the corresponding podAffinityTerm, in the range 1-100.";
            type = types.int;
          };
        };

        config = { };

      };
    "kaniop.rs.v1beta1.KanidmRadiusServerSpecAffinityPodAntiAffinityPreferredDuringSchedulingIgnoredDuringExecutionPodAffinityTerm" =
      {

        options = {
          "labelSelector" = mkOption {
            description = "A label query over a set of resources, in this case pods. If it's null, this PodAffinityTerm matches with no Pods.";
            type = (
              types.nullOr (
                submoduleOf "kaniop.rs.v1beta1.KanidmRadiusServerSpecAffinityPodAntiAffinityPreferredDuringSchedulingIgnoredDuringExecutionPodAffinityTermLabelSelector"
              )
            );
          };
          "matchLabelKeys" = mkOption {
            description = "MatchLabelKeys is a set of pod label keys to select which pods will be taken into consideration. The keys are used to lookup values from the incoming pod labels, those key-value labels are merged with `labelSelector` as `key in (value)` to select the group of existing pods which pods will be taken into consideration for the incoming pod's pod (anti) affinity. Keys that don't exist in the incoming pod labels will be ignored. The default value is empty. The same key is forbidden to exist in both matchLabelKeys and labelSelector. Also, matchLabelKeys cannot be set when labelSelector isn't set. This is a beta field and requires enabling MatchLabelKeysInPodAffinity feature gate (enabled by default).";
            type = (types.nullOr (types.listOf types.str));
          };
          "mismatchLabelKeys" = mkOption {
            description = "MismatchLabelKeys is a set of pod label keys to select which pods will be taken into consideration. The keys are used to lookup values from the incoming pod labels, those key-value labels are merged with `labelSelector` as `key notin (value)` to select the group of existing pods which pods will be taken into consideration for the incoming pod's pod (anti) affinity. Keys that don't exist in the incoming pod labels will be ignored. The default value is empty. The same key is forbidden to exist in both mismatchLabelKeys and labelSelector. Also, mismatchLabelKeys cannot be set when labelSelector isn't set. This is a beta field and requires enabling MatchLabelKeysInPodAffinity feature gate (enabled by default).";
            type = (types.nullOr (types.listOf types.str));
          };
          "namespaceSelector" = mkOption {
            description = "A label query over the set of namespaces that the term applies to. The term is applied to the union of the namespaces selected by this field and the ones listed in the namespaces field. null selector and null or empty namespaces list means \"this pod's namespace\". An empty selector ({}) matches all namespaces.";
            type = (
              types.nullOr (
                submoduleOf "kaniop.rs.v1beta1.KanidmRadiusServerSpecAffinityPodAntiAffinityPreferredDuringSchedulingIgnoredDuringExecutionPodAffinityTermNamespaceSelector"
              )
            );
          };
          "namespaces" = mkOption {
            description = "namespaces specifies a static list of namespace names that the term applies to. The term is applied to the union of the namespaces listed in this field and the ones selected by namespaceSelector. null or empty namespaces list and null namespaceSelector means \"this pod's namespace\".";
            type = (types.nullOr (types.listOf types.str));
          };
          "topologyKey" = mkOption {
            description = "This pod should be co-located (affinity) or not co-located (anti-affinity) with the pods matching the labelSelector in the specified namespaces, where co-located is defined as running on a node whose value of the label with key topologyKey matches that of any node on which any of the selected pods is running. Empty topologyKey is not allowed.";
            type = types.str;
          };
        };

        config = {
          "labelSelector" = mkOverride 1002 null;
          "matchLabelKeys" = mkOverride 1002 null;
          "mismatchLabelKeys" = mkOverride 1002 null;
          "namespaceSelector" = mkOverride 1002 null;
          "namespaces" = mkOverride 1002 null;
        };

      };
    "kaniop.rs.v1beta1.KanidmRadiusServerSpecAffinityPodAntiAffinityPreferredDuringSchedulingIgnoredDuringExecutionPodAffinityTermLabelSelector" =
      {

        options = {
          "matchExpressions" = mkOption {
            description = "matchExpressions is a list of label selector requirements. The requirements are ANDed.";
            type = (
              types.nullOr (
                types.listOf (
                  submoduleOf "kaniop.rs.v1beta1.KanidmRadiusServerSpecAffinityPodAntiAffinityPreferredDuringSchedulingIgnoredDuringExecutionPodAffinityTermLabelSelectorMatchExpressions"
                )
              )
            );
          };
          "matchLabels" = mkOption {
            description = "matchLabels is a map of {key,value} pairs. A single {key,value} in the matchLabels map is equivalent to an element of matchExpressions, whose key field is \"key\", the operator is \"In\", and the values array contains only \"value\". The requirements are ANDed.";
            type = (types.nullOr (types.attrsOf types.str));
          };
        };

        config = {
          "matchExpressions" = mkOverride 1002 null;
          "matchLabels" = mkOverride 1002 null;
        };

      };
    "kaniop.rs.v1beta1.KanidmRadiusServerSpecAffinityPodAntiAffinityPreferredDuringSchedulingIgnoredDuringExecutionPodAffinityTermLabelSelectorMatchExpressions" =
      {

        options = {
          "key" = mkOption {
            description = "key is the label key that the selector applies to.";
            type = types.str;
          };
          "operator" = mkOption {
            description = "operator represents a key's relationship to a set of values. Valid operators are In, NotIn, Exists and DoesNotExist.";
            type = types.str;
          };
          "values" = mkOption {
            description = "values is an array of string values. If the operator is In or NotIn, the values array must be non-empty. If the operator is Exists or DoesNotExist, the values array must be empty. This array is replaced during a strategic merge patch.";
            type = (types.nullOr (types.listOf types.str));
          };
        };

        config = {
          "values" = mkOverride 1002 null;
        };

      };
    "kaniop.rs.v1beta1.KanidmRadiusServerSpecAffinityPodAntiAffinityPreferredDuringSchedulingIgnoredDuringExecutionPodAffinityTermNamespaceSelector" =
      {

        options = {
          "matchExpressions" = mkOption {
            description = "matchExpressions is a list of label selector requirements. The requirements are ANDed.";
            type = (
              types.nullOr (
                types.listOf (
                  submoduleOf "kaniop.rs.v1beta1.KanidmRadiusServerSpecAffinityPodAntiAffinityPreferredDuringSchedulingIgnoredDuringExecutionPodAffinityTermNamespaceSelectorMatchExpressions"
                )
              )
            );
          };
          "matchLabels" = mkOption {
            description = "matchLabels is a map of {key,value} pairs. A single {key,value} in the matchLabels map is equivalent to an element of matchExpressions, whose key field is \"key\", the operator is \"In\", and the values array contains only \"value\". The requirements are ANDed.";
            type = (types.nullOr (types.attrsOf types.str));
          };
        };

        config = {
          "matchExpressions" = mkOverride 1002 null;
          "matchLabels" = mkOverride 1002 null;
        };

      };
    "kaniop.rs.v1beta1.KanidmRadiusServerSpecAffinityPodAntiAffinityPreferredDuringSchedulingIgnoredDuringExecutionPodAffinityTermNamespaceSelectorMatchExpressions" =
      {

        options = {
          "key" = mkOption {
            description = "key is the label key that the selector applies to.";
            type = types.str;
          };
          "operator" = mkOption {
            description = "operator represents a key's relationship to a set of values. Valid operators are In, NotIn, Exists and DoesNotExist.";
            type = types.str;
          };
          "values" = mkOption {
            description = "values is an array of string values. If the operator is In or NotIn, the values array must be non-empty. If the operator is Exists or DoesNotExist, the values array must be empty. This array is replaced during a strategic merge patch.";
            type = (types.nullOr (types.listOf types.str));
          };
        };

        config = {
          "values" = mkOverride 1002 null;
        };

      };
    "kaniop.rs.v1beta1.KanidmRadiusServerSpecAffinityPodAntiAffinityRequiredDuringSchedulingIgnoredDuringExecution" =
      {

        options = {
          "labelSelector" = mkOption {
            description = "A label query over a set of resources, in this case pods. If it's null, this PodAffinityTerm matches with no Pods.";
            type = (
              types.nullOr (
                submoduleOf "kaniop.rs.v1beta1.KanidmRadiusServerSpecAffinityPodAntiAffinityRequiredDuringSchedulingIgnoredDuringExecutionLabelSelector"
              )
            );
          };
          "matchLabelKeys" = mkOption {
            description = "MatchLabelKeys is a set of pod label keys to select which pods will be taken into consideration. The keys are used to lookup values from the incoming pod labels, those key-value labels are merged with `labelSelector` as `key in (value)` to select the group of existing pods which pods will be taken into consideration for the incoming pod's pod (anti) affinity. Keys that don't exist in the incoming pod labels will be ignored. The default value is empty. The same key is forbidden to exist in both matchLabelKeys and labelSelector. Also, matchLabelKeys cannot be set when labelSelector isn't set. This is a beta field and requires enabling MatchLabelKeysInPodAffinity feature gate (enabled by default).";
            type = (types.nullOr (types.listOf types.str));
          };
          "mismatchLabelKeys" = mkOption {
            description = "MismatchLabelKeys is a set of pod label keys to select which pods will be taken into consideration. The keys are used to lookup values from the incoming pod labels, those key-value labels are merged with `labelSelector` as `key notin (value)` to select the group of existing pods which pods will be taken into consideration for the incoming pod's pod (anti) affinity. Keys that don't exist in the incoming pod labels will be ignored. The default value is empty. The same key is forbidden to exist in both mismatchLabelKeys and labelSelector. Also, mismatchLabelKeys cannot be set when labelSelector isn't set. This is a beta field and requires enabling MatchLabelKeysInPodAffinity feature gate (enabled by default).";
            type = (types.nullOr (types.listOf types.str));
          };
          "namespaceSelector" = mkOption {
            description = "A label query over the set of namespaces that the term applies to. The term is applied to the union of the namespaces selected by this field and the ones listed in the namespaces field. null selector and null or empty namespaces list means \"this pod's namespace\". An empty selector ({}) matches all namespaces.";
            type = (
              types.nullOr (
                submoduleOf "kaniop.rs.v1beta1.KanidmRadiusServerSpecAffinityPodAntiAffinityRequiredDuringSchedulingIgnoredDuringExecutionNamespaceSelector"
              )
            );
          };
          "namespaces" = mkOption {
            description = "namespaces specifies a static list of namespace names that the term applies to. The term is applied to the union of the namespaces listed in this field and the ones selected by namespaceSelector. null or empty namespaces list and null namespaceSelector means \"this pod's namespace\".";
            type = (types.nullOr (types.listOf types.str));
          };
          "topologyKey" = mkOption {
            description = "This pod should be co-located (affinity) or not co-located (anti-affinity) with the pods matching the labelSelector in the specified namespaces, where co-located is defined as running on a node whose value of the label with key topologyKey matches that of any node on which any of the selected pods is running. Empty topologyKey is not allowed.";
            type = types.str;
          };
        };

        config = {
          "labelSelector" = mkOverride 1002 null;
          "matchLabelKeys" = mkOverride 1002 null;
          "mismatchLabelKeys" = mkOverride 1002 null;
          "namespaceSelector" = mkOverride 1002 null;
          "namespaces" = mkOverride 1002 null;
        };

      };
    "kaniop.rs.v1beta1.KanidmRadiusServerSpecAffinityPodAntiAffinityRequiredDuringSchedulingIgnoredDuringExecutionLabelSelector" =
      {

        options = {
          "matchExpressions" = mkOption {
            description = "matchExpressions is a list of label selector requirements. The requirements are ANDed.";
            type = (
              types.nullOr (
                types.listOf (
                  submoduleOf "kaniop.rs.v1beta1.KanidmRadiusServerSpecAffinityPodAntiAffinityRequiredDuringSchedulingIgnoredDuringExecutionLabelSelectorMatchExpressions"
                )
              )
            );
          };
          "matchLabels" = mkOption {
            description = "matchLabels is a map of {key,value} pairs. A single {key,value} in the matchLabels map is equivalent to an element of matchExpressions, whose key field is \"key\", the operator is \"In\", and the values array contains only \"value\". The requirements are ANDed.";
            type = (types.nullOr (types.attrsOf types.str));
          };
        };

        config = {
          "matchExpressions" = mkOverride 1002 null;
          "matchLabels" = mkOverride 1002 null;
        };

      };
    "kaniop.rs.v1beta1.KanidmRadiusServerSpecAffinityPodAntiAffinityRequiredDuringSchedulingIgnoredDuringExecutionLabelSelectorMatchExpressions" =
      {

        options = {
          "key" = mkOption {
            description = "key is the label key that the selector applies to.";
            type = types.str;
          };
          "operator" = mkOption {
            description = "operator represents a key's relationship to a set of values. Valid operators are In, NotIn, Exists and DoesNotExist.";
            type = types.str;
          };
          "values" = mkOption {
            description = "values is an array of string values. If the operator is In or NotIn, the values array must be non-empty. If the operator is Exists or DoesNotExist, the values array must be empty. This array is replaced during a strategic merge patch.";
            type = (types.nullOr (types.listOf types.str));
          };
        };

        config = {
          "values" = mkOverride 1002 null;
        };

      };
    "kaniop.rs.v1beta1.KanidmRadiusServerSpecAffinityPodAntiAffinityRequiredDuringSchedulingIgnoredDuringExecutionNamespaceSelector" =
      {

        options = {
          "matchExpressions" = mkOption {
            description = "matchExpressions is a list of label selector requirements. The requirements are ANDed.";
            type = (
              types.nullOr (
                types.listOf (
                  submoduleOf "kaniop.rs.v1beta1.KanidmRadiusServerSpecAffinityPodAntiAffinityRequiredDuringSchedulingIgnoredDuringExecutionNamespaceSelectorMatchExpressions"
                )
              )
            );
          };
          "matchLabels" = mkOption {
            description = "matchLabels is a map of {key,value} pairs. A single {key,value} in the matchLabels map is equivalent to an element of matchExpressions, whose key field is \"key\", the operator is \"In\", and the values array contains only \"value\". The requirements are ANDed.";
            type = (types.nullOr (types.attrsOf types.str));
          };
        };

        config = {
          "matchExpressions" = mkOverride 1002 null;
          "matchLabels" = mkOverride 1002 null;
        };

      };
    "kaniop.rs.v1beta1.KanidmRadiusServerSpecAffinityPodAntiAffinityRequiredDuringSchedulingIgnoredDuringExecutionNamespaceSelectorMatchExpressions" =
      {

        options = {
          "key" = mkOption {
            description = "key is the label key that the selector applies to.";
            type = types.str;
          };
          "operator" = mkOption {
            description = "operator represents a key's relationship to a set of values. Valid operators are In, NotIn, Exists and DoesNotExist.";
            type = types.str;
          };
          "values" = mkOption {
            description = "values is an array of string values. If the operator is In or NotIn, the values array must be non-empty. If the operator is Exists or DoesNotExist, the values array must be empty. This array is replaced during a strategic merge patch.";
            type = (types.nullOr (types.listOf types.str));
          };
        };

        config = {
          "values" = mkOverride 1002 null;
        };

      };
    "kaniop.rs.v1beta1.KanidmRadiusServerSpecAuthorization" = {

      options = {
        "defaultVlan" = mkOption {
          description = "Fallback VLAN for permitted users. Valid production VLAN range: 1..4094.";
          type = (types.nullOr types.int);
        };
        "groupVlans" = mkOption {
          description = "Optional per-group VLAN mappings, independent of authorization groups.";
          type = (
            types.nullOr (
              types.listOf (submoduleOf "kaniop.rs.v1beta1.KanidmRadiusServerSpecAuthorizationGroupVlans")
            )
          );
        };
        "requiredGroups" = mkOption {
          description = "Users must belong to at least one of these Kanidm groups.";
          type = (types.listOf (types.withMaxLength 253 types.str));
        };
      };

      config = {
        "defaultVlan" = mkOverride 1002 null;
        "groupVlans" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmRadiusServerSpecAuthorizationGroupVlans" = {

      options = {
        "group" = mkOption {
          description = "Kanidm group SPN to map to a VLAN.";
          type = (types.withMaxLength 253 types.str);
        };
        "vlan" = mkOption {
          description = "";
          type = types.int;
        };
      };

      config = { };

    };
    "kaniop.rs.v1beta1.KanidmRadiusServerSpecClients" = {

      options = {
        "ipaddr" = mkOption {
          description = "IPv4/IPv6 address or nonzero CIDR identifying the connecting NAS.";
          type = types.str;
        };
        "name" = mkOption {
          description = "FreeRADIUS client name; safe ASCII letters, numbers, dash, underscore.";
          type = (types.withMaxLength 63 types.str);
        };
        "sharedSecretRef" = mkOption {
          description = "Reference to a same-namespace Secret key. Values are validated again\nafter reading to prevent injection into FreeRADIUS clients.conf.";
          type = (submoduleOf "kaniop.rs.v1beta1.KanidmRadiusServerSpecClientsSharedSecretRef");
        };
      };

      config = { };

    };
    "kaniop.rs.v1beta1.KanidmRadiusServerSpecClientsSharedSecretRef" = {

      options = {
        "key" = mkOption {
          description = "";
          type = types.str;
        };
        "name" = mkOption {
          description = "";
          type = types.str;
        };
      };

      config = { };

    };
    "kaniop.rs.v1beta1.KanidmRadiusServerSpecKanidmRef" = {

      options = {
        "name" = mkOption {
          description = "";
          type = types.str;
        };
        "namespace" = mkOption {
          description = "For cross-namespace resources. Reference Kanidm namespace. If omitted, the namespace of the\nresource will be used.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "namespace" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmRadiusServerSpecKanidmTls" = {

      options = {
        "caBundleRef" = mkOption {
          description = "Reference to a CA bundle for the Kanidm HTTPS endpoint. The operator\nnever disables hostname or certificate validation.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmRadiusServerSpecKanidmTlsCaBundleRef"));
        };
      };

      config = {
        "caBundleRef" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmRadiusServerSpecKanidmTlsCaBundleRef" = {

      options = {
        "key" = mkOption {
          description = "Key containing the PEM-encoded CA certificates.";
          type = types.str;
        };
        "kind" = mkOption {
          description = "Source type: ConfigMap (default) or Secret.";
          type = (
            types.nullOr (
              types.enum [
                "ConfigMap"
                "Secret"
              ]
            )
          );
        };
        "name" = mkOption {
          description = "Name of the ConfigMap or Secret containing the CA bundle.";
          type = types.str;
        };
      };

      config = {
        "kind" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmRadiusServerSpecRadiusTls" = {

      options = {
        "caKey" = mkOption {
          description = "Optional key in the same Secret containing the trusted EAP CA.";
          type = (types.nullOr types.str);
        };
        "certKey" = mkOption {
          description = "Key containing the PEM certificate chain, defaults to tls.crt.";
          type = (types.nullOr types.str);
        };
        "privateKeyKey" = mkOption {
          description = "Key containing the matching PEM private key, defaults to tls.key.";
          type = (types.nullOr types.str);
        };
        "secretRef" = mkOption {
          description = "Same-namespace Secret with EAP server certificate and private key.";
          type = (submoduleOf "kaniop.rs.v1beta1.KanidmRadiusServerSpecRadiusTlsSecretRef");
        };
      };

      config = {
        "caKey" = mkOverride 1002 null;
        "certKey" = mkOverride 1002 null;
        "privateKeyKey" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmRadiusServerSpecRadiusTlsSecretRef" = {

      options = {
        "name" = mkOption {
          description = "";
          type = types.str;
        };
      };

      config = { };

    };
    "kaniop.rs.v1beta1.KanidmRadiusServerSpecResources" = {

      options = {
        "claims" = mkOption {
          description = "Claims lists the names of resources, defined in spec.resourceClaims, that are used by this container.\n\nThis is an alpha field and requires enabling the DynamicResourceAllocation feature gate.\n\nThis field is immutable. It can only be set for containers.";
          type = (
            types.nullOr (
              coerceAttrsOfSubmodulesToListByKey "kaniop.rs.v1beta1.KanidmRadiusServerSpecResourcesClaims" "name"
                [ ]
            )
          );
          apply = attrsToList;
        };
        "limits" = mkOption {
          description = "Limits describes the maximum amount of compute resources allowed. More info: https://kubernetes.io/docs/concepts/configuration/manage-resources-containers/";
          type = (types.nullOr (types.attrsOf (types.either types.int types.str)));
        };
        "requests" = mkOption {
          description = "Requests describes the minimum amount of compute resources required. If Requests is omitted for a container, it defaults to Limits if that is explicitly specified, otherwise to an implementation-defined value. Requests cannot exceed Limits. More info: https://kubernetes.io/docs/concepts/configuration/manage-resources-containers/";
          type = (types.nullOr (types.attrsOf (types.either types.int types.str)));
        };
      };

      config = {
        "claims" = mkOverride 1002 null;
        "limits" = mkOverride 1002 null;
        "requests" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmRadiusServerSpecResourcesClaims" = {

      options = {
        "name" = mkOption {
          description = "Name must match the name of one entry in pod.spec.resourceClaims of the Pod where this field is used. It makes that resource available inside a container.";
          type = types.str;
        };
        "request" = mkOption {
          description = "Request is the name chosen for a request in the referenced claim. If empty, everything from the claim is made available, otherwise only the result of this request.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "request" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmRadiusServerSpecService" = {

      options = {
        "annotations" = mkOption {
          description = "Annotations to place on the Service (for cloud load balancers).";
          type = (types.nullOr (types.attrsOf types.str));
        };
        "externalTrafficPolicy" = mkOption {
          description = "Cluster or Local. Only allowed for NodePort and LoadBalancer Services:\nthe CRD rejects it on a ClusterIP Service, as Kubernetes does.";
          type = (types.nullOr types.str);
        };
        "port" = mkOption {
          description = "Exposed UDP Service port, defaults to 1812.";
          type = (types.nullOr types.int);
        };
        "type" = mkOption {
          description = "ClusterIP, NodePort or LoadBalancer. Defaults to ClusterIP.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "annotations" = mkOverride 1002 null;
        "externalTrafficPolicy" = mkOverride 1002 null;
        "port" = mkOverride 1002 null;
        "type" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmRadiusServerSpecTokenRotation" = {

      options = {
        "enabled" = mkOption {
          description = "Enable automatic secret rotation. Defaults to false (opt-in).";
          type = (types.nullOr types.bool);
        };
        "periodDays" = mkOption {
          description = "Rotation period in days. Secrets will be rotated when they are older than this period.\nDefaults to 90 days.";
          type = (types.nullOr (types.withMinimum 0.000000 types.int));
        };
      };

      config = {
        "enabled" = mkOverride 1002 null;
        "periodDays" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmRadiusServerSpecTolerations" = {

      options = {
        "effect" = mkOption {
          description = "Effect indicates the taint effect to match. Empty means match all taint effects. When specified, allowed values are NoSchedule, PreferNoSchedule and NoExecute.";
          type = (types.nullOr types.str);
        };
        "key" = mkOption {
          description = "Key is the taint key that the toleration applies to. Empty means match all taint keys. If the key is empty, operator must be Exists; this combination means to match all values and all keys.";
          type = (types.nullOr types.str);
        };
        "operator" = mkOption {
          description = "Operator represents a key's relationship to the value. Valid operators are Exists and Equal. Defaults to Equal. Exists is equivalent to wildcard for value, so that a pod can tolerate all taints of a particular category.";
          type = (types.nullOr types.str);
        };
        "tolerationSeconds" = mkOption {
          description = "TolerationSeconds represents the period of time the toleration (which must be of effect NoExecute, otherwise this field is ignored) tolerates the taint. By default, it is not set, which means tolerate the taint forever (do not evict). Zero and negative values will be treated as 0 (evict immediately) by the system.";
          type = (types.nullOr types.int);
        };
        "value" = mkOption {
          description = "Value is the taint value the toleration matches to. If the operator is Exists, the value should be empty, otherwise just a regular string.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "effect" = mkOverride 1002 null;
        "key" = mkOverride 1002 null;
        "operator" = mkOverride 1002 null;
        "tolerationSeconds" = mkOverride 1002 null;
        "value" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmRadiusServerSpecTopologySpreadConstraints" = {

      options = {
        "labelSelector" = mkOption {
          description = "LabelSelector is used to find matching pods. Pods that match this label selector are counted to determine the number of pods in their corresponding topology domain.";
          type = (
            types.nullOr (
              submoduleOf "kaniop.rs.v1beta1.KanidmRadiusServerSpecTopologySpreadConstraintsLabelSelector"
            )
          );
        };
        "matchLabelKeys" = mkOption {
          description = "MatchLabelKeys is a set of pod label keys to select the pods over which spreading will be calculated. The keys are used to lookup values from the incoming pod labels, those key-value labels are ANDed with labelSelector to select the group of existing pods over which spreading will be calculated for the incoming pod. The same key is forbidden to exist in both MatchLabelKeys and LabelSelector. MatchLabelKeys cannot be set when LabelSelector isn't set. Keys that don't exist in the incoming pod labels will be ignored. A null or empty list means only match against labelSelector.\n\nThis is a beta field and requires the MatchLabelKeysInPodTopologySpread feature gate to be enabled (enabled by default).";
          type = (types.nullOr (types.listOf types.str));
        };
        "maxSkew" = mkOption {
          description = "MaxSkew describes the degree to which pods may be unevenly distributed. When `whenUnsatisfiable=DoNotSchedule`, it is the maximum permitted difference between the number of matching pods in the target topology and the global minimum. The global minimum is the minimum number of matching pods in an eligible domain or zero if the number of eligible domains is less than MinDomains. For example, in a 3-zone cluster, MaxSkew is set to 1, and pods with the same labelSelector spread as 2/2/1: In this case, the global minimum is 1. | zone1 | zone2 | zone3 | |  P P  |  P P  |   P   | - if MaxSkew is 1, incoming pod can only be scheduled to zone3 to become 2/2/2; scheduling it onto zone1(zone2) would make the ActualSkew(3-1) on zone1(zone2) violate MaxSkew(1). - if MaxSkew is 2, incoming pod can be scheduled onto any zone. When `whenUnsatisfiable=ScheduleAnyway`, it is used to give higher precedence to topologies that satisfy it. It's a required field. Default value is 1 and 0 is not allowed.";
          type = types.int;
        };
        "minDomains" = mkOption {
          description = "MinDomains indicates a minimum number of eligible domains. When the number of eligible domains with matching topology keys is less than minDomains, Pod Topology Spread treats \"global minimum\" as 0, and then the calculation of Skew is performed. And when the number of eligible domains with matching topology keys equals or greater than minDomains, this value has no effect on scheduling. As a result, when the number of eligible domains is less than minDomains, scheduler won't schedule more than maxSkew Pods to those domains. If value is nil, the constraint behaves as if MinDomains is equal to 1. Valid values are integers greater than 0. When value is not nil, WhenUnsatisfiable must be DoNotSchedule.\n\nFor example, in a 3-zone cluster, MaxSkew is set to 2, MinDomains is set to 5 and pods with the same labelSelector spread as 2/2/2: | zone1 | zone2 | zone3 | |  P P  |  P P  |  P P  | The number of domains is less than 5(MinDomains), so \"global minimum\" is treated as 0. In this situation, new pod with the same labelSelector cannot be scheduled, because computed skew will be 3(3 - 0) if new Pod is scheduled to any of the three zones, it will violate MaxSkew.";
          type = (types.nullOr types.int);
        };
        "nodeAffinityPolicy" = mkOption {
          description = "NodeAffinityPolicy indicates how we will treat Pod's nodeAffinity/nodeSelector when calculating pod topology spread skew. Options are: - Honor: only nodes matching nodeAffinity/nodeSelector are included in the calculations. - Ignore: nodeAffinity/nodeSelector are ignored. All nodes are included in the calculations.\n\nIf this value is nil, the behavior is equivalent to the Honor policy. This is a beta-level feature default enabled by the NodeInclusionPolicyInPodTopologySpread feature flag.";
          type = (types.nullOr types.str);
        };
        "nodeTaintsPolicy" = mkOption {
          description = "NodeTaintsPolicy indicates how we will treat node taints when calculating pod topology spread skew. Options are: - Honor: nodes without taints, along with tainted nodes for which the incoming pod has a toleration, are included. - Ignore: node taints are ignored. All nodes are included.\n\nIf this value is nil, the behavior is equivalent to the Ignore policy. This is a beta-level feature default enabled by the NodeInclusionPolicyInPodTopologySpread feature flag.";
          type = (types.nullOr types.str);
        };
        "topologyKey" = mkOption {
          description = "TopologyKey is the key of node labels. Nodes that have a label with this key and identical values are considered to be in the same topology. We consider each <key, value> as a \"bucket\", and try to put balanced number of pods into each bucket. We define a domain as a particular instance of a topology. Also, we define an eligible domain as a domain whose nodes meet the requirements of nodeAffinityPolicy and nodeTaintsPolicy. e.g. If TopologyKey is \"kubernetes.io/hostname\", each Node is a domain of that topology. And, if TopologyKey is \"topology.kubernetes.io/zone\", each zone is a domain of that topology. It's a required field.";
          type = types.str;
        };
        "whenUnsatisfiable" = mkOption {
          description = "WhenUnsatisfiable indicates how to deal with a pod if it doesn't satisfy the spread constraint. - DoNotSchedule (default) tells the scheduler not to schedule it. - ScheduleAnyway tells the scheduler to schedule the pod in any location,\n  but giving higher precedence to topologies that would help reduce the\n  skew.\nA constraint is considered \"Unsatisfiable\" for an incoming pod if and only if every possible node assignment for that pod would violate \"MaxSkew\" on some topology. For example, in a 3-zone cluster, MaxSkew is set to 1, and pods with the same labelSelector spread as 3/1/1: | zone1 | zone2 | zone3 | | P P P |   P   |   P   | If WhenUnsatisfiable is set to DoNotSchedule, incoming pod can only be scheduled to zone2(zone3) to become 3/2/1(3/1/2) as ActualSkew(2-1) on zone2(zone3) satisfies MaxSkew(1). In other words, the cluster can still be imbalanced, but scheduler won't make it *more* imbalanced. It's a required field.";
          type = types.str;
        };
      };

      config = {
        "labelSelector" = mkOverride 1002 null;
        "matchLabelKeys" = mkOverride 1002 null;
        "minDomains" = mkOverride 1002 null;
        "nodeAffinityPolicy" = mkOverride 1002 null;
        "nodeTaintsPolicy" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmRadiusServerSpecTopologySpreadConstraintsLabelSelector" = {

      options = {
        "matchExpressions" = mkOption {
          description = "matchExpressions is a list of label selector requirements. The requirements are ANDed.";
          type = (
            types.nullOr (
              types.listOf (
                submoduleOf "kaniop.rs.v1beta1.KanidmRadiusServerSpecTopologySpreadConstraintsLabelSelectorMatchExpressions"
              )
            )
          );
        };
        "matchLabels" = mkOption {
          description = "matchLabels is a map of {key,value} pairs. A single {key,value} in the matchLabels map is equivalent to an element of matchExpressions, whose key field is \"key\", the operator is \"In\", and the values array contains only \"value\". The requirements are ANDed.";
          type = (types.nullOr (types.attrsOf types.str));
        };
      };

      config = {
        "matchExpressions" = mkOverride 1002 null;
        "matchLabels" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmRadiusServerSpecTopologySpreadConstraintsLabelSelectorMatchExpressions" = {

      options = {
        "key" = mkOption {
          description = "key is the label key that the selector applies to.";
          type = types.str;
        };
        "operator" = mkOption {
          description = "operator represents a key's relationship to a set of values. Valid operators are In, NotIn, Exists and DoesNotExist.";
          type = types.str;
        };
        "values" = mkOption {
          description = "values is an array of string values. If the operator is In or NotIn, the values array must be non-empty. If the operator is Exists or DoesNotExist, the values array must be empty. This array is replaced during a strategic merge patch.";
          type = (types.nullOr (types.listOf types.str));
        };
      };

      config = {
        "values" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmRadiusServerStatus" = {

      options = {
        "conditions" = mkOption {
          description = "`IdentityReady`, `ConfigurationReady`, `Available`, `Exposed` and\n`Rotating`; all five are always present.";
          type = (
            types.nullOr (types.listOf (submoduleOf "kaniop.rs.v1beta1.KanidmRadiusServerStatusConditions"))
          );
        };
        "configSecretName" = mkOption {
          description = "Immutable config Secret the Deployment template mounts.";
          type = (types.nullOr types.str);
        };
        "deploymentName" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "endpoint" = mkOption {
          description = "Address clients should use, `host:port` of the Service (shown as the\n`Endpoint` print column): the cluster IP for `ClusterIP`, `*:<nodePort>`\n(any node address) for `NodePort`, and the load balancer address for\n`LoadBalancer`. Absent until an address is assigned.";
          type = (types.nullOr types.str);
        };
        "observedGeneration" = mkOption {
          description = "";
          type = (types.nullOr types.int);
        };
        "ready" = mkOption {
          description = "True when the identity and configuration are ready, the rollout is\ncomplete and available, and the Service is exposed.";
          type = (types.nullOr types.bool);
        };
        "readyReplicas" = mkOption {
          description = "";
          type = (types.nullOr types.int);
        };
        "replicas" = mkOption {
          description = "Desired replicas of the Deployment.";
          type = (types.nullOr types.int);
        };
        "retiringTokenIds" = mkOption {
          description = "Tokens still on the account but no longer current; revoked once no\npod, ReplicaSet or template uses them. Informational only.";
          type = (types.nullOr (types.listOf types.str));
        };
        "serviceName" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "tokenId" = mkOption {
          description = "Id of the Kanidm API token the Deployment template runs with.";
          type = (types.nullOr types.str);
        };
        "tokenIssuedAt" = mkOption {
          description = "When Kanidm issued the current token.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "conditions" = mkOverride 1002 null;
        "configSecretName" = mkOverride 1002 null;
        "deploymentName" = mkOverride 1002 null;
        "endpoint" = mkOverride 1002 null;
        "observedGeneration" = mkOverride 1002 null;
        "ready" = mkOverride 1002 null;
        "readyReplicas" = mkOverride 1002 null;
        "replicas" = mkOverride 1002 null;
        "retiringTokenIds" = mkOverride 1002 null;
        "serviceName" = mkOverride 1002 null;
        "tokenId" = mkOverride 1002 null;
        "tokenIssuedAt" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmRadiusServerStatusConditions" = {

      options = {
        "lastTransitionTime" = mkOption {
          description = "lastTransitionTime is the last time the condition transitioned from one status to another. This should be when the underlying condition changed.  If that is not known, then using the time when the API field changed is acceptable.";
          type = types.str;
        };
        "message" = mkOption {
          description = "message is a human readable message indicating details about the transition. This may be an empty string.";
          type = types.str;
        };
        "observedGeneration" = mkOption {
          description = "observedGeneration represents the .metadata.generation that the condition was set based upon. For instance, if .metadata.generation is currently 12, but the .status.conditions[x].observedGeneration is 9, the condition is out of date with respect to the current state of the instance.";
          type = (types.nullOr types.int);
        };
        "reason" = mkOption {
          description = "reason contains a programmatic identifier indicating the reason for the condition's last transition. Producers of specific condition types may define expected values and meanings for this field, and whether the values are considered a guaranteed API. The value should be a CamelCase string. This field may not be empty.";
          type = types.str;
        };
        "status" = mkOption {
          description = "status of the condition, one of True, False, Unknown.";
          type = types.str;
        };
        "type" = mkOption {
          description = "type of condition in CamelCase or in foo.example.com/CamelCase.";
          type = types.str;
        };
      };

      config = {
        "observedGeneration" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmRestore" = {

      options = {
        "apiVersion" = mkOption {
          description = "\nAPIVersion defines the versioned schema of this representation of an object.\nServers should convert recognized schemas to the latest internal value, and\nmay reject unrecognized values.\nMore info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#resources\n";
          type = (types.nullOr types.str);
        };
        "kind" = mkOption {
          description = "\nKind is a string value representing the REST resource this object represents.\nServers may infer this from the endpoint the client submits requests to.\nCannot be updated.\nIn CamelCase.\nMore info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#types-kinds\n";
          type = (types.nullOr types.str);
        };
        "metadata" = mkOption {
          description = "Standard object's metadata. More info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#metadata";
          type = (types.nullOr (globalSubmoduleOf "io.k8s.apimachinery.pkg.apis.meta.v1.ObjectMeta"));
        };
        "spec" = mkOption {
          description = "";
          type = (submoduleOf "kaniop.rs.v1beta1.KanidmRestoreSpec");
        };
        "status" = mkOption {
          description = "";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmRestoreStatus"));
        };
      };

      config = {
        "apiVersion" = mkOverride 1002 null;
        "kind" = mkOverride 1002 null;
        "metadata" = mkOverride 1002 null;
        "status" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmRestoreSpec" = {

      options = {
        "restoreImage" = mkOption {
          description = "";
          type = types.str;
        };
        "safetyBackup" = mkOption {
          description = "";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmRestoreSpecSafetyBackup"));
        };
        "source" = mkOption {
          description = "";
          type = (submoduleOf "kaniop.rs.v1beta1.KanidmRestoreSpecSource");
        };
        "targetRef" = mkOption {
          description = "";
          type = (submoduleOf "kaniop.rs.v1beta1.KanidmRestoreSpecTargetRef");
        };
      };

      config = {
        "safetyBackup" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmRestoreSpecSafetyBackup" = {

      options = {
        "repositoryRef" = mkOption {
          description = "Reference to the KanidmBackupRepository used for the pre-restore safety backup.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmRestoreSpecSafetyBackupRepositoryRef"));
        };
        "skip" = mkOption {
          description = "Skip the mandatory safety backup. Requires break-glass annotations.";
          type = (types.nullOr types.bool);
        };
      };

      config = {
        "repositoryRef" = mkOverride 1002 null;
        "skip" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmRestoreSpecSafetyBackupRepositoryRef" = {

      options = {
        "name" = mkOption {
          description = "";
          type = types.str;
        };
      };

      config = { };

    };
    "kaniop.rs.v1beta1.KanidmRestoreSpecSource" = {

      options = {
        "backupRef" = mkOption {
          description = "Remote cataloged backup reference. Mutually exclusive with `local`.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmRestoreSpecSourceBackupRef"));
        };
        "local" = mkOption {
          description = "Local file source. Mutually exclusive with `backupRef`.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmRestoreSpecSourceLocal"));
        };
      };

      config = {
        "backupRef" = mkOverride 1002 null;
        "local" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmRestoreSpecSourceBackupRef" = {

      options = {
        "name" = mkOption {
          description = "Name of a KanidmBackup resource in the same namespace representing a committed remote backup.";
          type = types.str;
        };
      };

      config = { };

    };
    "kaniop.rs.v1beta1.KanidmRestoreSpecSourceLocal" = {

      options = {
        "fileName" = mkOption {
          description = "Basename of a local scheduled backup below /data/backups. Paths and traversal are rejected.";
          type = types.str;
        };
      };

      config = { };

    };
    "kaniop.rs.v1beta1.KanidmRestoreSpecTargetRef" = {

      options = {
        "name" = mkOption {
          description = "";
          type = types.str;
        };
        "uid" = mkOption {
          description = "";
          type = types.str;
        };
      };

      config = { };

    };
    "kaniop.rs.v1beta1.KanidmRestoreStatus" = {

      options = {
        "certificatesCleared" = mkOption {
          description = "";
          type = (types.nullOr types.bool);
        };
        "conditions" = mkOption {
          description = "";
          type = (
            types.nullOr (types.listOf (submoduleOf "kaniop.rs.v1beta1.KanidmRestoreStatusConditions"))
          );
        };
        "databaseMutationStarted" = mkOption {
          description = "";
          type = (types.nullOr types.bool);
        };
        "message" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "observedGeneration" = mkOption {
          description = "";
          type = (types.nullOr types.int);
        };
        "observedTargetUid" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "originalReplicas" = mkOption {
          description = "";
          type = (
            types.nullOr (types.listOf (submoduleOf "kaniop.rs.v1beta1.KanidmRestoreStatusOriginalReplicas"))
          );
        };
        "phase" = mkOption {
          description = "";
          type = (
            types.nullOr (
              types.enum [
                "Pending"
                "Validating"
                "Quiescing"
                "SafetyBackup"
                "PreparingSource"
                "RestoringPrimary"
                "Verifying"
                "RebuildingReplicas"
                "Resuming"
                "Completed"
                "Failed"
              ]
            )
          );
        };
        "phaseTimestamps" = mkOption {
          description = "";
          type = (types.nullOr (types.attrsOf types.str));
        };
        "replicasCleared" = mkOption {
          description = "";
          type = (types.nullOr types.bool);
        };
        "restoreJobName" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "safetyBackupExpectedBackupId" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "safetyBackupJobName" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "safetyBackupManifestKey" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "safetyBackupPayloadSha256" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "safetyBackupRef" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "sourcePrepJobName" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "verifyJobName" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "certificatesCleared" = mkOverride 1002 null;
        "conditions" = mkOverride 1002 null;
        "databaseMutationStarted" = mkOverride 1002 null;
        "message" = mkOverride 1002 null;
        "observedGeneration" = mkOverride 1002 null;
        "observedTargetUid" = mkOverride 1002 null;
        "originalReplicas" = mkOverride 1002 null;
        "phase" = mkOverride 1002 null;
        "phaseTimestamps" = mkOverride 1002 null;
        "replicasCleared" = mkOverride 1002 null;
        "restoreJobName" = mkOverride 1002 null;
        "safetyBackupExpectedBackupId" = mkOverride 1002 null;
        "safetyBackupJobName" = mkOverride 1002 null;
        "safetyBackupManifestKey" = mkOverride 1002 null;
        "safetyBackupPayloadSha256" = mkOverride 1002 null;
        "safetyBackupRef" = mkOverride 1002 null;
        "sourcePrepJobName" = mkOverride 1002 null;
        "verifyJobName" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmRestoreStatusConditions" = {

      options = {
        "lastTransitionTime" = mkOption {
          description = "lastTransitionTime is the last time the condition transitioned from one status to another. This should be when the underlying condition changed.  If that is not known, then using the time when the API field changed is acceptable.";
          type = types.str;
        };
        "message" = mkOption {
          description = "message is a human readable message indicating details about the transition. This may be an empty string.";
          type = types.str;
        };
        "observedGeneration" = mkOption {
          description = "observedGeneration represents the .metadata.generation that the condition was set based upon. For instance, if .metadata.generation is currently 12, but the .status.conditions[x].observedGeneration is 9, the condition is out of date with respect to the current state of the instance.";
          type = (types.nullOr types.int);
        };
        "reason" = mkOption {
          description = "reason contains a programmatic identifier indicating the reason for the condition's last transition. Producers of specific condition types may define expected values and meanings for this field, and whether the values are considered a guaranteed API. The value should be a CamelCase string. This field may not be empty.";
          type = types.str;
        };
        "status" = mkOption {
          description = "status of the condition, one of True, False, Unknown.";
          type = types.str;
        };
        "type" = mkOption {
          description = "type of condition in CamelCase or in foo.example.com/CamelCase.";
          type = types.str;
        };
      };

      config = {
        "observedGeneration" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmRestoreStatusOriginalReplicas" = {

      options = {
        "group" = mkOption {
          description = "";
          type = types.str;
        };
        "replicas" = mkOption {
          description = "";
          type = types.int;
        };
      };

      config = { };

    };
    "kaniop.rs.v1beta1.KanidmServiceAccount" = {

      options = {
        "apiVersion" = mkOption {
          description = "\nAPIVersion defines the versioned schema of this representation of an object.\nServers should convert recognized schemas to the latest internal value, and\nmay reject unrecognized values.\nMore info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#resources\n";
          type = (types.nullOr types.str);
        };
        "kind" = mkOption {
          description = "\nKind is a string value representing the REST resource this object represents.\nServers may infer this from the endpoint the client submits requests to.\nCannot be updated.\nIn CamelCase.\nMore info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#types-kinds\n";
          type = (types.nullOr types.str);
        };
        "metadata" = mkOption {
          description = "Standard object's metadata. More info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#metadata";
          type = (types.nullOr (globalSubmoduleOf "io.k8s.apimachinery.pkg.apis.meta.v1.ObjectMeta"));
        };
        "spec" = mkOption {
          description = "A service account represents a non-human account in Kanidm used for programmatic access and\nintegrations. Service accounts can have API tokens generated and associated with them for\nidentification and granting extended access rights. These accounts are managed by delegated\nadministrators and can have expiry times and other auditing information attached.\nMore info:\nhttps://kanidm.github.io/kanidm/master/accounts/service_accounts.html";
          type = (submoduleOf "kaniop.rs.v1beta1.KanidmServiceAccountSpec");
        };
        "status" = mkOption {
          description = "Most recent observed status of the Kanidm Service Account. Read-only.\nMore info:\nhttps://github.com/kubernetes/community/blob/master/devel/sig-architecture/api-conventions.md#spec-and-status";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmServiceAccountStatus"));
        };
      };

      config = {
        "apiVersion" = mkOverride 1002 null;
        "kind" = mkOverride 1002 null;
        "metadata" = mkOverride 1002 null;
        "status" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmServiceAccountSpec" = {

      options = {
        "apiTokenRotation" = mkOption {
          description = "Automatic rotation configuration for API tokens. When enabled, the operator will rotate\nAPI tokens periodically by destroying and recreating them. This results in new token values\nbeing written to their associated Kubernetes secrets.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmServiceAccountSpecApiTokenRotation"));
        };
        "apiTokens" = mkOption {
          description = "API tokens to be associated with the service account. If omitted, no tokens will be\nassociated. If specified, the operator will ensure that the tokens exist with the\nspecified attributes. If the tokens already exist, they will be updated to match the\nspecified attributes. If the tokens are removed from the spec, they will be deleted from\nthe service account.";
          type = (
            types.nullOr (types.listOf (submoduleOf "kaniop.rs.v1beta1.KanidmServiceAccountSpecApiTokens"))
          );
        };
        "credentialsRotation" = mkOption {
          description = "Automatic rotation configuration for the credentials secret. Only applies when\ngenerate_credentials is true. When enabled, the operator will regenerate the password\nperiodically based on the configured rotation period.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmServiceAccountSpecCredentialsRotation"));
        };
        "generateCredentials" = mkOption {
          description = "Whether to generate credentials for the service account. If true, the operator will create\na Kubernetes secret containing the service account's password. If false, no secret\nwill be created. Defaults to false.\nSecret name: `{{ name }}-kanidm-service-account-credentials`";
          type = (types.nullOr types.bool);
        };
        "kanidmName" = mkOption {
          description = "The name of the entity in Kanidm. If not specified, the Kubernetes resource name is used.\nUse this field to manage Kanidm entities with names that don't conform to Kubernetes naming rules\n(e.g., entities with underscores like `idm_admin` or `idm_all_persons`).\nThis field is immutable and cannot be changed after creation.";
          type = (types.nullOr types.str);
        };
        "kanidmRef" = mkOption {
          description = "KanidmRef is a reference to a Kanidm object in the same cluster. It is used to specify where\nthe object is stored.";
          type = (submoduleOf "kaniop.rs.v1beta1.KanidmServiceAccountSpecKanidmRef");
        };
        "posixAttributes" = mkOption {
          description = "POSIX attributes for the service account. When specified, the operator will activate them.\nIf omitted, the operator retains the attributes in the database but ceases to manage them.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmServiceAccountSpecPosixAttributes"));
        };
        "serviceAccountAttributes" = mkOption {
          description = "Attributes that personally identify a service account.\n\nThe attributes defined here are set by the operator. If you want to manage those attributes\nfrom the database, do not set them here.\nAdditionally, if you unset them here, they will be kept in the database.";
          type = (submoduleOf "kaniop.rs.v1beta1.KanidmServiceAccountSpecServiceAccountAttributes");
        };
      };

      config = {
        "apiTokenRotation" = mkOverride 1002 null;
        "apiTokens" = mkOverride 1002 null;
        "credentialsRotation" = mkOverride 1002 null;
        "generateCredentials" = mkOverride 1002 null;
        "kanidmName" = mkOverride 1002 null;
        "posixAttributes" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmServiceAccountSpecApiTokenRotation" = {

      options = {
        "enabled" = mkOption {
          description = "Enable automatic secret rotation. Defaults to false (opt-in).";
          type = (types.nullOr types.bool);
        };
        "periodDays" = mkOption {
          description = "Rotation period in days. Secrets will be rotated when they are older than this period.\nDefaults to 90 days.";
          type = (types.nullOr (types.withMinimum 0.000000 types.int));
        };
      };

      config = {
        "enabled" = mkOverride 1002 null;
        "periodDays" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmServiceAccountSpecApiTokens" = {

      options = {
        "expiry" = mkOption {
          description = "An optional rfc3339 time of the format \"YYYY-MM-DDTHH:MM:SS+TZ\",\n\"2020-09-25T11:22:02+10:00\". After this time the api token will no longer be valid.";
          type = (types.nullOr types.str);
        };
        "label" = mkOption {
          description = "A string describing the token. This is not used to identify the token, it is only for human\ndescription of the tokens purpose.";
          type = types.str;
        };
        "purpose" = mkOption {
          description = "The purpose of the API token.";
          type = (
            types.nullOr (
              types.enum [
                "readonly"
                "readwrite"
              ]
            )
          );
        };
        "secretName" = mkOption {
          description = "The name of the Kubernetes secret where the token value is stored.\n**WARNING**: A change to this field will result in a token rotation.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "expiry" = mkOverride 1002 null;
        "purpose" = mkOverride 1002 null;
        "secretName" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmServiceAccountSpecCredentialsRotation" = {

      options = {
        "enabled" = mkOption {
          description = "Enable automatic secret rotation. Defaults to false (opt-in).";
          type = (types.nullOr types.bool);
        };
        "periodDays" = mkOption {
          description = "Rotation period in days. Secrets will be rotated when they are older than this period.\nDefaults to 90 days.";
          type = (types.nullOr (types.withMinimum 0.000000 types.int));
        };
      };

      config = {
        "enabled" = mkOverride 1002 null;
        "periodDays" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmServiceAccountSpecKanidmRef" = {

      options = {
        "name" = mkOption {
          description = "";
          type = types.str;
        };
        "namespace" = mkOption {
          description = "For cross-namespace resources. Reference Kanidm namespace. If omitted, the namespace of the\nresource will be used.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "namespace" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmServiceAccountSpecPosixAttributes" = {

      options = {
        "gidnumber" = mkOption {
          description = "The group ID number (GID) for the person account. In Kanidm there is no difference between\na UID and a GID number.\n\nIf omitted, Kanidm will generate it automatically.\n\nMore info:\nhttps://kanidm.github.io/kanidm/stable/accounts/posix_accounts_and_groups.html#uid-and-gid-numbers";
          type = (types.nullOr (types.withMinimum 0.000000 types.int));
        };
        "loginshell" = mkOption {
          description = "The login shell for the person account.\n\nThis sets the default shell that will be used when the user logs in via SSH or other\nmechanisms that require a shell. Common values include /bin/bash, /bin/zsh, /bin/sh.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "gidnumber" = mkOverride 1002 null;
        "loginshell" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmServiceAccountSpecServiceAccountAttributes" = {

      options = {
        "accountExpire" = mkOption {
          description = "Set an accounts expiry time.\n\nIf omitted, the account will not expire.";
          type = (types.nullOr types.str);
        };
        "accountValidFrom" = mkOption {
          description = "Set an account valid from time.\n\nIf omitted, the account will be valid from the time of creation.";
          type = (types.nullOr types.str);
        };
        "displayname" = mkOption {
          description = "Set the display name for the service account.";
          type = types.str;
        };
        "entryManagedBy" = mkOption {
          description = "Name/spn of a group or account that have entry manager rights over this service account.";
          type = types.str;
        };
        "mail" = mkOption {
          description = "Set the mail address, can be set multiple times for multiple addresses. The first listed\nmail address is the 'primary'.";
          type = (types.nullOr (types.listOf types.str));
        };
      };

      config = {
        "accountExpire" = mkOverride 1002 null;
        "accountValidFrom" = mkOverride 1002 null;
        "mail" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmServiceAccountStatus" = {

      options = {
        "apiTokens" = mkOption {
          description = "";
          type = (types.listOf (submoduleOf "kaniop.rs.v1beta1.KanidmServiceAccountStatusApiTokens"));
        };
        "conditions" = mkOption {
          description = "";
          type = (
            types.nullOr (types.listOf (submoduleOf "kaniop.rs.v1beta1.KanidmServiceAccountStatusConditions"))
          );
        };
        "credentialsSecret" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "gid" = mkOption {
          description = "";
          type = (types.nullOr (types.withMinimum 0.000000 types.int));
        };
        "kanidmRef" = mkOption {
          description = "";
          type = types.str;
        };
        "ready" = mkOption {
          description = "";
          type = types.bool;
        };
      };

      config = {
        "conditions" = mkOverride 1002 null;
        "credentialsSecret" = mkOverride 1002 null;
        "gid" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmServiceAccountStatusApiTokens" = {

      options = {
        "expiry" = mkOption {
          description = "Time is a wrapper around time.Time which supports correct marshaling to YAML and JSON.  Wrappers are provided for many of the factory methods that the time package offers.";
          type = (types.nullOr types.str);
        };
        "label" = mkOption {
          description = "";
          type = types.str;
        };
        "purpose" = mkOption {
          description = "";
          type = (
            types.nullOr (
              types.enum [
                "readonly"
                "readwrite"
              ]
            )
          );
        };
        "secretName" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "tokenId" = mkOption {
          description = "The unique identifier for this API token in Kanidm, used for management operations.";
          type = types.str;
        };
      };

      config = {
        "expiry" = mkOverride 1002 null;
        "purpose" = mkOverride 1002 null;
        "secretName" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmServiceAccountStatusConditions" = {

      options = {
        "lastTransitionTime" = mkOption {
          description = "lastTransitionTime is the last time the condition transitioned from one status to another. This should be when the underlying condition changed.  If that is not known, then using the time when the API field changed is acceptable.";
          type = types.str;
        };
        "message" = mkOption {
          description = "message is a human readable message indicating details about the transition. This may be an empty string.";
          type = types.str;
        };
        "observedGeneration" = mkOption {
          description = "observedGeneration represents the .metadata.generation that the condition was set based upon. For instance, if .metadata.generation is currently 12, but the .status.conditions[x].observedGeneration is 9, the condition is out of date with respect to the current state of the instance.";
          type = (types.nullOr types.int);
        };
        "reason" = mkOption {
          description = "reason contains a programmatic identifier indicating the reason for the condition's last transition. Producers of specific condition types may define expected values and meanings for this field, and whether the values are considered a guaranteed API. The value should be a CamelCase string. This field may not be empty.";
          type = types.str;
        };
        "status" = mkOption {
          description = "status of the condition, one of True, False, Unknown.";
          type = types.str;
        };
        "type" = mkOption {
          description = "type of condition in CamelCase or in foo.example.com/CamelCase.";
          type = types.str;
        };
      };

      config = {
        "observedGeneration" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpec" = {

      options = {
        "automountServiceAccountToken" = mkOption {
          description = "AutomountServiceAccountToken indicates whether a service account token should be automatically mounted.\nIf not specified, defaults to true (the token is mounted).\nSetting this to false is recommended for security-sensitive applications.\nMore info: https://kubernetes.io/docs/tasks/configure-pod-container/configure-service-account/";
          type = (types.nullOr types.bool);
        };
        "containers" = mkOption {
          description = "Containers allows injecting additional containers or modifying operator generated\ncontainers. This can be used to allow adding an authentication proxy to the Pods or to\nchange the behavior of an operator generated container. Containers described here modify\nan operator generated container if they share the same name and modifications are done\nvia a strategic merge patch.\n\nThe name of container managed by the operator is: kanidm\n\nOverriding containers is entirely outside the scope of what the maintainers will support\nand by doing so, you accept that this behaviour may break at any time without notice.";
          type = (
            types.nullOr (
              coerceAttrsOfSubmodulesToListByKey "kaniop.rs.v1beta1.KanidmSpecContainers" "name" [ ]
            )
          );
          apply = attrsToList;
        };
        "disableUpgradeChecks" = mkOption {
          description = "Before starting an upgrade, perform pre-upgrade checks to ensure that data can be\nsafely migrated to the new version. If pre-checks fail, image change is disallowed.\nIf set to true, upgrade pre-checks are skipped. Defaults to false.";
          type = (types.nullOr types.bool);
        };
        "dnsConfig" = mkOption {
          description = "Defines the DNS configuration for the pods.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecDnsConfig"));
        };
        "dnsPolicy" = mkOption {
          description = "Defines the DNS policy for the pods.";
          type = (types.nullOr types.str);
        };
        "domain" = mkOption {
          description = "The DNS domain name of the server. This is used in a number of security-critical\ncontexts such as webauthn, so it *must* match your DNS hostname. It is used to\ncreate security principal names such as `william@idm.example.com` so that in a\n(future) trust configuration it is possible to have unique Security Principal\nNames (spns) throughout the topology.\n\nThis cannot be changed after creation.";
          type = types.str;
        };
        "domainAppearance" = mkOption {
          description = "Domain appearance customization settings.\nAllows customizing the display name and site image (logo) shown on the Kanidm signin page.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecDomainAppearance"));
        };
        "enableServiceLinks" = mkOption {
          description = "EnableServiceLinks indicates whether information about services should be injected into pod's\nenvironment variables, matching the syntax of Docker links.\nDefaults to false for security reasons (prevents service environment variable injection).\nSet to true only if you need Kubernetes to inject service information as environment variables.\nMore info: https://kubernetes.io/docs/concepts/services-networking/service/#environment-variables";
          type = (types.nullOr types.bool);
        };
        "env" = mkOption {
          description = "List of environment variables to set in the `kanidm` container.\nThis can be used to set Kanidm configuration options.\nMore info: https://kanidm.github.io/kanidm/master/server_configuration.html";
          type = (
            types.nullOr (coerceAttrsOfSubmodulesToListByKey "kaniop.rs.v1beta1.KanidmSpecEnv" "name" [ ])
          );
          apply = attrsToList;
        };
        "externalReplicationNodes" = mkOption {
          description = "List of external replication nodes. This is used to configure replication between\ndifferent Kanidm clusters.\n\n**WARNING**: `admin` and `idm_admin` passwords are going to be reset.";
          type = (
            types.nullOr (
              coerceAttrsOfSubmodulesToListByKey "kaniop.rs.v1beta1.KanidmSpecExternalReplicationNodes" "name" [ ]
            )
          );
          apply = attrsToList;
        };
        "gateway" = mkOption {
          description = "Gateway API configuration for the Kanidm cluster.\n\nAllows configuring an HTTPRoute for Gateway API-based ingress routing.\nThe HTTPRoute will route traffic to the Kanidm service using the specified parentRefs\nto attach to Gateway(s).\nBoth ingress and gateway can be configured simultaneously for migration scenarios.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecGateway"));
        };
        "groupNamespaceSelector" = mkOption {
          description = "Namespaces to match for KanidmGroups discovery.\n\n- Not defined (default): matches only the current namespace where this Kanidm resource is deployed\n- Empty selector `{}`: matches all namespaces in the cluster\n- Selector with labels: matches namespaces with matching labels\n\nExample for all namespaces: `groupNamespaceSelector: {}`";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecGroupNamespaceSelector"));
        };
        "hostAliases" = mkOption {
          description = "Optional list of hosts and IPs that will be injected into the Pod's hosts file if specified.";
          type = (types.nullOr (types.listOf (submoduleOf "kaniop.rs.v1beta1.KanidmSpecHostAliases")));
        };
        "hostNetwork" = mkOption {
          description = "Use the host's network namespace if true.\n\nMake sure to understand the security implications if you want to enable it\n(https://kubernetes.io/docs/concepts/configuration/overview/).\n\nWhen hostNetwork is enabled, this will set the DNS policy to ClusterFirstWithHostNet\nautomatically.";
          type = (types.nullOr types.bool);
        };
        "hostUsers" = mkOption {
          description = "HostUsers controls how the user namespace is configured for the pod.\nIf set to true, the pod will use the host's user namespace.\nIf set to false or not specified, the pod will use a user namespace configured by the runtime.\nThis feature requires support in the container runtime and Kubernetes 1.27+.\nMore info: https://kubernetes.io/docs/concepts/workloads/pods/user-namespaces/";
          type = (types.nullOr types.bool);
        };
        "image" = mkOption {
          description = "Container image name. More info: https://kubernetes.io/docs/concepts/containers/images\nThis field is optional to allow higher level config management to default or override\ncontainer images in workload controllers like StatefulSets.";
          type = (types.nullOr types.str);
        };
        "imagePullPolicy" = mkOption {
          description = "Image pull policy. One of Always, Never, IfNotPresent. Defaults to Always if :latest tag\nis specified, or IfNotPresent otherwise. Cannot be updated.\nMore info: https://kubernetes.io/docs/concepts/containers/images#updating-images";
          type = (types.nullOr types.str);
        };
        "ingress" = mkOption {
          description = "Ingress configuration for the Kanidm cluster.\n\nThe domain specified in the Kanidm spec will be used as the ingress host.\nTLS is required and must be configured at the ingress controller level (termination or\npassthrough).\nWhen running multiple replicas, configure session affinity on your ingress controller to\nensure proper session handling.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecIngress"));
        };
        "initContainers" = mkOption {
          description = "InitContainers allows injecting initContainers to the Pod definition. Those can be used to\ne.g. fetch secrets for injection into the Kanidm configuration from external sources.\nAny errors during the execution of an initContainer will lead to a restart of the Pod.\nMore info: https://kubernetes.io/docs/concepts/workloads/pods/init-containers/\nInitContainers described here modify an operator generated init containers if they share\nthe same name and modifications are done via a strategic merge patch.\n\nThe names of init container name managed by the operator are: * init-config-reloader.\n\nOverriding init containers is entirely outside the scope of what the maintainers will\nsupport and by doing so, you accept that this behaviour may break at any time without notice.";
          type = (
            types.nullOr (
              coerceAttrsOfSubmodulesToListByKey "kaniop.rs.v1beta1.KanidmSpecInitContainers" "name" [ ]
            )
          );
          apply = attrsToList;
        };
        "ipFamily" = mkOption {
          description = "IP family for bind addresses. Defaults to IPv4.\n\n- `ipv4`: Uses 0.0.0.0 for bind addresses (default)\n- `ipv6`: Uses [::] for bind addresses";
          type = (
            types.nullOr (
              types.enum [
                "ipv4"
                "ipv6"
              ]
            )
          );
        };
        "ldapPortName" = mkOption {
          description = "Defines the port name used for the LDAP service. If not defined, LDAP service will not be\nconfigured. Service port will be `3636`.\n\nStartTLS is not supported due to security risks such as credential leakage and MITM attacks\nthat are fundamental in how StartTLS works. StartTLS can not be repaired to prevent this.\nLDAPS is the only secure method of communicating to any LDAP server. Kanidm will use its\ncertificates for both HTTPS and LDAPS.";
          type = (types.nullOr types.str);
        };
        "logLevel" = mkOption {
          description = "Log level for Kanidm.";
          type = (
            types.nullOr (
              types.enum [
                "trace"
                "debug"
                "info"
              ]
            )
          );
        };
        "mailSender" = mkOption {
          description = "Mail sender configuration for sending emails (password reset links, notifications).\nWhen enabled, the operator automatically creates a service account in Kanidm's\n`idm_message_senders` group, generates an API token, and deploys the `kanidm-mail-sender`\ncomponent.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecMailSender"));
        };
        "minReadySeconds" = mkOption {
          description = "Minimum number of seconds for which a newly created Pod should be ready without any of its\ncontainer crashing for it to be considered available. Defaults to 0 (pod will be considered\navailable as soon as it is ready)";
          type = (types.nullOr types.int);
        };
        "oauth2ClientNamespaceSelector" = mkOption {
          description = "Namespaces to match for KanidmOAuth2Clients discovery.\n\n- Not defined (default): matches only the current namespace where this Kanidm resource is deployed\n- Empty selector `{}`: matches all namespaces in the cluster\n- Selector with labels: matches namespaces with matching labels\n\nExample for all namespaces: `oauth2ClientNamespaceSelector: {}`";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecOauth2ClientNamespaceSelector"));
        };
        "origin" = mkOption {
          description = "The origin for webauthn. This is the url to the server,\nwith the port included if it is non-standard (any port\nexcept 443). This must match or be a descendent of the\ndomain name you configure above. If these two items are\nnot consistent, the server WILL refuse to start!\norigin = \"https://idm.example.com\"\n# OR\norigin = \"https://idm.example.com:8443\"\n\nDefaults to `https://<domain>` if not specified.";
          type = (types.nullOr types.str);
        };
        "persistentVolumeClaimRetentionPolicy" = mkOption {
          description = "The field controls if and how PVCs are deleted during the lifecycle of a StatefulSet.\nThe default behavior is all PVCs are retained.\nThis is a beta field from 1.27. It requires enabling the StatefulSetAutoDeletePVC feature\ngate.";
          type = (
            types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecPersistentVolumeClaimRetentionPolicy")
          );
        };
        "personNamespaceSelector" = mkOption {
          description = "Namespaces to match for KanidmPersonAccounts discovery.\n\n- Not defined (default): matches only the current namespace where this Kanidm resource is deployed\n- Empty selector `{}`: matches all namespaces in the cluster\n- Selector with labels: matches namespaces with matching labels\n\nExample for all namespaces: `personNamespaceSelector: {}`";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecPersonNamespaceSelector"));
        };
        "podAnnotations" = mkOption {
          description = "Annotations to add to the Pod templates created for all replica groups.\n\nThese annotations are applied to `spec.template.metadata.annotations` of the\noperator-generated StatefulSets. Per-replica-group `podAnnotations` override entries with\nthe same key.\n\nThe operator-managed `kanidm.kaniop.rs/tls-secret-hash` annotation always takes precedence\nover user-provided values.\nMore info: https://kubernetes.io/docs/concepts/overview/working-with-objects/annotations";
          type = (types.nullOr (types.attrsOf types.str));
        };
        "podLabels" = mkOption {
          description = "Labels to add to the Pod templates created for all replica groups.\n\nPer-replica-group `podLabels` override entries with the same key.\nOperator-managed labels take precedence. Custom labels are not part of StatefulSet selectors.";
          type = (types.nullOr (types.attrsOf types.str));
        };
        "portName" = mkOption {
          description = "Port name used for the pods and governing service. Defaults to https.";
          type = (types.nullOr types.str);
        };
        "priorityClassName" = mkOption {
          description = "Name of the Kubernetes PriorityClass for Kanidm server pods.\nA replica group can override this value. If unset, Kubernetes uses its default priority.";
          type = (types.nullOr types.str);
        };
        "radiusServerNamespaceSelector" = mkOption {
          description = "Namespaces permitted to hold KanidmRadiusServer resources referencing this\nKanidm cluster. Absent selector permits only this Kanidm's namespace.\nAn empty selector `{}` permits all namespaces; a non-empty selector\nadmits only matching namespaces. Independent of service accounts.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecRadiusServerNamespaceSelector"));
        };
        "regionIngress" = mkOption {
          description = "Region-specific ingress configuration for multi-region deployments.\n\nAllows defining ingress settings for a specific region, using a subdomain of the main\nKanidm domain.\nTLS is required and must be configured at the ingress controller level (termination or\npassthrough).\nFor multi-region deployments, configure session affinity on your ingress controller to ensure proper session handling.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecRegionIngress"));
        };
        "replicaGroups" = mkOption {
          description = "Different group of replicas with specific configuration as role, resources, affinity rules, and more.\nEach group will be deployed as a separate StatefulSet.";
          type = (coerceAttrsOfSubmodulesToListByKey "kaniop.rs.v1beta1.KanidmSpecReplicaGroups" "name" [ ]);
          apply = attrsToList;
        };
        "runtimeClassName" = mkOption {
          description = "RuntimeClassName refers to a RuntimeClass object in the node.k8s.io API group,\nwhich should be used to run the pods in this Kanidm cluster.\nIf no RuntimeClass resource matches the named class, the pod will not be run.\nIf unset or empty, the \"legacy\" RuntimeClass will be used, which is an implicit\nclass with an empty definition that uses the default runtime handler.\nMore info: https://kubernetes.io/docs/concepts/containers/runtime-class/";
          type = (types.nullOr types.str);
        };
        "securityContext" = mkOption {
          description = "SecurityContext holds pod-level security attributes and common container settings.\nThis defaults to the default PodSecurityContext.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecSecurityContext"));
        };
        "service" = mkOption {
          description = "Service defines the service configuration for the Kanidm server.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecService"));
        };
        "serviceAccountNamespaceSelector" = mkOption {
          description = "Namespaces to match for KanidmServiceAccounts discovery.\n\n- Not defined (default): matches only the current namespace where this Kanidm resource is deployed\n- Empty selector `{}`: matches all namespaces in the cluster\n- Selector with labels: matches namespaces with matching labels\n\nExample for all namespaces: `serviceAccountNamespaceSelector: {}`";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecServiceAccountNamespaceSelector"));
        };
        "statefulSetLabels" = mkOption {
          description = "Labels to add to the StatefulSets created for all replica groups.\n\nPer-replica-group `statefulSetLabels` override entries with the same key.\nOperator-managed labels take precedence.";
          type = (types.nullOr (types.attrsOf types.str));
        };
        "storage" = mkOption {
          description = "StorageSpec defines the configured storage for a group Kanidm servers.\nIf no storage option is specified, then by default an\n[EmptyDir](https://kubernetes.io/docs/concepts/storage/volumes/#emptydir) will be used.\n\nIf multiple storage options are specified, priority will be given as follows:\n 1. emptyDir\n 2. ephemeral\n 3. volumeClaimTemplate\n\nNote: Kaniop does not resize PVCs until Kubernetes fix\n[KEP-4650](https://github.com/kubernetes/enhancements/issues/4650).\nChanges to `volumeClaimTemplates` (e.g., PVC resize or StorageClass changes)\nare applied non-destructively; the operator does not delete/recreate the\nStatefulSet for PVC template modifications.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecStorage"));
        };
        "tlsSecretName" = mkOption {
          description = "Specifies the name of the secret holding the TLS private key and certificate for the server.\nIf not provided, the ingress secret will be used. The server will not start if the secret\nis missing.";
          type = (types.nullOr types.str);
        };
        "volumeMounts" = mkOption {
          description = "VolumeMounts allows the configuration of additional VolumeMounts.\n\nVolumeMounts will be appended to other VolumeMounts in the kanidm' container, that are\ngenerated as a result of StorageSpec objects.";
          type = (
            types.nullOr (
              coerceAttrsOfSubmodulesToListByKey "kaniop.rs.v1beta1.KanidmSpecVolumeMounts" "name" [ ]
            )
          );
          apply = attrsToList;
        };
        "volumes" = mkOption {
          description = "Volumes allows the configuration of additional volumes on the output StatefulSet\ndefinition. Volumes specified will be appended to other volumes that are generated as a\nresult of StorageSpec objects.";
          type = (
            types.nullOr (coerceAttrsOfSubmodulesToListByKey "kaniop.rs.v1beta1.KanidmSpecVolumes" "name" [ ])
          );
          apply = attrsToList;
        };
      };

      config = {
        "automountServiceAccountToken" = mkOverride 1002 null;
        "containers" = mkOverride 1002 null;
        "disableUpgradeChecks" = mkOverride 1002 null;
        "dnsConfig" = mkOverride 1002 null;
        "dnsPolicy" = mkOverride 1002 null;
        "domainAppearance" = mkOverride 1002 null;
        "enableServiceLinks" = mkOverride 1002 null;
        "env" = mkOverride 1002 null;
        "externalReplicationNodes" = mkOverride 1002 null;
        "gateway" = mkOverride 1002 null;
        "groupNamespaceSelector" = mkOverride 1002 null;
        "hostAliases" = mkOverride 1002 null;
        "hostNetwork" = mkOverride 1002 null;
        "hostUsers" = mkOverride 1002 null;
        "image" = mkOverride 1002 null;
        "imagePullPolicy" = mkOverride 1002 null;
        "ingress" = mkOverride 1002 null;
        "initContainers" = mkOverride 1002 null;
        "ipFamily" = mkOverride 1002 null;
        "ldapPortName" = mkOverride 1002 null;
        "logLevel" = mkOverride 1002 null;
        "mailSender" = mkOverride 1002 null;
        "minReadySeconds" = mkOverride 1002 null;
        "oauth2ClientNamespaceSelector" = mkOverride 1002 null;
        "origin" = mkOverride 1002 null;
        "persistentVolumeClaimRetentionPolicy" = mkOverride 1002 null;
        "personNamespaceSelector" = mkOverride 1002 null;
        "podAnnotations" = mkOverride 1002 null;
        "podLabels" = mkOverride 1002 null;
        "portName" = mkOverride 1002 null;
        "priorityClassName" = mkOverride 1002 null;
        "radiusServerNamespaceSelector" = mkOverride 1002 null;
        "regionIngress" = mkOverride 1002 null;
        "runtimeClassName" = mkOverride 1002 null;
        "securityContext" = mkOverride 1002 null;
        "service" = mkOverride 1002 null;
        "serviceAccountNamespaceSelector" = mkOverride 1002 null;
        "statefulSetLabels" = mkOverride 1002 null;
        "storage" = mkOverride 1002 null;
        "tlsSecretName" = mkOverride 1002 null;
        "volumeMounts" = mkOverride 1002 null;
        "volumes" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecContainers" = {

      options = {
        "args" = mkOption {
          description = "Arguments to the entrypoint. The container image's CMD is used if this is not provided. Variable references $(VAR_NAME) are expanded using the container's environment. If a variable cannot be resolved, the reference in the input string will be unchanged. Double $$ are reduced to a single $, which allows for escaping the $(VAR_NAME) syntax: i.e. \"$$(VAR_NAME)\" will produce the string literal \"$(VAR_NAME)\". Escaped references will never be expanded, regardless of whether the variable exists or not. Cannot be updated. More info: https://kubernetes.io/docs/tasks/inject-data-application/define-command-argument-container/#running-a-command-in-a-shell";
          type = (types.nullOr (types.listOf types.str));
        };
        "command" = mkOption {
          description = "Entrypoint array. Not executed within a shell. The container image's ENTRYPOINT is used if this is not provided. Variable references $(VAR_NAME) are expanded using the container's environment. If a variable cannot be resolved, the reference in the input string will be unchanged. Double $$ are reduced to a single $, which allows for escaping the $(VAR_NAME) syntax: i.e. \"$$(VAR_NAME)\" will produce the string literal \"$(VAR_NAME)\". Escaped references will never be expanded, regardless of whether the variable exists or not. Cannot be updated. More info: https://kubernetes.io/docs/tasks/inject-data-application/define-command-argument-container/#running-a-command-in-a-shell";
          type = (types.nullOr (types.listOf types.str));
        };
        "env" = mkOption {
          description = "List of environment variables to set in the container. Cannot be updated.";
          type = (
            types.nullOr (
              coerceAttrsOfSubmodulesToListByKey "kaniop.rs.v1beta1.KanidmSpecContainersEnv" "name" [ ]
            )
          );
          apply = attrsToList;
        };
        "envFrom" = mkOption {
          description = "List of sources to populate environment variables in the container. The keys defined within a source must be a C_IDENTIFIER. All invalid keys will be reported as an event when the container is starting. When a key exists in multiple sources, the value associated with the last source will take precedence. Values defined by an Env with a duplicate key will take precedence. Cannot be updated.";
          type = (types.nullOr (types.listOf (submoduleOf "kaniop.rs.v1beta1.KanidmSpecContainersEnvFrom")));
        };
        "image" = mkOption {
          description = "Container image name. More info: https://kubernetes.io/docs/concepts/containers/images This field is optional to allow higher level config management to default or override container images in workload controllers like Deployments and StatefulSets.";
          type = (types.nullOr types.str);
        };
        "imagePullPolicy" = mkOption {
          description = "Image pull policy. One of Always, Never, IfNotPresent. Defaults to Always if :latest tag is specified, or IfNotPresent otherwise. Cannot be updated. More info: https://kubernetes.io/docs/concepts/containers/images#updating-images";
          type = (types.nullOr types.str);
        };
        "lifecycle" = mkOption {
          description = "Actions that the management system should take in response to container lifecycle events. Cannot be updated.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecContainersLifecycle"));
        };
        "livenessProbe" = mkOption {
          description = "Periodic probe of container liveness. Container will be restarted if the probe fails. Cannot be updated. More info: https://kubernetes.io/docs/concepts/workloads/pods/pod-lifecycle#container-probes";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecContainersLivenessProbe"));
        };
        "name" = mkOption {
          description = "Name of the container specified as a DNS_LABEL. Each container in a pod must have a unique name (DNS_LABEL). Cannot be updated.";
          type = types.str;
        };
        "ports" = mkOption {
          description = "List of ports to expose from the container. Not specifying a port here DOES NOT prevent that port from being exposed. Any port which is listening on the default \"0.0.0.0\" address inside a container will be accessible from the network. Modifying this array with strategic merge patch may corrupt the data. For more information See https://github.com/kubernetes/kubernetes/issues/108255. Cannot be updated.";
          type = (
            types.nullOr (
              coerceAttrsOfSubmodulesToListByKey "kaniop.rs.v1beta1.KanidmSpecContainersPorts" "name" [ ]
            )
          );
          apply = attrsToList;
        };
        "readinessProbe" = mkOption {
          description = "Periodic probe of container service readiness. Container will be removed from service endpoints if the probe fails. Cannot be updated. More info: https://kubernetes.io/docs/concepts/workloads/pods/pod-lifecycle#container-probes";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecContainersReadinessProbe"));
        };
        "resizePolicy" = mkOption {
          description = "Resources resize policy for the container.";
          type = (
            types.nullOr (types.listOf (submoduleOf "kaniop.rs.v1beta1.KanidmSpecContainersResizePolicy"))
          );
        };
        "resources" = mkOption {
          description = "Compute Resources required by this container. Cannot be updated. More info: https://kubernetes.io/docs/concepts/configuration/manage-resources-containers/";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecContainersResources"));
        };
        "restartPolicy" = mkOption {
          description = "RestartPolicy defines the restart behavior of individual containers in a pod. This field may only be set for init containers, and the only allowed value is \"Always\". For non-init containers or when this field is not specified, the restart behavior is defined by the Pod's restart policy and the container type. Setting the RestartPolicy as \"Always\" for the init container will have the following effect: this init container will be continually restarted on exit until all regular containers have terminated. Once all regular containers have completed, all init containers with restartPolicy \"Always\" will be shut down. This lifecycle differs from normal init containers and is often referred to as a \"sidecar\" container. Although this init container still starts in the init container sequence, it does not wait for the container to complete before proceeding to the next init container. Instead, the next init container starts immediately after this init container is started, or after any startupProbe has successfully completed.";
          type = (types.nullOr types.str);
        };
        "securityContext" = mkOption {
          description = "SecurityContext defines the security options the container should be run with. If set, the fields of SecurityContext override the equivalent fields of PodSecurityContext. More info: https://kubernetes.io/docs/tasks/configure-pod-container/security-context/";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecContainersSecurityContext"));
        };
        "startupProbe" = mkOption {
          description = "StartupProbe indicates that the Pod has successfully initialized. If specified, no other probes are executed until this completes successfully. If this probe fails, the Pod will be restarted, just as if the livenessProbe failed. This can be used to provide different probe parameters at the beginning of a Pod's lifecycle, when it might take a long time to load data or warm a cache, than during steady-state operation. This cannot be updated. More info: https://kubernetes.io/docs/concepts/workloads/pods/pod-lifecycle#container-probes";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecContainersStartupProbe"));
        };
        "stdin" = mkOption {
          description = "Whether this container should allocate a buffer for stdin in the container runtime. If this is not set, reads from stdin in the container will always result in EOF. Default is false.";
          type = (types.nullOr types.bool);
        };
        "stdinOnce" = mkOption {
          description = "Whether the container runtime should close the stdin channel after it has been opened by a single attach. When stdin is true the stdin stream will remain open across multiple attach sessions. If stdinOnce is set to true, stdin is opened on container start, is empty until the first client attaches to stdin, and then remains open and accepts data until the client disconnects, at which time stdin is closed and remains closed until the container is restarted. If this flag is false, a container processes that reads from stdin will never receive an EOF. Default is false";
          type = (types.nullOr types.bool);
        };
        "terminationMessagePath" = mkOption {
          description = "Optional: Path at which the file to which the container's termination message will be written is mounted into the container's filesystem. Message written is intended to be brief final status, such as an assertion failure message. Will be truncated by the node if greater than 4096 bytes. The total message length across all containers will be limited to 12kb. Defaults to /dev/termination-log. Cannot be updated.";
          type = (types.nullOr types.str);
        };
        "terminationMessagePolicy" = mkOption {
          description = "Indicate how the termination message should be populated. File will use the contents of terminationMessagePath to populate the container status message on both success and failure. FallbackToLogsOnError will use the last chunk of container log output if the termination message file is empty and the container exited with an error. The log output is limited to 2048 bytes or 80 lines, whichever is smaller. Defaults to File. Cannot be updated.";
          type = (types.nullOr types.str);
        };
        "tty" = mkOption {
          description = "Whether this container should allocate a TTY for itself, also requires 'stdin' to be true. Default is false.";
          type = (types.nullOr types.bool);
        };
        "volumeDevices" = mkOption {
          description = "volumeDevices is the list of block devices to be used by the container.";
          type = (
            types.nullOr (
              coerceAttrsOfSubmodulesToListByKey "kaniop.rs.v1beta1.KanidmSpecContainersVolumeDevices" "name" [ ]
            )
          );
          apply = attrsToList;
        };
        "volumeMounts" = mkOption {
          description = "Pod volumes to mount into the container's filesystem. Cannot be updated.";
          type = (
            types.nullOr (
              coerceAttrsOfSubmodulesToListByKey "kaniop.rs.v1beta1.KanidmSpecContainersVolumeMounts" "name" [ ]
            )
          );
          apply = attrsToList;
        };
        "workingDir" = mkOption {
          description = "Container's working directory. If not specified, the container runtime's default will be used, which might be configured in the container image. Cannot be updated.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "args" = mkOverride 1002 null;
        "command" = mkOverride 1002 null;
        "env" = mkOverride 1002 null;
        "envFrom" = mkOverride 1002 null;
        "image" = mkOverride 1002 null;
        "imagePullPolicy" = mkOverride 1002 null;
        "lifecycle" = mkOverride 1002 null;
        "livenessProbe" = mkOverride 1002 null;
        "ports" = mkOverride 1002 null;
        "readinessProbe" = mkOverride 1002 null;
        "resizePolicy" = mkOverride 1002 null;
        "resources" = mkOverride 1002 null;
        "restartPolicy" = mkOverride 1002 null;
        "securityContext" = mkOverride 1002 null;
        "startupProbe" = mkOverride 1002 null;
        "stdin" = mkOverride 1002 null;
        "stdinOnce" = mkOverride 1002 null;
        "terminationMessagePath" = mkOverride 1002 null;
        "terminationMessagePolicy" = mkOverride 1002 null;
        "tty" = mkOverride 1002 null;
        "volumeDevices" = mkOverride 1002 null;
        "volumeMounts" = mkOverride 1002 null;
        "workingDir" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecContainersEnv" = {

      options = {
        "name" = mkOption {
          description = "Name of the environment variable. Must be a C_IDENTIFIER.";
          type = types.str;
        };
        "value" = mkOption {
          description = "Variable references $(VAR_NAME) are expanded using the previously defined environment variables in the container and any service environment variables. If a variable cannot be resolved, the reference in the input string will be unchanged. Double $$ are reduced to a single $, which allows for escaping the $(VAR_NAME) syntax: i.e. \"$$(VAR_NAME)\" will produce the string literal \"$(VAR_NAME)\". Escaped references will never be expanded, regardless of whether the variable exists or not. Defaults to \"\".";
          type = (types.nullOr types.str);
        };
        "valueFrom" = mkOption {
          description = "Source for the environment variable's value. Cannot be used if value is not empty.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecContainersEnvValueFrom"));
        };
      };

      config = {
        "value" = mkOverride 1002 null;
        "valueFrom" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecContainersEnvFrom" = {

      options = {
        "configMapRef" = mkOption {
          description = "The ConfigMap to select from";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecContainersEnvFromConfigMapRef"));
        };
        "prefix" = mkOption {
          description = "An optional identifier to prepend to each key in the ConfigMap. Must be a C_IDENTIFIER.";
          type = (types.nullOr types.str);
        };
        "secretRef" = mkOption {
          description = "The Secret to select from";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecContainersEnvFromSecretRef"));
        };
      };

      config = {
        "configMapRef" = mkOverride 1002 null;
        "prefix" = mkOverride 1002 null;
        "secretRef" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecContainersEnvFromConfigMapRef" = {

      options = {
        "name" = mkOption {
          description = "Name of the referent. This field is effectively required, but due to backwards compatibility is allowed to be empty. Instances of this type with an empty value here are almost certainly wrong. More info: https://kubernetes.io/docs/concepts/overview/working-with-objects/names/#names";
          type = types.str;
        };
        "optional" = mkOption {
          description = "Specify whether the ConfigMap must be defined";
          type = (types.nullOr types.bool);
        };
      };

      config = {
        "optional" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecContainersEnvFromSecretRef" = {

      options = {
        "name" = mkOption {
          description = "Name of the referent. This field is effectively required, but due to backwards compatibility is allowed to be empty. Instances of this type with an empty value here are almost certainly wrong. More info: https://kubernetes.io/docs/concepts/overview/working-with-objects/names/#names";
          type = types.str;
        };
        "optional" = mkOption {
          description = "Specify whether the Secret must be defined";
          type = (types.nullOr types.bool);
        };
      };

      config = {
        "optional" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecContainersEnvValueFrom" = {

      options = {
        "configMapKeyRef" = mkOption {
          description = "Selects a key of a ConfigMap.";
          type = (
            types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecContainersEnvValueFromConfigMapKeyRef")
          );
        };
        "fieldRef" = mkOption {
          description = "Selects a field of the pod: supports metadata.name, metadata.namespace, `metadata.labels['<KEY>']`, `metadata.annotations['<KEY>']`, spec.nodeName, spec.serviceAccountName, status.hostIP, status.podIP, status.podIPs.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecContainersEnvValueFromFieldRef"));
        };
        "resourceFieldRef" = mkOption {
          description = "Selects a resource of the container: only resources limits and requests (limits.cpu, limits.memory, limits.ephemeral-storage, requests.cpu, requests.memory and requests.ephemeral-storage) are currently supported.";
          type = (
            types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecContainersEnvValueFromResourceFieldRef")
          );
        };
        "secretKeyRef" = mkOption {
          description = "Selects a key of a secret in the pod's namespace";
          type = (
            types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecContainersEnvValueFromSecretKeyRef")
          );
        };
      };

      config = {
        "configMapKeyRef" = mkOverride 1002 null;
        "fieldRef" = mkOverride 1002 null;
        "resourceFieldRef" = mkOverride 1002 null;
        "secretKeyRef" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecContainersEnvValueFromConfigMapKeyRef" = {

      options = {
        "key" = mkOption {
          description = "The key to select.";
          type = types.str;
        };
        "name" = mkOption {
          description = "Name of the referent. This field is effectively required, but due to backwards compatibility is allowed to be empty. Instances of this type with an empty value here are almost certainly wrong. More info: https://kubernetes.io/docs/concepts/overview/working-with-objects/names/#names";
          type = types.str;
        };
        "optional" = mkOption {
          description = "Specify whether the ConfigMap or its key must be defined";
          type = (types.nullOr types.bool);
        };
      };

      config = {
        "optional" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecContainersEnvValueFromFieldRef" = {

      options = {
        "apiVersion" = mkOption {
          description = "Version of the schema the FieldPath is written in terms of, defaults to \"v1\".";
          type = (types.nullOr types.str);
        };
        "fieldPath" = mkOption {
          description = "Path of the field to select in the specified API version.";
          type = types.str;
        };
      };

      config = {
        "apiVersion" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecContainersEnvValueFromResourceFieldRef" = {

      options = {
        "containerName" = mkOption {
          description = "Container name: required for volumes, optional for env vars";
          type = (types.nullOr types.str);
        };
        "divisor" = mkOption {
          description = "Specifies the output format of the exposed resources, defaults to \"1\"";
          type = (types.nullOr (types.either types.int types.str));
        };
        "resource" = mkOption {
          description = "Required: resource to select";
          type = types.str;
        };
      };

      config = {
        "containerName" = mkOverride 1002 null;
        "divisor" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecContainersEnvValueFromSecretKeyRef" = {

      options = {
        "key" = mkOption {
          description = "The key of the secret to select from.  Must be a valid secret key.";
          type = types.str;
        };
        "name" = mkOption {
          description = "Name of the referent. This field is effectively required, but due to backwards compatibility is allowed to be empty. Instances of this type with an empty value here are almost certainly wrong. More info: https://kubernetes.io/docs/concepts/overview/working-with-objects/names/#names";
          type = types.str;
        };
        "optional" = mkOption {
          description = "Specify whether the Secret or its key must be defined";
          type = (types.nullOr types.bool);
        };
      };

      config = {
        "optional" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecContainersLifecycle" = {

      options = {
        "postStart" = mkOption {
          description = "PostStart is called immediately after a container is created. If the handler fails, the container is terminated and restarted according to its restart policy. Other management of the container blocks until the hook completes. More info: https://kubernetes.io/docs/concepts/containers/container-lifecycle-hooks/#container-hooks";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecContainersLifecyclePostStart"));
        };
        "preStop" = mkOption {
          description = "PreStop is called immediately before a container is terminated due to an API request or management event such as liveness/startup probe failure, preemption, resource contention, etc. The handler is not called if the container crashes or exits. The Pod's termination grace period countdown begins before the PreStop hook is executed. Regardless of the outcome of the handler, the container will eventually terminate within the Pod's termination grace period (unless delayed by finalizers). Other management of the container blocks until the hook completes or until the termination grace period is reached. More info: https://kubernetes.io/docs/concepts/containers/container-lifecycle-hooks/#container-hooks";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecContainersLifecyclePreStop"));
        };
      };

      config = {
        "postStart" = mkOverride 1002 null;
        "preStop" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecContainersLifecyclePostStart" = {

      options = {
        "exec" = mkOption {
          description = "Exec specifies a command to execute in the container.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecContainersLifecyclePostStartExec"));
        };
        "httpGet" = mkOption {
          description = "HTTPGet specifies an HTTP GET request to perform.";
          type = (
            types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecContainersLifecyclePostStartHttpGet")
          );
        };
        "sleep" = mkOption {
          description = "Sleep represents a duration that the container should sleep.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecContainersLifecyclePostStartSleep"));
        };
        "tcpSocket" = mkOption {
          description = "Deprecated. TCPSocket is NOT supported as a LifecycleHandler and kept for backward compatibility. There is no validation of this field and lifecycle hooks will fail at runtime when it is specified.";
          type = (
            types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecContainersLifecyclePostStartTcpSocket")
          );
        };
      };

      config = {
        "exec" = mkOverride 1002 null;
        "httpGet" = mkOverride 1002 null;
        "sleep" = mkOverride 1002 null;
        "tcpSocket" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecContainersLifecyclePostStartExec" = {

      options = {
        "command" = mkOption {
          description = "Command is the command line to execute inside the container, the working directory for the command  is root ('/') in the container's filesystem. The command is simply exec'd, it is not run inside a shell, so traditional shell instructions ('|', etc) won't work. To use a shell, you need to explicitly call out to that shell. Exit status of 0 is treated as live/healthy and non-zero is unhealthy.";
          type = (types.nullOr (types.listOf types.str));
        };
      };

      config = {
        "command" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecContainersLifecyclePostStartHttpGet" = {

      options = {
        "host" = mkOption {
          description = "Host name to connect to, defaults to the pod IP. You probably want to set \"Host\" in httpHeaders instead.";
          type = (types.nullOr types.str);
        };
        "httpHeaders" = mkOption {
          description = "Custom headers to set in the request. HTTP allows repeated headers.";
          type = (
            types.nullOr (
              coerceAttrsOfSubmodulesToListByKey
                "kaniop.rs.v1beta1.KanidmSpecContainersLifecyclePostStartHttpGetHttpHeaders"
                "name"
                [ ]
            )
          );
          apply = attrsToList;
        };
        "path" = mkOption {
          description = "Path to access on the HTTP server.";
          type = (types.nullOr types.str);
        };
        "port" = mkOption {
          description = "Name or number of the port to access on the container. Number must be in the range 1 to 65535. Name must be an IANA_SVC_NAME.";
          type = (types.either types.int types.str);
        };
        "scheme" = mkOption {
          description = "Scheme to use for connecting to the host. Defaults to HTTP.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "host" = mkOverride 1002 null;
        "httpHeaders" = mkOverride 1002 null;
        "path" = mkOverride 1002 null;
        "scheme" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecContainersLifecyclePostStartHttpGetHttpHeaders" = {

      options = {
        "name" = mkOption {
          description = "The header field name. This will be canonicalized upon output, so case-variant names will be understood as the same header.";
          type = types.str;
        };
        "value" = mkOption {
          description = "The header field value";
          type = types.str;
        };
      };

      config = { };

    };
    "kaniop.rs.v1beta1.KanidmSpecContainersLifecyclePostStartSleep" = {

      options = {
        "seconds" = mkOption {
          description = "Seconds is the number of seconds to sleep.";
          type = types.int;
        };
      };

      config = { };

    };
    "kaniop.rs.v1beta1.KanidmSpecContainersLifecyclePostStartTcpSocket" = {

      options = {
        "host" = mkOption {
          description = "Optional: Host name to connect to, defaults to the pod IP.";
          type = (types.nullOr types.str);
        };
        "port" = mkOption {
          description = "Number or name of the port to access on the container. Number must be in the range 1 to 65535. Name must be an IANA_SVC_NAME.";
          type = (types.either types.int types.str);
        };
      };

      config = {
        "host" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecContainersLifecyclePreStop" = {

      options = {
        "exec" = mkOption {
          description = "Exec specifies a command to execute in the container.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecContainersLifecyclePreStopExec"));
        };
        "httpGet" = mkOption {
          description = "HTTPGet specifies an HTTP GET request to perform.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecContainersLifecyclePreStopHttpGet"));
        };
        "sleep" = mkOption {
          description = "Sleep represents a duration that the container should sleep.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecContainersLifecyclePreStopSleep"));
        };
        "tcpSocket" = mkOption {
          description = "Deprecated. TCPSocket is NOT supported as a LifecycleHandler and kept for backward compatibility. There is no validation of this field and lifecycle hooks will fail at runtime when it is specified.";
          type = (
            types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecContainersLifecyclePreStopTcpSocket")
          );
        };
      };

      config = {
        "exec" = mkOverride 1002 null;
        "httpGet" = mkOverride 1002 null;
        "sleep" = mkOverride 1002 null;
        "tcpSocket" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecContainersLifecyclePreStopExec" = {

      options = {
        "command" = mkOption {
          description = "Command is the command line to execute inside the container, the working directory for the command  is root ('/') in the container's filesystem. The command is simply exec'd, it is not run inside a shell, so traditional shell instructions ('|', etc) won't work. To use a shell, you need to explicitly call out to that shell. Exit status of 0 is treated as live/healthy and non-zero is unhealthy.";
          type = (types.nullOr (types.listOf types.str));
        };
      };

      config = {
        "command" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecContainersLifecyclePreStopHttpGet" = {

      options = {
        "host" = mkOption {
          description = "Host name to connect to, defaults to the pod IP. You probably want to set \"Host\" in httpHeaders instead.";
          type = (types.nullOr types.str);
        };
        "httpHeaders" = mkOption {
          description = "Custom headers to set in the request. HTTP allows repeated headers.";
          type = (
            types.nullOr (
              coerceAttrsOfSubmodulesToListByKey
                "kaniop.rs.v1beta1.KanidmSpecContainersLifecyclePreStopHttpGetHttpHeaders"
                "name"
                [ ]
            )
          );
          apply = attrsToList;
        };
        "path" = mkOption {
          description = "Path to access on the HTTP server.";
          type = (types.nullOr types.str);
        };
        "port" = mkOption {
          description = "Name or number of the port to access on the container. Number must be in the range 1 to 65535. Name must be an IANA_SVC_NAME.";
          type = (types.either types.int types.str);
        };
        "scheme" = mkOption {
          description = "Scheme to use for connecting to the host. Defaults to HTTP.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "host" = mkOverride 1002 null;
        "httpHeaders" = mkOverride 1002 null;
        "path" = mkOverride 1002 null;
        "scheme" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecContainersLifecyclePreStopHttpGetHttpHeaders" = {

      options = {
        "name" = mkOption {
          description = "The header field name. This will be canonicalized upon output, so case-variant names will be understood as the same header.";
          type = types.str;
        };
        "value" = mkOption {
          description = "The header field value";
          type = types.str;
        };
      };

      config = { };

    };
    "kaniop.rs.v1beta1.KanidmSpecContainersLifecyclePreStopSleep" = {

      options = {
        "seconds" = mkOption {
          description = "Seconds is the number of seconds to sleep.";
          type = types.int;
        };
      };

      config = { };

    };
    "kaniop.rs.v1beta1.KanidmSpecContainersLifecyclePreStopTcpSocket" = {

      options = {
        "host" = mkOption {
          description = "Optional: Host name to connect to, defaults to the pod IP.";
          type = (types.nullOr types.str);
        };
        "port" = mkOption {
          description = "Number or name of the port to access on the container. Number must be in the range 1 to 65535. Name must be an IANA_SVC_NAME.";
          type = (types.either types.int types.str);
        };
      };

      config = {
        "host" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecContainersLivenessProbe" = {

      options = {
        "exec" = mkOption {
          description = "Exec specifies a command to execute in the container.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecContainersLivenessProbeExec"));
        };
        "failureThreshold" = mkOption {
          description = "Minimum consecutive failures for the probe to be considered failed after having succeeded. Defaults to 3. Minimum value is 1.";
          type = (types.nullOr types.int);
        };
        "grpc" = mkOption {
          description = "GRPC specifies a GRPC HealthCheckRequest.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecContainersLivenessProbeGrpc"));
        };
        "httpGet" = mkOption {
          description = "HTTPGet specifies an HTTP GET request to perform.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecContainersLivenessProbeHttpGet"));
        };
        "initialDelaySeconds" = mkOption {
          description = "Number of seconds after the container has started before liveness probes are initiated. More info: https://kubernetes.io/docs/concepts/workloads/pods/pod-lifecycle#container-probes";
          type = (types.nullOr types.int);
        };
        "periodSeconds" = mkOption {
          description = "How often (in seconds) to perform the probe. Default to 10 seconds. Minimum value is 1.";
          type = (types.nullOr types.int);
        };
        "successThreshold" = mkOption {
          description = "Minimum consecutive successes for the probe to be considered successful after having failed. Defaults to 1. Must be 1 for liveness and startup. Minimum value is 1.";
          type = (types.nullOr types.int);
        };
        "tcpSocket" = mkOption {
          description = "TCPSocket specifies a connection to a TCP port.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecContainersLivenessProbeTcpSocket"));
        };
        "terminationGracePeriodSeconds" = mkOption {
          description = "Optional duration in seconds the pod needs to terminate gracefully upon probe failure. The grace period is the duration in seconds after the processes running in the pod are sent a termination signal and the time when the processes are forcibly halted with a kill signal. Set this value longer than the expected cleanup time for your process. If this value is nil, the pod's terminationGracePeriodSeconds will be used. Otherwise, this value overrides the value provided by the pod spec. Value must be non-negative integer. The value zero indicates stop immediately via the kill signal (no opportunity to shut down). This is a beta field and requires enabling ProbeTerminationGracePeriod feature gate. Minimum value is 1. spec.terminationGracePeriodSeconds is used if unset.";
          type = (types.nullOr types.int);
        };
        "timeoutSeconds" = mkOption {
          description = "Number of seconds after which the probe times out. Defaults to 1 second. Minimum value is 1. More info: https://kubernetes.io/docs/concepts/workloads/pods/pod-lifecycle#container-probes";
          type = (types.nullOr types.int);
        };
      };

      config = {
        "exec" = mkOverride 1002 null;
        "failureThreshold" = mkOverride 1002 null;
        "grpc" = mkOverride 1002 null;
        "httpGet" = mkOverride 1002 null;
        "initialDelaySeconds" = mkOverride 1002 null;
        "periodSeconds" = mkOverride 1002 null;
        "successThreshold" = mkOverride 1002 null;
        "tcpSocket" = mkOverride 1002 null;
        "terminationGracePeriodSeconds" = mkOverride 1002 null;
        "timeoutSeconds" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecContainersLivenessProbeExec" = {

      options = {
        "command" = mkOption {
          description = "Command is the command line to execute inside the container, the working directory for the command  is root ('/') in the container's filesystem. The command is simply exec'd, it is not run inside a shell, so traditional shell instructions ('|', etc) won't work. To use a shell, you need to explicitly call out to that shell. Exit status of 0 is treated as live/healthy and non-zero is unhealthy.";
          type = (types.nullOr (types.listOf types.str));
        };
      };

      config = {
        "command" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecContainersLivenessProbeGrpc" = {

      options = {
        "port" = mkOption {
          description = "Port number of the gRPC service. Number must be in the range 1 to 65535.";
          type = types.int;
        };
        "service" = mkOption {
          description = "Service is the name of the service to place in the gRPC HealthCheckRequest (see https://github.com/grpc/grpc/blob/master/doc/health-checking.md).\n\nIf this is not specified, the default behavior is defined by gRPC.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "service" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecContainersLivenessProbeHttpGet" = {

      options = {
        "host" = mkOption {
          description = "Host name to connect to, defaults to the pod IP. You probably want to set \"Host\" in httpHeaders instead.";
          type = (types.nullOr types.str);
        };
        "httpHeaders" = mkOption {
          description = "Custom headers to set in the request. HTTP allows repeated headers.";
          type = (
            types.nullOr (
              coerceAttrsOfSubmodulesToListByKey
                "kaniop.rs.v1beta1.KanidmSpecContainersLivenessProbeHttpGetHttpHeaders"
                "name"
                [ ]
            )
          );
          apply = attrsToList;
        };
        "path" = mkOption {
          description = "Path to access on the HTTP server.";
          type = (types.nullOr types.str);
        };
        "port" = mkOption {
          description = "Name or number of the port to access on the container. Number must be in the range 1 to 65535. Name must be an IANA_SVC_NAME.";
          type = (types.either types.int types.str);
        };
        "scheme" = mkOption {
          description = "Scheme to use for connecting to the host. Defaults to HTTP.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "host" = mkOverride 1002 null;
        "httpHeaders" = mkOverride 1002 null;
        "path" = mkOverride 1002 null;
        "scheme" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecContainersLivenessProbeHttpGetHttpHeaders" = {

      options = {
        "name" = mkOption {
          description = "The header field name. This will be canonicalized upon output, so case-variant names will be understood as the same header.";
          type = types.str;
        };
        "value" = mkOption {
          description = "The header field value";
          type = types.str;
        };
      };

      config = { };

    };
    "kaniop.rs.v1beta1.KanidmSpecContainersLivenessProbeTcpSocket" = {

      options = {
        "host" = mkOption {
          description = "Optional: Host name to connect to, defaults to the pod IP.";
          type = (types.nullOr types.str);
        };
        "port" = mkOption {
          description = "Number or name of the port to access on the container. Number must be in the range 1 to 65535. Name must be an IANA_SVC_NAME.";
          type = (types.either types.int types.str);
        };
      };

      config = {
        "host" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecContainersPorts" = {

      options = {
        "containerPort" = mkOption {
          description = "Number of port to expose on the pod's IP address. This must be a valid port number, 0 < x < 65536.";
          type = types.int;
        };
        "hostIP" = mkOption {
          description = "What host IP to bind the external port to.";
          type = (types.nullOr types.str);
        };
        "hostPort" = mkOption {
          description = "Number of port to expose on the host. If specified, this must be a valid port number, 0 < x < 65536. If HostNetwork is specified, this must match ContainerPort. Most containers do not need this.";
          type = (types.nullOr types.int);
        };
        "name" = mkOption {
          description = "If specified, this must be an IANA_SVC_NAME and unique within the pod. Each named port in a pod must have a unique name. Name for the port that can be referred to by services.";
          type = (types.nullOr types.str);
        };
        "protocol" = mkOption {
          description = "Protocol for port. Must be UDP, TCP, or SCTP. Defaults to \"TCP\".";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "hostIP" = mkOverride 1002 null;
        "hostPort" = mkOverride 1002 null;
        "name" = mkOverride 1002 null;
        "protocol" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecContainersReadinessProbe" = {

      options = {
        "exec" = mkOption {
          description = "Exec specifies a command to execute in the container.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecContainersReadinessProbeExec"));
        };
        "failureThreshold" = mkOption {
          description = "Minimum consecutive failures for the probe to be considered failed after having succeeded. Defaults to 3. Minimum value is 1.";
          type = (types.nullOr types.int);
        };
        "grpc" = mkOption {
          description = "GRPC specifies a GRPC HealthCheckRequest.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecContainersReadinessProbeGrpc"));
        };
        "httpGet" = mkOption {
          description = "HTTPGet specifies an HTTP GET request to perform.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecContainersReadinessProbeHttpGet"));
        };
        "initialDelaySeconds" = mkOption {
          description = "Number of seconds after the container has started before liveness probes are initiated. More info: https://kubernetes.io/docs/concepts/workloads/pods/pod-lifecycle#container-probes";
          type = (types.nullOr types.int);
        };
        "periodSeconds" = mkOption {
          description = "How often (in seconds) to perform the probe. Default to 10 seconds. Minimum value is 1.";
          type = (types.nullOr types.int);
        };
        "successThreshold" = mkOption {
          description = "Minimum consecutive successes for the probe to be considered successful after having failed. Defaults to 1. Must be 1 for liveness and startup. Minimum value is 1.";
          type = (types.nullOr types.int);
        };
        "tcpSocket" = mkOption {
          description = "TCPSocket specifies a connection to a TCP port.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecContainersReadinessProbeTcpSocket"));
        };
        "terminationGracePeriodSeconds" = mkOption {
          description = "Optional duration in seconds the pod needs to terminate gracefully upon probe failure. The grace period is the duration in seconds after the processes running in the pod are sent a termination signal and the time when the processes are forcibly halted with a kill signal. Set this value longer than the expected cleanup time for your process. If this value is nil, the pod's terminationGracePeriodSeconds will be used. Otherwise, this value overrides the value provided by the pod spec. Value must be non-negative integer. The value zero indicates stop immediately via the kill signal (no opportunity to shut down). This is a beta field and requires enabling ProbeTerminationGracePeriod feature gate. Minimum value is 1. spec.terminationGracePeriodSeconds is used if unset.";
          type = (types.nullOr types.int);
        };
        "timeoutSeconds" = mkOption {
          description = "Number of seconds after which the probe times out. Defaults to 1 second. Minimum value is 1. More info: https://kubernetes.io/docs/concepts/workloads/pods/pod-lifecycle#container-probes";
          type = (types.nullOr types.int);
        };
      };

      config = {
        "exec" = mkOverride 1002 null;
        "failureThreshold" = mkOverride 1002 null;
        "grpc" = mkOverride 1002 null;
        "httpGet" = mkOverride 1002 null;
        "initialDelaySeconds" = mkOverride 1002 null;
        "periodSeconds" = mkOverride 1002 null;
        "successThreshold" = mkOverride 1002 null;
        "tcpSocket" = mkOverride 1002 null;
        "terminationGracePeriodSeconds" = mkOverride 1002 null;
        "timeoutSeconds" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecContainersReadinessProbeExec" = {

      options = {
        "command" = mkOption {
          description = "Command is the command line to execute inside the container, the working directory for the command  is root ('/') in the container's filesystem. The command is simply exec'd, it is not run inside a shell, so traditional shell instructions ('|', etc) won't work. To use a shell, you need to explicitly call out to that shell. Exit status of 0 is treated as live/healthy and non-zero is unhealthy.";
          type = (types.nullOr (types.listOf types.str));
        };
      };

      config = {
        "command" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecContainersReadinessProbeGrpc" = {

      options = {
        "port" = mkOption {
          description = "Port number of the gRPC service. Number must be in the range 1 to 65535.";
          type = types.int;
        };
        "service" = mkOption {
          description = "Service is the name of the service to place in the gRPC HealthCheckRequest (see https://github.com/grpc/grpc/blob/master/doc/health-checking.md).\n\nIf this is not specified, the default behavior is defined by gRPC.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "service" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecContainersReadinessProbeHttpGet" = {

      options = {
        "host" = mkOption {
          description = "Host name to connect to, defaults to the pod IP. You probably want to set \"Host\" in httpHeaders instead.";
          type = (types.nullOr types.str);
        };
        "httpHeaders" = mkOption {
          description = "Custom headers to set in the request. HTTP allows repeated headers.";
          type = (
            types.nullOr (
              coerceAttrsOfSubmodulesToListByKey
                "kaniop.rs.v1beta1.KanidmSpecContainersReadinessProbeHttpGetHttpHeaders"
                "name"
                [ ]
            )
          );
          apply = attrsToList;
        };
        "path" = mkOption {
          description = "Path to access on the HTTP server.";
          type = (types.nullOr types.str);
        };
        "port" = mkOption {
          description = "Name or number of the port to access on the container. Number must be in the range 1 to 65535. Name must be an IANA_SVC_NAME.";
          type = (types.either types.int types.str);
        };
        "scheme" = mkOption {
          description = "Scheme to use for connecting to the host. Defaults to HTTP.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "host" = mkOverride 1002 null;
        "httpHeaders" = mkOverride 1002 null;
        "path" = mkOverride 1002 null;
        "scheme" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecContainersReadinessProbeHttpGetHttpHeaders" = {

      options = {
        "name" = mkOption {
          description = "The header field name. This will be canonicalized upon output, so case-variant names will be understood as the same header.";
          type = types.str;
        };
        "value" = mkOption {
          description = "The header field value";
          type = types.str;
        };
      };

      config = { };

    };
    "kaniop.rs.v1beta1.KanidmSpecContainersReadinessProbeTcpSocket" = {

      options = {
        "host" = mkOption {
          description = "Optional: Host name to connect to, defaults to the pod IP.";
          type = (types.nullOr types.str);
        };
        "port" = mkOption {
          description = "Number or name of the port to access on the container. Number must be in the range 1 to 65535. Name must be an IANA_SVC_NAME.";
          type = (types.either types.int types.str);
        };
      };

      config = {
        "host" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecContainersResizePolicy" = {

      options = {
        "resourceName" = mkOption {
          description = "Name of the resource to which this resource resize policy applies. Supported values: cpu, memory.";
          type = types.str;
        };
        "restartPolicy" = mkOption {
          description = "Restart policy to apply when specified resource is resized. If not specified, it defaults to NotRequired.";
          type = types.str;
        };
      };

      config = { };

    };
    "kaniop.rs.v1beta1.KanidmSpecContainersResources" = {

      options = {
        "claims" = mkOption {
          description = "Claims lists the names of resources, defined in spec.resourceClaims, that are used by this container.\n\nThis is an alpha field and requires enabling the DynamicResourceAllocation feature gate.\n\nThis field is immutable. It can only be set for containers.";
          type = (
            types.nullOr (
              coerceAttrsOfSubmodulesToListByKey "kaniop.rs.v1beta1.KanidmSpecContainersResourcesClaims" "name"
                [ ]
            )
          );
          apply = attrsToList;
        };
        "limits" = mkOption {
          description = "Limits describes the maximum amount of compute resources allowed. More info: https://kubernetes.io/docs/concepts/configuration/manage-resources-containers/";
          type = (types.nullOr (types.attrsOf (types.either types.int types.str)));
        };
        "requests" = mkOption {
          description = "Requests describes the minimum amount of compute resources required. If Requests is omitted for a container, it defaults to Limits if that is explicitly specified, otherwise to an implementation-defined value. Requests cannot exceed Limits. More info: https://kubernetes.io/docs/concepts/configuration/manage-resources-containers/";
          type = (types.nullOr (types.attrsOf (types.either types.int types.str)));
        };
      };

      config = {
        "claims" = mkOverride 1002 null;
        "limits" = mkOverride 1002 null;
        "requests" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecContainersResourcesClaims" = {

      options = {
        "name" = mkOption {
          description = "Name must match the name of one entry in pod.spec.resourceClaims of the Pod where this field is used. It makes that resource available inside a container.";
          type = types.str;
        };
        "request" = mkOption {
          description = "Request is the name chosen for a request in the referenced claim. If empty, everything from the claim is made available, otherwise only the result of this request.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "request" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecContainersSecurityContext" = {

      options = {
        "allowPrivilegeEscalation" = mkOption {
          description = "AllowPrivilegeEscalation controls whether a process can gain more privileges than its parent process. This bool directly controls if the no_new_privs flag will be set on the container process. AllowPrivilegeEscalation is true always when the container is: 1) run as Privileged 2) has CAP_SYS_ADMIN Note that this field cannot be set when spec.os.name is windows.";
          type = (types.nullOr types.bool);
        };
        "appArmorProfile" = mkOption {
          description = "appArmorProfile is the AppArmor options to use by this container. If set, this profile overrides the pod's appArmorProfile. Note that this field cannot be set when spec.os.name is windows.";
          type = (
            types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecContainersSecurityContextAppArmorProfile")
          );
        };
        "capabilities" = mkOption {
          description = "The capabilities to add/drop when running containers. Defaults to the default set of capabilities granted by the container runtime. Note that this field cannot be set when spec.os.name is windows.";
          type = (
            types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecContainersSecurityContextCapabilities")
          );
        };
        "privileged" = mkOption {
          description = "Run container in privileged mode. Processes in privileged containers are essentially equivalent to root on the host. Defaults to false. Note that this field cannot be set when spec.os.name is windows.";
          type = (types.nullOr types.bool);
        };
        "procMount" = mkOption {
          description = "procMount denotes the type of proc mount to use for the containers. The default value is Default which uses the container runtime defaults for readonly paths and masked paths. This requires the ProcMountType feature flag to be enabled. Note that this field cannot be set when spec.os.name is windows.";
          type = (types.nullOr types.str);
        };
        "readOnlyRootFilesystem" = mkOption {
          description = "Whether this container has a read-only root filesystem. Default is false. Note that this field cannot be set when spec.os.name is windows.";
          type = (types.nullOr types.bool);
        };
        "runAsGroup" = mkOption {
          description = "The GID to run the entrypoint of the container process. Uses runtime default if unset. May also be set in PodSecurityContext.  If set in both SecurityContext and PodSecurityContext, the value specified in SecurityContext takes precedence. Note that this field cannot be set when spec.os.name is windows.";
          type = (types.nullOr types.int);
        };
        "runAsNonRoot" = mkOption {
          description = "Indicates that the container must run as a non-root user. If true, the Kubelet will validate the image at runtime to ensure that it does not run as UID 0 (root) and fail to start the container if it does. If unset or false, no such validation will be performed. May also be set in PodSecurityContext.  If set in both SecurityContext and PodSecurityContext, the value specified in SecurityContext takes precedence.";
          type = (types.nullOr types.bool);
        };
        "runAsUser" = mkOption {
          description = "The UID to run the entrypoint of the container process. Defaults to user specified in image metadata if unspecified. May also be set in PodSecurityContext.  If set in both SecurityContext and PodSecurityContext, the value specified in SecurityContext takes precedence. Note that this field cannot be set when spec.os.name is windows.";
          type = (types.nullOr types.int);
        };
        "seLinuxOptions" = mkOption {
          description = "The SELinux context to be applied to the container. If unspecified, the container runtime will allocate a random SELinux context for each container.  May also be set in PodSecurityContext.  If set in both SecurityContext and PodSecurityContext, the value specified in SecurityContext takes precedence. Note that this field cannot be set when spec.os.name is windows.";
          type = (
            types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecContainersSecurityContextSeLinuxOptions")
          );
        };
        "seccompProfile" = mkOption {
          description = "The seccomp options to use by this container. If seccomp options are provided at both the pod & container level, the container options override the pod options. Note that this field cannot be set when spec.os.name is windows.";
          type = (
            types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecContainersSecurityContextSeccompProfile")
          );
        };
        "windowsOptions" = mkOption {
          description = "The Windows specific settings applied to all containers. If unspecified, the options from the PodSecurityContext will be used. If set in both SecurityContext and PodSecurityContext, the value specified in SecurityContext takes precedence. Note that this field cannot be set when spec.os.name is linux.";
          type = (
            types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecContainersSecurityContextWindowsOptions")
          );
        };
      };

      config = {
        "allowPrivilegeEscalation" = mkOverride 1002 null;
        "appArmorProfile" = mkOverride 1002 null;
        "capabilities" = mkOverride 1002 null;
        "privileged" = mkOverride 1002 null;
        "procMount" = mkOverride 1002 null;
        "readOnlyRootFilesystem" = mkOverride 1002 null;
        "runAsGroup" = mkOverride 1002 null;
        "runAsNonRoot" = mkOverride 1002 null;
        "runAsUser" = mkOverride 1002 null;
        "seLinuxOptions" = mkOverride 1002 null;
        "seccompProfile" = mkOverride 1002 null;
        "windowsOptions" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecContainersSecurityContextAppArmorProfile" = {

      options = {
        "localhostProfile" = mkOption {
          description = "localhostProfile indicates a profile loaded on the node that should be used. The profile must be preconfigured on the node to work. Must match the loaded name of the profile. Must be set if and only if type is \"Localhost\".";
          type = (types.nullOr types.str);
        };
        "type" = mkOption {
          description = "type indicates which kind of AppArmor profile will be applied. Valid options are:\n  Localhost - a profile pre-loaded on the node.\n  RuntimeDefault - the container runtime's default profile.\n  Unconfined - no AppArmor enforcement.";
          type = types.str;
        };
      };

      config = {
        "localhostProfile" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecContainersSecurityContextCapabilities" = {

      options = {
        "add" = mkOption {
          description = "Added capabilities";
          type = (types.nullOr (types.listOf types.str));
        };
        "drop" = mkOption {
          description = "Removed capabilities";
          type = (types.nullOr (types.listOf types.str));
        };
      };

      config = {
        "add" = mkOverride 1002 null;
        "drop" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecContainersSecurityContextSeLinuxOptions" = {

      options = {
        "level" = mkOption {
          description = "Level is SELinux level label that applies to the container.";
          type = (types.nullOr types.str);
        };
        "role" = mkOption {
          description = "Role is a SELinux role label that applies to the container.";
          type = (types.nullOr types.str);
        };
        "type" = mkOption {
          description = "Type is a SELinux type label that applies to the container.";
          type = (types.nullOr types.str);
        };
        "user" = mkOption {
          description = "User is a SELinux user label that applies to the container.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "level" = mkOverride 1002 null;
        "role" = mkOverride 1002 null;
        "type" = mkOverride 1002 null;
        "user" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecContainersSecurityContextSeccompProfile" = {

      options = {
        "localhostProfile" = mkOption {
          description = "localhostProfile indicates a profile defined in a file on the node should be used. The profile must be preconfigured on the node to work. Must be a descending path, relative to the kubelet's configured seccomp profile location. Must be set if type is \"Localhost\". Must NOT be set for any other type.";
          type = (types.nullOr types.str);
        };
        "type" = mkOption {
          description = "type indicates which kind of seccomp profile will be applied. Valid options are:\n\nLocalhost - a profile defined in a file on the node should be used. RuntimeDefault - the container runtime default profile should be used. Unconfined - no profile should be applied.";
          type = types.str;
        };
      };

      config = {
        "localhostProfile" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecContainersSecurityContextWindowsOptions" = {

      options = {
        "gmsaCredentialSpec" = mkOption {
          description = "GMSACredentialSpec is where the GMSA admission webhook (https://github.com/kubernetes-sigs/windows-gmsa) inlines the contents of the GMSA credential spec named by the GMSACredentialSpecName field.";
          type = (types.nullOr types.str);
        };
        "gmsaCredentialSpecName" = mkOption {
          description = "GMSACredentialSpecName is the name of the GMSA credential spec to use.";
          type = (types.nullOr types.str);
        };
        "hostProcess" = mkOption {
          description = "HostProcess determines if a container should be run as a 'Host Process' container. All of a Pod's containers must have the same effective HostProcess value (it is not allowed to have a mix of HostProcess containers and non-HostProcess containers). In addition, if HostProcess is true then HostNetwork must also be set to true.";
          type = (types.nullOr types.bool);
        };
        "runAsUserName" = mkOption {
          description = "The UserName in Windows to run the entrypoint of the container process. Defaults to the user specified in image metadata if unspecified. May also be set in PodSecurityContext. If set in both SecurityContext and PodSecurityContext, the value specified in SecurityContext takes precedence.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "gmsaCredentialSpec" = mkOverride 1002 null;
        "gmsaCredentialSpecName" = mkOverride 1002 null;
        "hostProcess" = mkOverride 1002 null;
        "runAsUserName" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecContainersStartupProbe" = {

      options = {
        "exec" = mkOption {
          description = "Exec specifies a command to execute in the container.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecContainersStartupProbeExec"));
        };
        "failureThreshold" = mkOption {
          description = "Minimum consecutive failures for the probe to be considered failed after having succeeded. Defaults to 3. Minimum value is 1.";
          type = (types.nullOr types.int);
        };
        "grpc" = mkOption {
          description = "GRPC specifies a GRPC HealthCheckRequest.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecContainersStartupProbeGrpc"));
        };
        "httpGet" = mkOption {
          description = "HTTPGet specifies an HTTP GET request to perform.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecContainersStartupProbeHttpGet"));
        };
        "initialDelaySeconds" = mkOption {
          description = "Number of seconds after the container has started before liveness probes are initiated. More info: https://kubernetes.io/docs/concepts/workloads/pods/pod-lifecycle#container-probes";
          type = (types.nullOr types.int);
        };
        "periodSeconds" = mkOption {
          description = "How often (in seconds) to perform the probe. Default to 10 seconds. Minimum value is 1.";
          type = (types.nullOr types.int);
        };
        "successThreshold" = mkOption {
          description = "Minimum consecutive successes for the probe to be considered successful after having failed. Defaults to 1. Must be 1 for liveness and startup. Minimum value is 1.";
          type = (types.nullOr types.int);
        };
        "tcpSocket" = mkOption {
          description = "TCPSocket specifies a connection to a TCP port.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecContainersStartupProbeTcpSocket"));
        };
        "terminationGracePeriodSeconds" = mkOption {
          description = "Optional duration in seconds the pod needs to terminate gracefully upon probe failure. The grace period is the duration in seconds after the processes running in the pod are sent a termination signal and the time when the processes are forcibly halted with a kill signal. Set this value longer than the expected cleanup time for your process. If this value is nil, the pod's terminationGracePeriodSeconds will be used. Otherwise, this value overrides the value provided by the pod spec. Value must be non-negative integer. The value zero indicates stop immediately via the kill signal (no opportunity to shut down). This is a beta field and requires enabling ProbeTerminationGracePeriod feature gate. Minimum value is 1. spec.terminationGracePeriodSeconds is used if unset.";
          type = (types.nullOr types.int);
        };
        "timeoutSeconds" = mkOption {
          description = "Number of seconds after which the probe times out. Defaults to 1 second. Minimum value is 1. More info: https://kubernetes.io/docs/concepts/workloads/pods/pod-lifecycle#container-probes";
          type = (types.nullOr types.int);
        };
      };

      config = {
        "exec" = mkOverride 1002 null;
        "failureThreshold" = mkOverride 1002 null;
        "grpc" = mkOverride 1002 null;
        "httpGet" = mkOverride 1002 null;
        "initialDelaySeconds" = mkOverride 1002 null;
        "periodSeconds" = mkOverride 1002 null;
        "successThreshold" = mkOverride 1002 null;
        "tcpSocket" = mkOverride 1002 null;
        "terminationGracePeriodSeconds" = mkOverride 1002 null;
        "timeoutSeconds" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecContainersStartupProbeExec" = {

      options = {
        "command" = mkOption {
          description = "Command is the command line to execute inside the container, the working directory for the command  is root ('/') in the container's filesystem. The command is simply exec'd, it is not run inside a shell, so traditional shell instructions ('|', etc) won't work. To use a shell, you need to explicitly call out to that shell. Exit status of 0 is treated as live/healthy and non-zero is unhealthy.";
          type = (types.nullOr (types.listOf types.str));
        };
      };

      config = {
        "command" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecContainersStartupProbeGrpc" = {

      options = {
        "port" = mkOption {
          description = "Port number of the gRPC service. Number must be in the range 1 to 65535.";
          type = types.int;
        };
        "service" = mkOption {
          description = "Service is the name of the service to place in the gRPC HealthCheckRequest (see https://github.com/grpc/grpc/blob/master/doc/health-checking.md).\n\nIf this is not specified, the default behavior is defined by gRPC.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "service" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecContainersStartupProbeHttpGet" = {

      options = {
        "host" = mkOption {
          description = "Host name to connect to, defaults to the pod IP. You probably want to set \"Host\" in httpHeaders instead.";
          type = (types.nullOr types.str);
        };
        "httpHeaders" = mkOption {
          description = "Custom headers to set in the request. HTTP allows repeated headers.";
          type = (
            types.nullOr (
              coerceAttrsOfSubmodulesToListByKey
                "kaniop.rs.v1beta1.KanidmSpecContainersStartupProbeHttpGetHttpHeaders"
                "name"
                [ ]
            )
          );
          apply = attrsToList;
        };
        "path" = mkOption {
          description = "Path to access on the HTTP server.";
          type = (types.nullOr types.str);
        };
        "port" = mkOption {
          description = "Name or number of the port to access on the container. Number must be in the range 1 to 65535. Name must be an IANA_SVC_NAME.";
          type = (types.either types.int types.str);
        };
        "scheme" = mkOption {
          description = "Scheme to use for connecting to the host. Defaults to HTTP.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "host" = mkOverride 1002 null;
        "httpHeaders" = mkOverride 1002 null;
        "path" = mkOverride 1002 null;
        "scheme" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecContainersStartupProbeHttpGetHttpHeaders" = {

      options = {
        "name" = mkOption {
          description = "The header field name. This will be canonicalized upon output, so case-variant names will be understood as the same header.";
          type = types.str;
        };
        "value" = mkOption {
          description = "The header field value";
          type = types.str;
        };
      };

      config = { };

    };
    "kaniop.rs.v1beta1.KanidmSpecContainersStartupProbeTcpSocket" = {

      options = {
        "host" = mkOption {
          description = "Optional: Host name to connect to, defaults to the pod IP.";
          type = (types.nullOr types.str);
        };
        "port" = mkOption {
          description = "Number or name of the port to access on the container. Number must be in the range 1 to 65535. Name must be an IANA_SVC_NAME.";
          type = (types.either types.int types.str);
        };
      };

      config = {
        "host" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecContainersVolumeDevices" = {

      options = {
        "devicePath" = mkOption {
          description = "devicePath is the path inside of the container that the device will be mapped to.";
          type = types.str;
        };
        "name" = mkOption {
          description = "name must match the name of a persistentVolumeClaim in the pod";
          type = types.str;
        };
      };

      config = { };

    };
    "kaniop.rs.v1beta1.KanidmSpecContainersVolumeMounts" = {

      options = {
        "mountPath" = mkOption {
          description = "Path within the container at which the volume should be mounted.  Must not contain ':'.";
          type = types.str;
        };
        "mountPropagation" = mkOption {
          description = "mountPropagation determines how mounts are propagated from the host to container and the other way around. When not set, MountPropagationNone is used. This field is beta in 1.10. When RecursiveReadOnly is set to IfPossible or to Enabled, MountPropagation must be None or unspecified (which defaults to None).";
          type = (types.nullOr types.str);
        };
        "name" = mkOption {
          description = "This must match the Name of a Volume.";
          type = types.str;
        };
        "readOnly" = mkOption {
          description = "Mounted read-only if true, read-write otherwise (false or unspecified). Defaults to false.";
          type = (types.nullOr types.bool);
        };
        "recursiveReadOnly" = mkOption {
          description = "RecursiveReadOnly specifies whether read-only mounts should be handled recursively.\n\nIf ReadOnly is false, this field has no meaning and must be unspecified.\n\nIf ReadOnly is true, and this field is set to Disabled, the mount is not made recursively read-only.  If this field is set to IfPossible, the mount is made recursively read-only, if it is supported by the container runtime.  If this field is set to Enabled, the mount is made recursively read-only if it is supported by the container runtime, otherwise the pod will not be started and an error will be generated to indicate the reason.\n\nIf this field is set to IfPossible or Enabled, MountPropagation must be set to None (or be unspecified, which defaults to None).\n\nIf this field is not specified, it is treated as an equivalent of Disabled.";
          type = (types.nullOr types.str);
        };
        "subPath" = mkOption {
          description = "Path within the volume from which the container's volume should be mounted. Defaults to \"\" (volume's root).";
          type = (types.nullOr types.str);
        };
        "subPathExpr" = mkOption {
          description = "Expanded path within the volume from which the container's volume should be mounted. Behaves similarly to SubPath but environment variable references $(VAR_NAME) are expanded using the container's environment. Defaults to \"\" (volume's root). SubPathExpr and SubPath are mutually exclusive.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "mountPropagation" = mkOverride 1002 null;
        "readOnly" = mkOverride 1002 null;
        "recursiveReadOnly" = mkOverride 1002 null;
        "subPath" = mkOverride 1002 null;
        "subPathExpr" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecDnsConfig" = {

      options = {
        "nameservers" = mkOption {
          description = "A list of DNS name server IP addresses. This will be appended to the base nameservers generated from DNSPolicy. Duplicated nameservers will be removed.";
          type = (types.nullOr (types.listOf types.str));
        };
        "options" = mkOption {
          description = "A list of DNS resolver options. This will be merged with the base options generated from DNSPolicy. Duplicated entries will be removed. Resolution options given in Options will override those that appear in the base DNSPolicy.";
          type = (
            types.nullOr (
              coerceAttrsOfSubmodulesToListByKey "kaniop.rs.v1beta1.KanidmSpecDnsConfigOptions" "name" [ ]
            )
          );
          apply = attrsToList;
        };
        "searches" = mkOption {
          description = "A list of DNS search domains for host-name lookup. This will be appended to the base search paths generated from DNSPolicy. Duplicated search paths will be removed.";
          type = (types.nullOr (types.listOf types.str));
        };
      };

      config = {
        "nameservers" = mkOverride 1002 null;
        "options" = mkOverride 1002 null;
        "searches" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecDnsConfigOptions" = {

      options = {
        "name" = mkOption {
          description = "Name is this DNS resolver option's name. Required.";
          type = (types.nullOr types.str);
        };
        "value" = mkOption {
          description = "Value is this DNS resolver option's value.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "name" = mkOverride 1002 null;
        "value" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecDomainAppearance" = {

      options = {
        "displayName" = mkOption {
          description = "Display name shown when logged in. Defaults to \"Kanidm <hostname>\" if not specified.";
          type = (types.nullOr types.str);
        };
        "image" = mkOption {
          description = "Optional site image (logo) for the signin page.\nUses same pattern as OAuth2 client images.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecDomainAppearanceImage"));
        };
      };

      config = {
        "displayName" = mkOverride 1002 null;
        "image" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecDomainAppearanceImage" = {

      options = {
        "url" = mkOption {
          description = "URL to fetch the image from (HTTP/HTTPS only).\nThe operator will periodically check this URL for changes using HEAD requests\nand re-download the image when changes are detected.";
          type = types.str;
        };
      };

      config = { };

    };
    "kaniop.rs.v1beta1.KanidmSpecEnv" = {

      options = {
        "name" = mkOption {
          description = "Name of the environment variable. Must be a C_IDENTIFIER.";
          type = types.str;
        };
        "value" = mkOption {
          description = "Variable references $(VAR_NAME) are expanded using the previously defined environment variables in the container and any service environment variables. If a variable cannot be resolved, the reference in the input string will be unchanged. Double $$ are reduced to a single $, which allows for escaping the $(VAR_NAME) syntax: i.e. \"$$(VAR_NAME)\" will produce the string literal \"$(VAR_NAME)\". Escaped references will never be expanded, regardless of whether the variable exists or not. Defaults to \"\".";
          type = (types.nullOr types.str);
        };
        "valueFrom" = mkOption {
          description = "Source for the environment variable's value. Cannot be used if value is not empty.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecEnvValueFrom"));
        };
      };

      config = {
        "value" = mkOverride 1002 null;
        "valueFrom" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecEnvValueFrom" = {

      options = {
        "configMapKeyRef" = mkOption {
          description = "Selects a key of a ConfigMap.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecEnvValueFromConfigMapKeyRef"));
        };
        "fieldRef" = mkOption {
          description = "Selects a field of the pod: supports metadata.name, metadata.namespace, `metadata.labels['<KEY>']`, `metadata.annotations['<KEY>']`, spec.nodeName, spec.serviceAccountName, status.hostIP, status.podIP, status.podIPs.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecEnvValueFromFieldRef"));
        };
        "resourceFieldRef" = mkOption {
          description = "Selects a resource of the container: only resources limits and requests (limits.cpu, limits.memory, limits.ephemeral-storage, requests.cpu, requests.memory and requests.ephemeral-storage) are currently supported.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecEnvValueFromResourceFieldRef"));
        };
        "secretKeyRef" = mkOption {
          description = "Selects a key of a secret in the pod's namespace";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecEnvValueFromSecretKeyRef"));
        };
      };

      config = {
        "configMapKeyRef" = mkOverride 1002 null;
        "fieldRef" = mkOverride 1002 null;
        "resourceFieldRef" = mkOverride 1002 null;
        "secretKeyRef" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecEnvValueFromConfigMapKeyRef" = {

      options = {
        "key" = mkOption {
          description = "The key to select.";
          type = types.str;
        };
        "name" = mkOption {
          description = "Name of the referent. This field is effectively required, but due to backwards compatibility is allowed to be empty. Instances of this type with an empty value here are almost certainly wrong. More info: https://kubernetes.io/docs/concepts/overview/working-with-objects/names/#names";
          type = types.str;
        };
        "optional" = mkOption {
          description = "Specify whether the ConfigMap or its key must be defined";
          type = (types.nullOr types.bool);
        };
      };

      config = {
        "optional" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecEnvValueFromFieldRef" = {

      options = {
        "apiVersion" = mkOption {
          description = "Version of the schema the FieldPath is written in terms of, defaults to \"v1\".";
          type = (types.nullOr types.str);
        };
        "fieldPath" = mkOption {
          description = "Path of the field to select in the specified API version.";
          type = types.str;
        };
      };

      config = {
        "apiVersion" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecEnvValueFromResourceFieldRef" = {

      options = {
        "containerName" = mkOption {
          description = "Container name: required for volumes, optional for env vars";
          type = (types.nullOr types.str);
        };
        "divisor" = mkOption {
          description = "Specifies the output format of the exposed resources, defaults to \"1\"";
          type = (types.nullOr (types.either types.int types.str));
        };
        "resource" = mkOption {
          description = "Required: resource to select";
          type = types.str;
        };
      };

      config = {
        "containerName" = mkOverride 1002 null;
        "divisor" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecEnvValueFromSecretKeyRef" = {

      options = {
        "key" = mkOption {
          description = "The key of the secret to select from.  Must be a valid secret key.";
          type = types.str;
        };
        "name" = mkOption {
          description = "Name of the referent. This field is effectively required, but due to backwards compatibility is allowed to be empty. Instances of this type with an empty value here are almost certainly wrong. More info: https://kubernetes.io/docs/concepts/overview/working-with-objects/names/#names";
          type = types.str;
        };
        "optional" = mkOption {
          description = "Specify whether the Secret or its key must be defined";
          type = (types.nullOr types.bool);
        };
      };

      config = {
        "optional" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecExternalReplicationNodes" = {

      options = {
        "automaticRefresh" = mkOption {
          description = "Select external replication node as the primary node. This means that if database conflicts\noccur the content of the primary will take precedence over the rest of the nodes.\nNote: just one external replication node or replication group can be selected as primary.\nDefaults to false.";
          type = (types.nullOr types.bool);
        };
        "certificate" = mkOption {
          description = "Defines the secret that contains the identity certificate of the external replication node.";
          type = (submoduleOf "kaniop.rs.v1beta1.KanidmSpecExternalReplicationNodesCertificate");
        };
        "hostname" = mkOption {
          description = "The hostname of the external replication node.";
          type = types.str;
        };
        "name" = mkOption {
          description = "Name of the external replication node. This just have internal use.";
          type = types.str;
        };
        "port" = mkOption {
          description = "The replication port of the external replication node.";
          type = types.int;
        };
        "type" = mkOption {
          description = "Defines the type of replication to use. Defaults to MutualPull.";
          type = (
            types.nullOr (
              types.enum [
                "mutual-pull"
                "allow-pull"
                "pull"
              ]
            )
          );
        };
      };

      config = {
        "automaticRefresh" = mkOverride 1002 null;
        "type" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecExternalReplicationNodesCertificate" = {

      options = {
        "key" = mkOption {
          description = "The key of the secret to select from.  Must be a valid secret key.";
          type = types.str;
        };
        "name" = mkOption {
          description = "Name of the referent. This field is effectively required, but due to backwards compatibility is allowed to be empty. Instances of this type with an empty value here are almost certainly wrong. More info: https://kubernetes.io/docs/concepts/overview/working-with-objects/names/#names";
          type = types.str;
        };
        "optional" = mkOption {
          description = "Specify whether the Secret or its key must be defined";
          type = (types.nullOr types.bool);
        };
      };

      config = {
        "optional" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecGateway" = {

      options = {
        "annotations" = mkOption {
          description = "Annotations is an unstructured key value map stored with a resource that may be set by\nexternal tools to store and retrieve arbitrary metadata.\nMore info: https://kubernetes.io/docs/concepts/overview/working-with-objects/annotations";
          type = (types.nullOr (types.attrsOf types.str));
        };
        "backendTlsPolicy" = mkOption {
          description = "BackendTLSPolicy configuration for TLS validation between the Gateway and Kanidm backend service.\nWhen specified, creates a BackendTLSPolicy resource to validate TLS connections from the Gateway\nto the Kanidm service (port 8443). This is required when using TLS between Gateway and backend.\nWhen unspecified, no BackendTLSPolicy is created.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecGatewayBackendTlsPolicy"));
        };
        "hostnames" = mkOption {
          description = "Hostnames defines a set of hostnames that should match against the HTTP Host\nheader to select a HTTPRoute used to process the request.\nWhen unspecified, defaults to the Kanidm domain (spec.domain).";
          type = (types.nullOr (types.listOf types.str));
        };
        "parentRefs" = mkOption {
          description = "ParentRefs references the Gateway(s) that this HTTPRoute should be attached to.\nEach ParentRef must reference a Gateway in the same namespace as the HTTPRoute.";
          type = (
            coerceAttrsOfSubmodulesToListByKey "kaniop.rs.v1beta1.KanidmSpecGatewayParentRefs" "name" [ ]
          );
          apply = attrsToList;
        };
        "rules" = mkOption {
          description = "Rules defines a list of HTTPRoute rules.\nEach rule consists of conditions for matching an HTTP request,\nfilters for processing it, and backend references for forwarding the request.\nWhen unspecified, a default rule is created that routes all traffic to the Kanidm service.\nThis field allows customization of routing behavior, including session persistence,\ntimeouts, filters, and advanced matching conditions.\nNote: The sessionPersistence field in rules is experimental and requires\nGateway API experimental channel support from the implementation.";
          type = (
            types.nullOr (
              coerceAttrsOfSubmodulesToListByKey "kaniop.rs.v1beta1.KanidmSpecGatewayRules" "name" [ ]
            )
          );
          apply = attrsToList;
        };
      };

      config = {
        "annotations" = mkOverride 1002 null;
        "backendTlsPolicy" = mkOverride 1002 null;
        "hostnames" = mkOverride 1002 null;
        "rules" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecGatewayBackendTlsPolicy" = {

      options = {
        "annotations" = mkOption {
          description = "Annotations is an unstructured key value map stored with a resource that may be set by\nexternal tools to store and retrieve arbitrary metadata.\nMore info: https://kubernetes.io/docs/concepts/overview/working-with-objects/annotations";
          type = (types.nullOr (types.attrsOf types.str));
        };
        "validation" = mkOption {
          description = "Validation contains backend TLS validation configuration.";
          type = (submoduleOf "kaniop.rs.v1beta1.KanidmSpecGatewayBackendTlsPolicyValidation");
        };
      };

      config = {
        "annotations" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecGatewayBackendTlsPolicyValidation" = {

      options = {
        "caCertificateRefs" = mkOption {
          description = "CACertificateRefs references CA certificates for validation.\nWhen specified, these certificates are used to validate the backend TLS connection.\nUseful for private/internal certificates not in the system trust store.";
          type = (
            types.nullOr (
              coerceAttrsOfSubmodulesToListByKey
                "kaniop.rs.v1beta1.KanidmSpecGatewayBackendTlsPolicyValidationCaCertificateRefs"
                "name"
                [ ]
            )
          );
          apply = attrsToList;
        };
        "hostname" = mkOption {
          description = "Hostname is the hostname used for TLS validation.\nWhen unspecified, defaults to the Kanidm domain (spec.domain).";
          type = (types.nullOr types.str);
        };
        "wellKnownCaCertificates" = mkOption {
          description = "WellKnownCACertificates specifies the type of CA certificates to use for validation.\nWhen specified as \"System\", uses the system's trusted CA certificates.\nThis is the most common option for public certificates (e.g., Let's Encrypt).";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "caCertificateRefs" = mkOverride 1002 null;
        "hostname" = mkOverride 1002 null;
        "wellKnownCaCertificates" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecGatewayBackendTlsPolicyValidationCaCertificateRefs" = {

      options = {
        "group" = mkOption {
          description = "Group is the group of the referent.\nWhen unspecified, defaults to \"\" (core API group).";
          type = (types.nullOr types.str);
        };
        "kind" = mkOption {
          description = "Kind is the kind of the referent.\nWhen unspecified, defaults to \"Secret\".";
          type = (types.nullOr types.str);
        };
        "name" = mkOption {
          description = "Name of the referent (the Secret containing the CA certificate).";
          type = types.str;
        };
      };

      config = {
        "group" = mkOverride 1002 null;
        "kind" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecGatewayParentRefs" = {

      options = {
        "group" = mkOption {
          description = "Group is the group of the referent.\nWhen unspecified, defaults to \"gateway.networking.k8s.io\".";
          type = (types.nullOr types.str);
        };
        "kind" = mkOption {
          description = "Kind is the kind of the referent.\nWhen unspecified, defaults to \"Gateway\".";
          type = (types.nullOr types.str);
        };
        "name" = mkOption {
          description = "Name of the referent.";
          type = types.str;
        };
        "namespace" = mkOption {
          description = "Namespace of the referent. When unspecified, this refers to the local namespace.";
          type = (types.nullOr types.str);
        };
        "port" = mkOption {
          description = "Port is the network port this Route targets.";
          type = (types.nullOr (types.withMinimum 0.000000 types.int));
        };
        "sectionName" = mkOption {
          description = "SectionName is the name of a section within the target resource.\nWhen specified, this must refer to a named section within the target resource,\nsuch as a specific listener on a Gateway.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "group" = mkOverride 1002 null;
        "kind" = mkOverride 1002 null;
        "namespace" = mkOverride 1002 null;
        "port" = mkOverride 1002 null;
        "sectionName" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecGatewayRules" = {

      options = {
        "backendRefs" = mkOption {
          description = "BackendRefs defines the backend(s) where matching requests should be\nsent.\n\nFailure behavior here depends on how many BackendRefs are specified and\nhow many are invalid.\n\nIf *all* entries in BackendRefs are invalid, and there are also no filters\nspecified in this route rule, *all* traffic which matches this rule MUST\nreceive a 500 status code.\n\nSee the HTTPBackendRef definition for the rules about what makes a single\nHTTPBackendRef invalid.\n\nWhen a HTTPBackendRef is invalid, 500 status codes MUST be returned for\nrequests that would have otherwise been routed to an invalid backend. If\nmultiple backends are specified, and some are invalid, the proportion of\nrequests that would otherwise have been routed to an invalid backend\nMUST receive a 500 status code.\n\nFor example, if two backends are specified with equal weights, and one is\ninvalid, 50 percent of traffic must receive a 500. Implementations may\nchoose how that 50 percent is determined.\n\nWhen a HTTPBackendRef refers to a Service that has no ready endpoints,\nimplementations SHOULD return a 503 for requests to that backend instead.\nIf an implementation chooses to do this, all of the above rules for 500 responses\nMUST also apply for responses that return a 503.\n\nSupport: Core for Kubernetes Service\n\nSupport: Extended for Kubernetes ServiceImport\n\nSupport: Implementation-specific for any other resource\n\nSupport for weight: Core";
          type = (
            types.nullOr (
              coerceAttrsOfSubmodulesToListByKey "kaniop.rs.v1beta1.KanidmSpecGatewayRulesBackendRefs" "name" [ ]
            )
          );
          apply = attrsToList;
        };
        "filters" = mkOption {
          description = "Filters define the filters that are applied to requests that match\nthis rule.\n\nWherever possible, implementations SHOULD implement filters in the order\nthey are specified.\n\nImplementations MAY choose to implement this ordering strictly, rejecting\nany combination or order of filters that cannot be supported. If implementations\nchoose a strict interpretation of filter ordering, they MUST clearly document\nthat behavior.\n\nTo reject an invalid combination or order of filters, implementations SHOULD\nconsider the Route Rules with this configuration invalid. If all Route Rules\nin a Route are invalid, the entire Route would be considered invalid. If only\na portion of Route Rules are invalid, implementations MUST set the\n\"PartiallyInvalid\" condition for the Route.\n\nConformance-levels at this level are defined based on the type of filter:\n\n- ALL core filters MUST be supported by all implementations.\n- Implementers are encouraged to support extended filters.\n- Implementation-specific custom filters have no API guarantees across\n  implementations.\n\nSpecifying the same filter multiple times is not supported unless explicitly\nindicated in the filter.\n\nAll filters are expected to be compatible with each other except for the\nURLRewrite and RequestRedirect filters, which may not be combined. If an\nimplementation cannot support other combinations of filters, they must clearly\ndocument that limitation. In cases where incompatible or unsupported\nfilters are specified and cause the `Accepted` condition to be set to status\n`False`, implementations may use the `IncompatibleFilters` reason to specify\nthis configuration error.\n\nSupport: Core";
          type = (
            types.nullOr (types.listOf (submoduleOf "kaniop.rs.v1beta1.KanidmSpecGatewayRulesFilters"))
          );
        };
        "matches" = mkOption {
          description = "Matches define conditions used for matching the rule against incoming\nHTTP requests. Each match is independent, i.e. this rule will be matched\nif **any** one of the matches is satisfied.\n\nFor example, take the following matches configuration:\n\n```text\nmatches:\n- path:\n    value: \"/foo\"\n  headers:\n  - name: \"version\"\n    value: \"v2\"\n- path:\n    value: \"/v2/foo\"\n```\n\nFor a request to match against this rule, a request must satisfy\nEITHER of the two conditions:\n\n- path prefixed with `/foo` AND contains the header `version: v2`\n- path prefix of `/v2/foo`\n\nSee the documentation for HTTPRouteMatch on how to specify multiple\nmatch conditions that should be ANDed together.\n\nIf no matches are specified, the default is a prefix\npath match on \"/\", which has the effect of matching every\nHTTP request.\n\nProxy or Load Balancer routing configuration generated from HTTPRoutes\nMUST prioritize matches based on the following criteria, continuing on\nties. Across all rules specified on applicable Routes, precedence must be\ngiven to the match having:\n\n* \"Exact\" path match.\n* \"Prefix\" path match with largest number of characters.\n* Method match.\n* Largest number of header matches.\n* Largest number of query param matches.\n\nNote: The precedence of RegularExpression path matches are implementation-specific.\n\nIf ties still exist across multiple Routes, matching precedence MUST be\ndetermined in order of the following criteria, continuing on ties:\n\n* The oldest Route based on creation timestamp.\n* The Route appearing first in alphabetical order by\n  \"{namespace}/{name}\".\n\nIf ties still exist within an HTTPRoute, matching precedence MUST be granted\nto the FIRST matching rule (in list order) with a match meeting the above\ncriteria.\n\nWhen no rules matching a request have been successfully attached to the\nparent a request is coming from, a HTTP 404 status code MUST be returned.";
          type = (
            types.nullOr (types.listOf (submoduleOf "kaniop.rs.v1beta1.KanidmSpecGatewayRulesMatches"))
          );
        };
        "name" = mkOption {
          description = "Name is the name of the route rule. This name MUST be unique within a Route if it is set.\n\nSupport: Extended";
          type = (types.nullOr types.str);
        };
        "timeouts" = mkOption {
          description = "Timeouts defines the timeouts that can be configured for an HTTP request.\n\nSupport: Extended";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecGatewayRulesTimeouts"));
        };
      };

      config = {
        "backendRefs" = mkOverride 1002 null;
        "filters" = mkOverride 1002 null;
        "matches" = mkOverride 1002 null;
        "name" = mkOverride 1002 null;
        "timeouts" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecGatewayRulesBackendRefs" = {

      options = {
        "filters" = mkOption {
          description = "Filters defined at this level should be executed if and only if the\nrequest is being forwarded to the backend defined here.\n\nSupport: Implementation-specific (For broader support of filters, use the\nFilters field in HTTPRouteRule.)";
          type = (
            types.nullOr (
              types.listOf (submoduleOf "kaniop.rs.v1beta1.KanidmSpecGatewayRulesBackendRefsFilters")
            )
          );
        };
        "group" = mkOption {
          description = "Group is the group of the referent. For example, \"gateway.networking.k8s.io\".\nWhen unspecified or empty string, core API group is inferred.";
          type = (types.nullOr types.str);
        };
        "kind" = mkOption {
          description = "Kind is the Kubernetes resource kind of the referent. For example\n\"Service\".\n\nDefaults to \"Service\" when not specified.\n\nExternalName services can refer to CNAME DNS records that may live\noutside of the cluster and as such are difficult to reason about in\nterms of conformance. They also may not be safe to forward to (see\nCVE-2021-25740 for more information). Implementations SHOULD NOT\nsupport ExternalName Services.\n\nSupport: Core (Services with a type other than ExternalName)\n\nSupport: Implementation-specific (Services with type ExternalName)";
          type = (types.nullOr types.str);
        };
        "name" = mkOption {
          description = "Name is the name of the referent.";
          type = types.str;
        };
        "namespace" = mkOption {
          description = "Namespace is the namespace of the backend. When unspecified, the local\nnamespace is inferred.\n\nNote that when a namespace different than the local namespace is specified,\na ReferenceGrant object is required in the referent namespace to allow that\nnamespace's owner to accept the reference. See the ReferenceGrant\ndocumentation for details.\n\nSupport: Core";
          type = (types.nullOr types.str);
        };
        "port" = mkOption {
          description = "Port specifies the destination port number to use for this resource.\nPort is required when the referent is a Kubernetes Service. In this\ncase, the port number is the service port number, not the target port.\nFor other resources, destination port might be derived from the referent\nresource or this field.";
          type = (types.nullOr types.int);
        };
        "weight" = mkOption {
          description = "Weight specifies the proportion of requests forwarded to the referenced\nbackend. This is computed as weight/(sum of all weights in this\nBackendRefs list). For non-zero values, there may be some epsilon from\nthe exact proportion defined here depending on the precision an\nimplementation supports. Weight is not a percentage and the sum of\nweights does not need to equal 100.\n\nIf only one backend is specified and it has a weight greater than 0, 100%\nof the traffic is forwarded to that backend. If weight is set to 0, no\ntraffic should be forwarded for this entry. If unspecified, weight\ndefaults to 1.\n\nSupport for this field varies based on the context where used.";
          type = (types.nullOr types.int);
        };
      };

      config = {
        "filters" = mkOverride 1002 null;
        "group" = mkOverride 1002 null;
        "kind" = mkOverride 1002 null;
        "namespace" = mkOverride 1002 null;
        "port" = mkOverride 1002 null;
        "weight" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecGatewayRulesBackendRefsFilters" = {

      options = {
        "cors" = mkOption {
          description = "CORS defines a schema for a filter that responds to the\ncross-origin request based on HTTP response header.\n\nSupport: Extended";
          type = (
            types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecGatewayRulesBackendRefsFiltersCors")
          );
        };
        "extensionRef" = mkOption {
          description = "ExtensionRef is an optional, implementation-specific extension to the\n\"filter\" behavior.  For example, resource \"myroutefilter\" in group\n\"networking.example.net\"). ExtensionRef MUST NOT be used for core and\nextended filters.\n\nThis filter can be used multiple times within the same rule.\n\nSupport: Implementation-specific";
          type = (
            types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecGatewayRulesBackendRefsFiltersExtensionRef")
          );
        };
        "requestHeaderModifier" = mkOption {
          description = "RequestHeaderModifier defines a schema for a filter that modifies request\nheaders.\n\nSupport: Core";
          type = (
            types.nullOr (
              submoduleOf "kaniop.rs.v1beta1.KanidmSpecGatewayRulesBackendRefsFiltersRequestHeaderModifier"
            )
          );
        };
        "requestMirror" = mkOption {
          description = "RequestMirror defines a schema for a filter that mirrors requests.\nRequests are sent to the specified destination, but responses from\nthat destination are ignored.\n\nThis filter can be used multiple times within the same rule. Note that\nnot all implementations will be able to support mirroring to multiple\nbackends.\n\nSupport: Extended";
          type = (
            types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecGatewayRulesBackendRefsFiltersRequestMirror")
          );
        };
        "requestRedirect" = mkOption {
          description = "RequestRedirect defines a schema for a filter that responds to the\nrequest with an HTTP redirection.\n\nSupport: Core";
          type = (
            types.nullOr (
              submoduleOf "kaniop.rs.v1beta1.KanidmSpecGatewayRulesBackendRefsFiltersRequestRedirect"
            )
          );
        };
        "responseHeaderModifier" = mkOption {
          description = "ResponseHeaderModifier defines a schema for a filter that modifies response\nheaders.\n\nSupport: Extended";
          type = (
            types.nullOr (
              submoduleOf "kaniop.rs.v1beta1.KanidmSpecGatewayRulesBackendRefsFiltersResponseHeaderModifier"
            )
          );
        };
        "type" = mkOption {
          description = "Type identifies the type of filter to apply. As with other API fields,\ntypes are classified into three conformance levels:\n\n- Core: Filter types and their corresponding configuration defined by\n  \"Support: Core\" in this package, e.g. \"RequestHeaderModifier\". All\n  implementations must support core filters.\n\n- Extended: Filter types and their corresponding configuration defined by\n  \"Support: Extended\" in this package, e.g. \"RequestMirror\". Implementers\n  are encouraged to support extended filters.\n\n- Implementation-specific: Filters that are defined and supported by\n  specific vendors.\n  In the future, filters showing convergence in behavior across multiple\n  implementations will be considered for inclusion in extended or core\n  conformance levels. Filter-specific configuration for such filters\n  is specified using the ExtensionRef field. `Type` should be set to\n  \"ExtensionRef\" for custom filters.\n\nImplementers are encouraged to define custom implementation types to\nextend the core API with implementation-specific behavior.\n\nIf a reference to a custom filter type cannot be resolved, the filter\nMUST NOT be skipped. Instead, requests that would have been processed by\nthat filter MUST receive a HTTP error response.\n\nNote that values may be added to this enum, implementations\nmust ensure that unknown values will not cause a crash.\n\nUnknown values here must result in the implementation setting the\nAccepted Condition for the Route to `status: False`, with a\nReason of `UnsupportedValue`.";
          type = (
            types.enum [
              "RequestHeaderModifier"
              "ResponseHeaderModifier"
              "RequestMirror"
              "RequestRedirect"
              "URLRewrite"
              "ExtensionRef"
              "CORS"
            ]
          );
        };
        "urlRewrite" = mkOption {
          description = "URLRewrite defines a schema for a filter that modifies a request during forwarding.\n\nSupport: Extended";
          type = (
            types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecGatewayRulesBackendRefsFiltersUrlRewrite")
          );
        };
      };

      config = {
        "cors" = mkOverride 1002 null;
        "extensionRef" = mkOverride 1002 null;
        "requestHeaderModifier" = mkOverride 1002 null;
        "requestMirror" = mkOverride 1002 null;
        "requestRedirect" = mkOverride 1002 null;
        "responseHeaderModifier" = mkOverride 1002 null;
        "urlRewrite" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecGatewayRulesBackendRefsFiltersCors" = {

      options = {
        "allowCredentials" = mkOption {
          description = "AllowCredentials indicates whether the actual cross-origin request allows\nto include credentials.\n\nWhen set to true, the gateway will include the `Access-Control-Allow-Credentials`\nresponse header with value true (case-sensitive).\n\nWhen set to false or omitted the gateway will omit the header\n`Access-Control-Allow-Credentials` entirely (this is the standard CORS\nbehavior).\n\nSupport: Extended";
          type = (types.nullOr types.bool);
        };
        "allowHeaders" = mkOption {
          description = "AllowHeaders indicates which HTTP request headers are supported for\naccessing the requested resource.\n\nHeader names are not case-sensitive.\n\nMultiple header names in the value of the `Access-Control-Allow-Headers`\nresponse header are separated by a comma (\",\").\n\nWhen the `AllowHeaders` field is configured with one or more headers, the\ngateway must return the `Access-Control-Allow-Headers` response header\nwhich value is present in the `AllowHeaders` field.\n\nIf any header name in the `Access-Control-Request-Headers` request header\nis not included in the list of header names specified by the response\nheader `Access-Control-Allow-Headers`, it will present an error on the\nclient side.\n\nIf any header name in the `Access-Control-Allow-Headers` response header\ndoes not recognize by the client, it will also occur an error on the\nclient side.\n\nA wildcard indicates that the requests with all HTTP headers are allowed.\nIf config contains the wildcard \"*\" in allowHeaders and the request is\nnot credentialed, the `Access-Control-Allow-Headers` response header\ncan either use the `*` wildcard or the value of\nAccess-Control-Request-Headers from the request.\n\nWhen the request is credentialed, the gateway must not specify the `*`\nwildcard in the `Access-Control-Allow-Headers` response header. When\nalso the `AllowCredentials` field is true and `AllowHeaders` field\nis specified with the `*` wildcard, the gateway must specify one or more\nHTTP headers in the value of the `Access-Control-Allow-Headers` response\nheader. The value of the header `Access-Control-Allow-Headers` is same as\nthe `Access-Control-Request-Headers` header provided by the client. If\nthe header `Access-Control-Request-Headers` is not included in the\nrequest, the gateway will omit the `Access-Control-Allow-Headers`\nresponse header, instead of specifying the `*` wildcard.\n\nSupport: Extended";
          type = (types.nullOr (types.listOf types.str));
        };
        "allowMethods" = mkOption {
          description = "AllowMethods indicates which HTTP methods are supported for accessing the\nrequested resource.\n\nValid values are any method defined by RFC9110, along with the special\nvalue `*`, which represents all HTTP methods are allowed.\n\nMethod names are case-sensitive, so these values are also case-sensitive.\n(See <https://www.rfc-editor.org/rfc/rfc2616#section-5.1.1)>\n\nMultiple method names in the value of the `Access-Control-Allow-Methods`\nresponse header are separated by a comma (\",\").\n\nA CORS-safelisted method is a method that is `GET`, `HEAD`, or `POST`.\n(See <https://fetch.spec.whatwg.org/#cors-safelisted-method)> The\nCORS-safelisted methods are always allowed, regardless of whether they\nare specified in the `AllowMethods` field.\n\nWhen the `AllowMethods` field is configured with one or more methods, the\ngateway must return the `Access-Control-Allow-Methods` response header\nwhich value is present in the `AllowMethods` field.\n\nIf the HTTP method of the `Access-Control-Request-Method` request header\nis not included in the list of methods specified by the response header\n`Access-Control-Allow-Methods`, it will present an error on the client\nside.\n\nIf config contains the wildcard \"*\" in allowMethods and the request is\nnot credentialed, the `Access-Control-Allow-Methods` response header\ncan either use the `*` wildcard or the value of\nAccess-Control-Request-Method from the request.\n\nWhen the request is credentialed, the gateway must not specify the `*`\nwildcard in the `Access-Control-Allow-Methods` response header. When\nalso the `AllowCredentials` field is true and `AllowMethods` field\nspecified with the `*` wildcard, the gateway must specify one HTTP method\nin the value of the Access-Control-Allow-Methods response header. The\nvalue of the header `Access-Control-Allow-Methods` is same as the\n`Access-Control-Request-Method` header provided by the client. If the\nheader `Access-Control-Request-Method` is not included in the request,\nthe gateway will omit the `Access-Control-Allow-Methods` response header,\ninstead of specifying the `*` wildcard.\n\nSupport: Extended";
          type = (types.nullOr (types.listOf types.str));
        };
        "allowOrigins" = mkOption {
          description = "AllowOrigins indicates whether the response can be shared with requested\nresource from the given `Origin`.\n\nThe `Origin` consists of a scheme and a host, with an optional port, and\ntakes the form `<scheme>://<host>(:<port>)`.\n\nValid values for scheme are: `http` and `https`.\n\nValid values for port are any integer between 1 and 65535 (the list of\navailable TCP/UDP ports). Note that, if not included, port `80` is\nassumed for `http` scheme origins, and port `443` is assumed for `https`\norigins. This may affect origin matching.\n\nThe host part of the origin may contain the wildcard character `*`. These\nwildcard characters behave as follows:\n\n* `*` is a greedy match to the _left_, including any number of\n  DNS labels to the left of its position. This also means that\n  `*` will include any number of period `.` characters to the\n  left of its position.\n* A wildcard by itself matches all hosts.\n\nAn origin value that includes _only_ the `*` character indicates requests\nfrom all `Origin`s are allowed.\n\nWhen the `AllowOrigins` field is configured with multiple origins, it\nmeans the server supports clients from multiple origins. If the request\n`Origin` matches the configured allowed origins, the gateway must return\nthe given `Origin` and sets value of the header\n`Access-Control-Allow-Origin` same as the `Origin` header provided by the\nclient.\n\nThe status code of a successful response to a \"preflight\" request is\nalways an OK status (i.e., 204 or 200).\n\nIf the request `Origin` does not match the configured allowed origins,\nthe gateway returns 204/200 response but doesn't set the relevant\ncross-origin response headers. Alternatively, the gateway responds with\n403 status to the \"preflight\" request is denied, coupled with omitting\nthe CORS headers. The cross-origin request fails on the client side.\nTherefore, the client doesn't attempt the actual cross-origin request.\n\nConversely, if the request `Origin` matches one of the configured\nallowed origins, the gateway sets the response header\n`Access-Control-Allow-Origin` to the same value as the `Origin`\nheader provided by the client.\n\nWhen config has the wildcard (\"*\") in allowOrigins, and the request\nis not credentialed (e.g., it is a preflight request), the\n`Access-Control-Allow-Origin` response header either contains the\nwildcard as well or the Origin from the request.\n\nWhen the request is credentialed, the gateway must not specify the `*`\nwildcard in the `Access-Control-Allow-Origin` response header. When\nalso the `AllowCredentials` field is true and `AllowOrigins` field\nspecified with the `*` wildcard, the gateway must return a single origin\nin the value of the `Access-Control-Allow-Origin` response header,\ninstead of specifying the `*` wildcard. The value of the header\n`Access-Control-Allow-Origin` is same as the `Origin` header provided by\nthe client.\n\nSupport: Extended";
          type = (types.nullOr (types.listOf types.str));
        };
        "exposeHeaders" = mkOption {
          description = "ExposeHeaders indicates which HTTP response headers can be exposed\nto client-side scripts in response to a cross-origin request.\n\nA CORS-safelisted response header is an HTTP header in a CORS response\nthat it is considered safe to expose to the client scripts.\nThe CORS-safelisted response headers include the following headers:\n`Cache-Control`\n`Content-Language`\n`Content-Length`\n`Content-Type`\n`Expires`\n`Last-Modified`\n`Pragma`\n(See <https://fetch.spec.whatwg.org/#cors-safelisted-response-header-name)>\nThe CORS-safelisted response headers are exposed to client by default.\n\nWhen an HTTP header name is specified using the `ExposeHeaders` field,\nthis additional header will be exposed as part of the response to the\nclient.\n\nHeader names are not case-sensitive.\n\nMultiple header names in the value of the `Access-Control-Expose-Headers`\nresponse header are separated by a comma (\",\").\n\nA wildcard indicates that the responses with all HTTP headers are exposed\nto clients. The `Access-Control-Expose-Headers` response header can only\nuse `*` wildcard as value when the request is not credentialed.\n\nWhen the `exposeHeaders` config field contains the \"*\" wildcard and\nthe request is credentialed, the gateway cannot use the `*` wildcard in\nthe `Access-Control-Expose-Headers` response header.\n\nSupport: Extended";
          type = (types.nullOr (types.listOf types.str));
        };
        "maxAge" = mkOption {
          description = "MaxAge indicates the duration (in seconds) for the client to cache the\nresults of a \"preflight\" request.\n\nThe information provided by the `Access-Control-Allow-Methods` and\n`Access-Control-Allow-Headers` response headers can be cached by the\nclient until the time specified by `Access-Control-Max-Age` elapses.\n\nThe default value of `Access-Control-Max-Age` response header is 5\n(seconds).\n\nWhen the `MaxAge` field is unspecified, the gateway sets the response\nheader \"Access-Control-Max-Age: 5\" by default.";
          type = (types.nullOr types.int);
        };
      };

      config = {
        "allowCredentials" = mkOverride 1002 null;
        "allowHeaders" = mkOverride 1002 null;
        "allowMethods" = mkOverride 1002 null;
        "allowOrigins" = mkOverride 1002 null;
        "exposeHeaders" = mkOverride 1002 null;
        "maxAge" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecGatewayRulesBackendRefsFiltersExtensionRef" = {

      options = {
        "group" = mkOption {
          description = "Group is the group of the referent. For example, \"gateway.networking.k8s.io\".\nWhen unspecified or empty string, core API group is inferred.";
          type = types.str;
        };
        "kind" = mkOption {
          description = "Kind is kind of the referent. For example \"HTTPRoute\" or \"Service\".";
          type = types.str;
        };
        "name" = mkOption {
          description = "Name is the name of the referent.";
          type = types.str;
        };
      };

      config = { };

    };
    "kaniop.rs.v1beta1.KanidmSpecGatewayRulesBackendRefsFiltersRequestHeaderModifier" = {

      options = {
        "add" = mkOption {
          description = "Add adds the given header(s) (name, value) to the request\nbefore the action. It appends to any existing values associated\nwith the header name.\n\nInput:\n  GET /foo HTTP/1.1\n  my-header: foo\n\nConfig:\n  add:\n  - name: \"my-header\"\n    value: \"bar,baz\"\n\nOutput:\n  GET /foo HTTP/1.1\n  my-header: foo,bar,baz";
          type = (
            types.nullOr (
              coerceAttrsOfSubmodulesToListByKey
                "kaniop.rs.v1beta1.KanidmSpecGatewayRulesBackendRefsFiltersRequestHeaderModifierAdd"
                "name"
                [ ]
            )
          );
          apply = attrsToList;
        };
        "remove" = mkOption {
          description = "Remove the given header(s) from the HTTP request before the action. The\nvalue of Remove is a list of HTTP header names. Note that the header\nnames are case-insensitive (see\n<https://datatracker.ietf.org/doc/html/rfc2616#section-4.2).>\n\nInput:\n  GET /foo HTTP/1.1\n  my-header1: foo\n  my-header2: bar\n  my-header3: baz\n\nConfig:\n  remove: [\"my-header1\", \"my-header3\"]\n\nOutput:\n  GET /foo HTTP/1.1\n  my-header2: bar";
          type = (types.nullOr (types.listOf types.str));
        };
        "set" = mkOption {
          description = "Set overwrites the request with the given header (name, value)\nbefore the action.\n\nInput:\n  GET /foo HTTP/1.1\n  my-header: foo\n\nConfig:\n  set:\n  - name: \"my-header\"\n    value: \"bar\"\n\nOutput:\n  GET /foo HTTP/1.1\n  my-header: bar";
          type = (
            types.nullOr (
              coerceAttrsOfSubmodulesToListByKey
                "kaniop.rs.v1beta1.KanidmSpecGatewayRulesBackendRefsFiltersRequestHeaderModifierSet"
                "name"
                [ ]
            )
          );
          apply = attrsToList;
        };
      };

      config = {
        "add" = mkOverride 1002 null;
        "remove" = mkOverride 1002 null;
        "set" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecGatewayRulesBackendRefsFiltersRequestHeaderModifierAdd" = {

      options = {
        "name" = mkOption {
          description = "Name is the name of the HTTP Header to be matched. Name matching MUST be\ncase-insensitive. (See <https://tools.ietf.org/html/rfc7230#section-3.2).>\n\nIf multiple entries specify equivalent header names, the first entry with\nan equivalent name MUST be considered for a match. Subsequent entries\nwith an equivalent header name MUST be ignored. Due to the\ncase-insensitivity of header names, \"foo\" and \"Foo\" are considered\nequivalent.";
          type = types.str;
        };
        "value" = mkOption {
          description = "Value is the value of HTTP Header to be matched.";
          type = types.str;
        };
      };

      config = { };

    };
    "kaniop.rs.v1beta1.KanidmSpecGatewayRulesBackendRefsFiltersRequestHeaderModifierSet" = {

      options = {
        "name" = mkOption {
          description = "Name is the name of the HTTP Header to be matched. Name matching MUST be\ncase-insensitive. (See <https://tools.ietf.org/html/rfc7230#section-3.2).>\n\nIf multiple entries specify equivalent header names, the first entry with\nan equivalent name MUST be considered for a match. Subsequent entries\nwith an equivalent header name MUST be ignored. Due to the\ncase-insensitivity of header names, \"foo\" and \"Foo\" are considered\nequivalent.";
          type = types.str;
        };
        "value" = mkOption {
          description = "Value is the value of HTTP Header to be matched.";
          type = types.str;
        };
      };

      config = { };

    };
    "kaniop.rs.v1beta1.KanidmSpecGatewayRulesBackendRefsFiltersRequestMirror" = {

      options = {
        "backendRef" = mkOption {
          description = "BackendRef references a resource where mirrored requests are sent.\n\nMirrored requests must be sent only to a single destination endpoint\nwithin this BackendRef, irrespective of how many endpoints are present\nwithin this BackendRef.\n\nIf the referent cannot be found, this BackendRef is invalid and must be\ndropped from the Gateway. The controller must ensure the \"ResolvedRefs\"\ncondition on the Route status is set to `status: False` and not configure\nthis backend in the underlying implementation.\n\nIf there is a cross-namespace reference to an *existing* object\nthat is not allowed by a ReferenceGrant, the controller must ensure the\n\"ResolvedRefs\"  condition on the Route is set to `status: False`,\nwith the \"RefNotPermitted\" reason and not configure this backend in the\nunderlying implementation.\n\nIn either error case, the Message of the `ResolvedRefs` Condition\nshould be used to provide more detail about the problem.\n\nSupport: Extended for Kubernetes Service\n\nSupport: Implementation-specific for any other resource";
          type = (
            submoduleOf "kaniop.rs.v1beta1.KanidmSpecGatewayRulesBackendRefsFiltersRequestMirrorBackendRef"
          );
        };
        "fraction" = mkOption {
          description = "Fraction represents the fraction of requests that should be\nmirrored to BackendRef.\n\nOnly one of Fraction or Percent may be specified. If neither field\nis specified, 100% of requests will be mirrored.";
          type = (
            types.nullOr (
              submoduleOf "kaniop.rs.v1beta1.KanidmSpecGatewayRulesBackendRefsFiltersRequestMirrorFraction"
            )
          );
        };
        "percent" = mkOption {
          description = "Percent represents the percentage of requests that should be\nmirrored to BackendRef. Its minimum value is 0 (indicating 0% of\nrequests) and its maximum value is 100 (indicating 100% of requests).\n\nOnly one of Fraction or Percent may be specified. If neither field\nis specified, 100% of requests will be mirrored.";
          type = (types.nullOr types.int);
        };
      };

      config = {
        "fraction" = mkOverride 1002 null;
        "percent" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecGatewayRulesBackendRefsFiltersRequestMirrorBackendRef" = {

      options = {
        "group" = mkOption {
          description = "Group is the group of the referent. For example, \"gateway.networking.k8s.io\".\nWhen unspecified or empty string, core API group is inferred.";
          type = (types.nullOr types.str);
        };
        "kind" = mkOption {
          description = "Kind is the Kubernetes resource kind of the referent. For example\n\"Service\".\n\nDefaults to \"Service\" when not specified.\n\nExternalName services can refer to CNAME DNS records that may live\noutside of the cluster and as such are difficult to reason about in\nterms of conformance. They also may not be safe to forward to (see\nCVE-2021-25740 for more information). Implementations SHOULD NOT\nsupport ExternalName Services.\n\nSupport: Core (Services with a type other than ExternalName)\n\nSupport: Implementation-specific (Services with type ExternalName)";
          type = (types.nullOr types.str);
        };
        "name" = mkOption {
          description = "Name is the name of the referent.";
          type = types.str;
        };
        "namespace" = mkOption {
          description = "Namespace is the namespace of the backend. When unspecified, the local\nnamespace is inferred.\n\nNote that when a namespace different than the local namespace is specified,\na ReferenceGrant object is required in the referent namespace to allow that\nnamespace's owner to accept the reference. See the ReferenceGrant\ndocumentation for details.\n\nSupport: Core";
          type = (types.nullOr types.str);
        };
        "port" = mkOption {
          description = "Port specifies the destination port number to use for this resource.\nPort is required when the referent is a Kubernetes Service. In this\ncase, the port number is the service port number, not the target port.\nFor other resources, destination port might be derived from the referent\nresource or this field.";
          type = (types.nullOr types.int);
        };
      };

      config = {
        "group" = mkOverride 1002 null;
        "kind" = mkOverride 1002 null;
        "namespace" = mkOverride 1002 null;
        "port" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecGatewayRulesBackendRefsFiltersRequestMirrorFraction" = {

      options = {
        "denominator" = mkOption {
          description = "";
          type = (types.nullOr types.int);
        };
        "numerator" = mkOption {
          description = "";
          type = types.int;
        };
      };

      config = {
        "denominator" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecGatewayRulesBackendRefsFiltersRequestRedirect" = {

      options = {
        "hostname" = mkOption {
          description = "Hostname is the hostname to be used in the value of the `Location`\nheader in the response.\nWhen empty, the hostname in the `Host` header of the request is used.\n\nSupport: Core";
          type = (types.nullOr types.str);
        };
        "path" = mkOption {
          description = "Path defines parameters used to modify the path of the incoming request.\nThe modified path is then used to construct the `Location` header. When\nempty, the request path is used as-is.\n\nSupport: Extended";
          type = (
            types.nullOr (
              submoduleOf "kaniop.rs.v1beta1.KanidmSpecGatewayRulesBackendRefsFiltersRequestRedirectPath"
            )
          );
        };
        "port" = mkOption {
          description = "Port is the port to be used in the value of the `Location`\nheader in the response.\n\nIf no port is specified, the redirect port MUST be derived using the\nfollowing rules:\n\n* If redirect scheme is not-empty, the redirect port MUST be the well-known\n  port associated with the redirect scheme. Specifically \"http\" to port 80\n  and \"https\" to port 443. If the redirect scheme does not have a\n  well-known port, the listener port of the Gateway SHOULD be used.\n* If redirect scheme is empty, the redirect port MUST be the Gateway\n  Listener port.\n\nImplementations SHOULD NOT add the port number in the 'Location'\nheader in the following cases:\n\n* A Location header that will use HTTP (whether that is determined via\n  the Listener protocol or the Scheme field) _and_ use port 80.\n* A Location header that will use HTTPS (whether that is determined via\n  the Listener protocol or the Scheme field) _and_ use port 443.\n\nSupport: Extended";
          type = (types.nullOr types.int);
        };
        "scheme" = mkOption {
          description = "Scheme is the scheme to be used in the value of the `Location` header in\nthe response. When empty, the scheme of the request is used.\n\nScheme redirects can affect the port of the redirect, for more information,\nrefer to the documentation for the port field of this filter.\n\nNote that values may be added to this enum, implementations\nmust ensure that unknown values will not cause a crash.\n\nUnknown values here must result in the implementation setting the\nAccepted Condition for the Route to `status: False`, with a\nReason of `UnsupportedValue`.\n\nSupport: Extended";
          type = (
            types.nullOr (
              types.enum [
                "http"
                "https"
                null
              ]
            )
          );
        };
        "statusCode" = mkOption {
          description = "StatusCode is the HTTP status code to be used in response.\n\nNote that values may be added to this enum, implementations\nmust ensure that unknown values will not cause a crash.\n\nUnknown values here must result in the implementation setting the\nAccepted Condition for the Route to `status: False`, with a\nReason of `UnsupportedValue`.\n\nSupport: Core";
          type = (types.nullOr types.int);
        };
      };

      config = {
        "hostname" = mkOverride 1002 null;
        "path" = mkOverride 1002 null;
        "port" = mkOverride 1002 null;
        "scheme" = mkOverride 1002 null;
        "statusCode" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecGatewayRulesBackendRefsFiltersRequestRedirectPath" = {

      options = {
        "replaceFullPath" = mkOption {
          description = "ReplaceFullPath specifies the value with which to replace the full path\nof a request during a rewrite or redirect.";
          type = (types.nullOr types.str);
        };
        "replacePrefixMatch" = mkOption {
          description = "ReplacePrefixMatch specifies the value with which to replace the prefix\nmatch of a request during a rewrite or redirect. For example, a request\nto \"/foo/bar\" with a prefix match of \"/foo\" and a ReplacePrefixMatch\nof \"/xyz\" would be modified to \"/xyz/bar\".\n\nNote that this matches the behavior of the PathPrefix match type. This\nmatches full path elements. A path element refers to the list of labels\nin the path split by the `/` separator. When specified, a trailing `/` is\nignored. For example, the paths `/abc`, `/abc/`, and `/abc/def` would all\nmatch the prefix `/abc`, but the path `/abcd` would not.\n\nReplacePrefixMatch is only compatible with a `PathPrefix` HTTPRouteMatch.\nUsing any other HTTPRouteMatch type on the same HTTPRouteRule will result in\nthe implementation setting the Accepted Condition for the Route to `status: False`.\n\nRequest Path | Prefix Match | Replace Prefix | Modified Path";
          type = (types.nullOr types.str);
        };
        "type" = mkOption {
          description = "Type defines the type of path modifier. Additional types may be\nadded in a future release of the API.\n\nNote that values may be added to this enum, implementations\nmust ensure that unknown values will not cause a crash.\n\nUnknown values here must result in the implementation setting the\nAccepted Condition for the Route to `status: False`, with a\nReason of `UnsupportedValue`.";
          type = (
            types.enum [
              "ReplaceFullPath"
              "ReplacePrefixMatch"
            ]
          );
        };
      };

      config = {
        "replaceFullPath" = mkOverride 1002 null;
        "replacePrefixMatch" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecGatewayRulesBackendRefsFiltersResponseHeaderModifier" = {

      options = {
        "add" = mkOption {
          description = "Add adds the given header(s) (name, value) to the request\nbefore the action. It appends to any existing values associated\nwith the header name.\n\nInput:\n  GET /foo HTTP/1.1\n  my-header: foo\n\nConfig:\n  add:\n  - name: \"my-header\"\n    value: \"bar,baz\"\n\nOutput:\n  GET /foo HTTP/1.1\n  my-header: foo,bar,baz";
          type = (
            types.nullOr (
              coerceAttrsOfSubmodulesToListByKey
                "kaniop.rs.v1beta1.KanidmSpecGatewayRulesBackendRefsFiltersResponseHeaderModifierAdd"
                "name"
                [ ]
            )
          );
          apply = attrsToList;
        };
        "remove" = mkOption {
          description = "Remove the given header(s) from the HTTP request before the action. The\nvalue of Remove is a list of HTTP header names. Note that the header\nnames are case-insensitive (see\n<https://datatracker.ietf.org/doc/html/rfc2616#section-4.2).>\n\nInput:\n  GET /foo HTTP/1.1\n  my-header1: foo\n  my-header2: bar\n  my-header3: baz\n\nConfig:\n  remove: [\"my-header1\", \"my-header3\"]\n\nOutput:\n  GET /foo HTTP/1.1\n  my-header2: bar";
          type = (types.nullOr (types.listOf types.str));
        };
        "set" = mkOption {
          description = "Set overwrites the request with the given header (name, value)\nbefore the action.\n\nInput:\n  GET /foo HTTP/1.1\n  my-header: foo\n\nConfig:\n  set:\n  - name: \"my-header\"\n    value: \"bar\"\n\nOutput:\n  GET /foo HTTP/1.1\n  my-header: bar";
          type = (
            types.nullOr (
              coerceAttrsOfSubmodulesToListByKey
                "kaniop.rs.v1beta1.KanidmSpecGatewayRulesBackendRefsFiltersResponseHeaderModifierSet"
                "name"
                [ ]
            )
          );
          apply = attrsToList;
        };
      };

      config = {
        "add" = mkOverride 1002 null;
        "remove" = mkOverride 1002 null;
        "set" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecGatewayRulesBackendRefsFiltersResponseHeaderModifierAdd" = {

      options = {
        "name" = mkOption {
          description = "Name is the name of the HTTP Header to be matched. Name matching MUST be\ncase-insensitive. (See <https://tools.ietf.org/html/rfc7230#section-3.2).>\n\nIf multiple entries specify equivalent header names, the first entry with\nan equivalent name MUST be considered for a match. Subsequent entries\nwith an equivalent header name MUST be ignored. Due to the\ncase-insensitivity of header names, \"foo\" and \"Foo\" are considered\nequivalent.";
          type = types.str;
        };
        "value" = mkOption {
          description = "Value is the value of HTTP Header to be matched.";
          type = types.str;
        };
      };

      config = { };

    };
    "kaniop.rs.v1beta1.KanidmSpecGatewayRulesBackendRefsFiltersResponseHeaderModifierSet" = {

      options = {
        "name" = mkOption {
          description = "Name is the name of the HTTP Header to be matched. Name matching MUST be\ncase-insensitive. (See <https://tools.ietf.org/html/rfc7230#section-3.2).>\n\nIf multiple entries specify equivalent header names, the first entry with\nan equivalent name MUST be considered for a match. Subsequent entries\nwith an equivalent header name MUST be ignored. Due to the\ncase-insensitivity of header names, \"foo\" and \"Foo\" are considered\nequivalent.";
          type = types.str;
        };
        "value" = mkOption {
          description = "Value is the value of HTTP Header to be matched.";
          type = types.str;
        };
      };

      config = { };

    };
    "kaniop.rs.v1beta1.KanidmSpecGatewayRulesBackendRefsFiltersUrlRewrite" = {

      options = {
        "hostname" = mkOption {
          description = "Hostname is the value to be used to replace the Host header value during\nforwarding.\n\nSupport: Extended";
          type = (types.nullOr types.str);
        };
        "path" = mkOption {
          description = "Path defines a path rewrite.\n\nSupport: Extended";
          type = (
            types.nullOr (
              submoduleOf "kaniop.rs.v1beta1.KanidmSpecGatewayRulesBackendRefsFiltersUrlRewritePath"
            )
          );
        };
      };

      config = {
        "hostname" = mkOverride 1002 null;
        "path" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecGatewayRulesBackendRefsFiltersUrlRewritePath" = {

      options = {
        "replaceFullPath" = mkOption {
          description = "ReplaceFullPath specifies the value with which to replace the full path\nof a request during a rewrite or redirect.";
          type = (types.nullOr types.str);
        };
        "replacePrefixMatch" = mkOption {
          description = "ReplacePrefixMatch specifies the value with which to replace the prefix\nmatch of a request during a rewrite or redirect. For example, a request\nto \"/foo/bar\" with a prefix match of \"/foo\" and a ReplacePrefixMatch\nof \"/xyz\" would be modified to \"/xyz/bar\".\n\nNote that this matches the behavior of the PathPrefix match type. This\nmatches full path elements. A path element refers to the list of labels\nin the path split by the `/` separator. When specified, a trailing `/` is\nignored. For example, the paths `/abc`, `/abc/`, and `/abc/def` would all\nmatch the prefix `/abc`, but the path `/abcd` would not.\n\nReplacePrefixMatch is only compatible with a `PathPrefix` HTTPRouteMatch.\nUsing any other HTTPRouteMatch type on the same HTTPRouteRule will result in\nthe implementation setting the Accepted Condition for the Route to `status: False`.\n\nRequest Path | Prefix Match | Replace Prefix | Modified Path";
          type = (types.nullOr types.str);
        };
        "type" = mkOption {
          description = "Type defines the type of path modifier. Additional types may be\nadded in a future release of the API.\n\nNote that values may be added to this enum, implementations\nmust ensure that unknown values will not cause a crash.\n\nUnknown values here must result in the implementation setting the\nAccepted Condition for the Route to `status: False`, with a\nReason of `UnsupportedValue`.";
          type = (
            types.enum [
              "ReplaceFullPath"
              "ReplacePrefixMatch"
            ]
          );
        };
      };

      config = {
        "replaceFullPath" = mkOverride 1002 null;
        "replacePrefixMatch" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecGatewayRulesFilters" = {

      options = {
        "cors" = mkOption {
          description = "CORS defines a schema for a filter that responds to the\ncross-origin request based on HTTP response header.\n\nSupport: Extended";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecGatewayRulesFiltersCors"));
        };
        "extensionRef" = mkOption {
          description = "ExtensionRef is an optional, implementation-specific extension to the\n\"filter\" behavior.  For example, resource \"myroutefilter\" in group\n\"networking.example.net\"). ExtensionRef MUST NOT be used for core and\nextended filters.\n\nThis filter can be used multiple times within the same rule.\n\nSupport: Implementation-specific";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecGatewayRulesFiltersExtensionRef"));
        };
        "requestHeaderModifier" = mkOption {
          description = "RequestHeaderModifier defines a schema for a filter that modifies request\nheaders.\n\nSupport: Core";
          type = (
            types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecGatewayRulesFiltersRequestHeaderModifier")
          );
        };
        "requestMirror" = mkOption {
          description = "RequestMirror defines a schema for a filter that mirrors requests.\nRequests are sent to the specified destination, but responses from\nthat destination are ignored.\n\nThis filter can be used multiple times within the same rule. Note that\nnot all implementations will be able to support mirroring to multiple\nbackends.\n\nSupport: Extended";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecGatewayRulesFiltersRequestMirror"));
        };
        "requestRedirect" = mkOption {
          description = "RequestRedirect defines a schema for a filter that responds to the\nrequest with an HTTP redirection.\n\nSupport: Core";
          type = (
            types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecGatewayRulesFiltersRequestRedirect")
          );
        };
        "responseHeaderModifier" = mkOption {
          description = "ResponseHeaderModifier defines a schema for a filter that modifies response\nheaders.\n\nSupport: Extended";
          type = (
            types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecGatewayRulesFiltersResponseHeaderModifier")
          );
        };
        "type" = mkOption {
          description = "Type identifies the type of filter to apply. As with other API fields,\ntypes are classified into three conformance levels:\n\n- Core: Filter types and their corresponding configuration defined by\n  \"Support: Core\" in this package, e.g. \"RequestHeaderModifier\". All\n  implementations must support core filters.\n\n- Extended: Filter types and their corresponding configuration defined by\n  \"Support: Extended\" in this package, e.g. \"RequestMirror\". Implementers\n  are encouraged to support extended filters.\n\n- Implementation-specific: Filters that are defined and supported by\n  specific vendors.\n  In the future, filters showing convergence in behavior across multiple\n  implementations will be considered for inclusion in extended or core\n  conformance levels. Filter-specific configuration for such filters\n  is specified using the ExtensionRef field. `Type` should be set to\n  \"ExtensionRef\" for custom filters.\n\nImplementers are encouraged to define custom implementation types to\nextend the core API with implementation-specific behavior.\n\nIf a reference to a custom filter type cannot be resolved, the filter\nMUST NOT be skipped. Instead, requests that would have been processed by\nthat filter MUST receive a HTTP error response.\n\nNote that values may be added to this enum, implementations\nmust ensure that unknown values will not cause a crash.\n\nUnknown values here must result in the implementation setting the\nAccepted Condition for the Route to `status: False`, with a\nReason of `UnsupportedValue`.";
          type = (
            types.enum [
              "RequestHeaderModifier"
              "ResponseHeaderModifier"
              "RequestMirror"
              "RequestRedirect"
              "URLRewrite"
              "ExtensionRef"
              "CORS"
            ]
          );
        };
        "urlRewrite" = mkOption {
          description = "URLRewrite defines a schema for a filter that modifies a request during forwarding.\n\nSupport: Extended";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecGatewayRulesFiltersUrlRewrite"));
        };
      };

      config = {
        "cors" = mkOverride 1002 null;
        "extensionRef" = mkOverride 1002 null;
        "requestHeaderModifier" = mkOverride 1002 null;
        "requestMirror" = mkOverride 1002 null;
        "requestRedirect" = mkOverride 1002 null;
        "responseHeaderModifier" = mkOverride 1002 null;
        "urlRewrite" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecGatewayRulesFiltersCors" = {

      options = {
        "allowCredentials" = mkOption {
          description = "AllowCredentials indicates whether the actual cross-origin request allows\nto include credentials.\n\nWhen set to true, the gateway will include the `Access-Control-Allow-Credentials`\nresponse header with value true (case-sensitive).\n\nWhen set to false or omitted the gateway will omit the header\n`Access-Control-Allow-Credentials` entirely (this is the standard CORS\nbehavior).\n\nSupport: Extended";
          type = (types.nullOr types.bool);
        };
        "allowHeaders" = mkOption {
          description = "AllowHeaders indicates which HTTP request headers are supported for\naccessing the requested resource.\n\nHeader names are not case-sensitive.\n\nMultiple header names in the value of the `Access-Control-Allow-Headers`\nresponse header are separated by a comma (\",\").\n\nWhen the `AllowHeaders` field is configured with one or more headers, the\ngateway must return the `Access-Control-Allow-Headers` response header\nwhich value is present in the `AllowHeaders` field.\n\nIf any header name in the `Access-Control-Request-Headers` request header\nis not included in the list of header names specified by the response\nheader `Access-Control-Allow-Headers`, it will present an error on the\nclient side.\n\nIf any header name in the `Access-Control-Allow-Headers` response header\ndoes not recognize by the client, it will also occur an error on the\nclient side.\n\nA wildcard indicates that the requests with all HTTP headers are allowed.\nIf config contains the wildcard \"*\" in allowHeaders and the request is\nnot credentialed, the `Access-Control-Allow-Headers` response header\ncan either use the `*` wildcard or the value of\nAccess-Control-Request-Headers from the request.\n\nWhen the request is credentialed, the gateway must not specify the `*`\nwildcard in the `Access-Control-Allow-Headers` response header. When\nalso the `AllowCredentials` field is true and `AllowHeaders` field\nis specified with the `*` wildcard, the gateway must specify one or more\nHTTP headers in the value of the `Access-Control-Allow-Headers` response\nheader. The value of the header `Access-Control-Allow-Headers` is same as\nthe `Access-Control-Request-Headers` header provided by the client. If\nthe header `Access-Control-Request-Headers` is not included in the\nrequest, the gateway will omit the `Access-Control-Allow-Headers`\nresponse header, instead of specifying the `*` wildcard.\n\nSupport: Extended";
          type = (types.nullOr (types.listOf types.str));
        };
        "allowMethods" = mkOption {
          description = "AllowMethods indicates which HTTP methods are supported for accessing the\nrequested resource.\n\nValid values are any method defined by RFC9110, along with the special\nvalue `*`, which represents all HTTP methods are allowed.\n\nMethod names are case-sensitive, so these values are also case-sensitive.\n(See <https://www.rfc-editor.org/rfc/rfc2616#section-5.1.1)>\n\nMultiple method names in the value of the `Access-Control-Allow-Methods`\nresponse header are separated by a comma (\",\").\n\nA CORS-safelisted method is a method that is `GET`, `HEAD`, or `POST`.\n(See <https://fetch.spec.whatwg.org/#cors-safelisted-method)> The\nCORS-safelisted methods are always allowed, regardless of whether they\nare specified in the `AllowMethods` field.\n\nWhen the `AllowMethods` field is configured with one or more methods, the\ngateway must return the `Access-Control-Allow-Methods` response header\nwhich value is present in the `AllowMethods` field.\n\nIf the HTTP method of the `Access-Control-Request-Method` request header\nis not included in the list of methods specified by the response header\n`Access-Control-Allow-Methods`, it will present an error on the client\nside.\n\nIf config contains the wildcard \"*\" in allowMethods and the request is\nnot credentialed, the `Access-Control-Allow-Methods` response header\ncan either use the `*` wildcard or the value of\nAccess-Control-Request-Method from the request.\n\nWhen the request is credentialed, the gateway must not specify the `*`\nwildcard in the `Access-Control-Allow-Methods` response header. When\nalso the `AllowCredentials` field is true and `AllowMethods` field\nspecified with the `*` wildcard, the gateway must specify one HTTP method\nin the value of the Access-Control-Allow-Methods response header. The\nvalue of the header `Access-Control-Allow-Methods` is same as the\n`Access-Control-Request-Method` header provided by the client. If the\nheader `Access-Control-Request-Method` is not included in the request,\nthe gateway will omit the `Access-Control-Allow-Methods` response header,\ninstead of specifying the `*` wildcard.\n\nSupport: Extended";
          type = (types.nullOr (types.listOf types.str));
        };
        "allowOrigins" = mkOption {
          description = "AllowOrigins indicates whether the response can be shared with requested\nresource from the given `Origin`.\n\nThe `Origin` consists of a scheme and a host, with an optional port, and\ntakes the form `<scheme>://<host>(:<port>)`.\n\nValid values for scheme are: `http` and `https`.\n\nValid values for port are any integer between 1 and 65535 (the list of\navailable TCP/UDP ports). Note that, if not included, port `80` is\nassumed for `http` scheme origins, and port `443` is assumed for `https`\norigins. This may affect origin matching.\n\nThe host part of the origin may contain the wildcard character `*`. These\nwildcard characters behave as follows:\n\n* `*` is a greedy match to the _left_, including any number of\n  DNS labels to the left of its position. This also means that\n  `*` will include any number of period `.` characters to the\n  left of its position.\n* A wildcard by itself matches all hosts.\n\nAn origin value that includes _only_ the `*` character indicates requests\nfrom all `Origin`s are allowed.\n\nWhen the `AllowOrigins` field is configured with multiple origins, it\nmeans the server supports clients from multiple origins. If the request\n`Origin` matches the configured allowed origins, the gateway must return\nthe given `Origin` and sets value of the header\n`Access-Control-Allow-Origin` same as the `Origin` header provided by the\nclient.\n\nThe status code of a successful response to a \"preflight\" request is\nalways an OK status (i.e., 204 or 200).\n\nIf the request `Origin` does not match the configured allowed origins,\nthe gateway returns 204/200 response but doesn't set the relevant\ncross-origin response headers. Alternatively, the gateway responds with\n403 status to the \"preflight\" request is denied, coupled with omitting\nthe CORS headers. The cross-origin request fails on the client side.\nTherefore, the client doesn't attempt the actual cross-origin request.\n\nConversely, if the request `Origin` matches one of the configured\nallowed origins, the gateway sets the response header\n`Access-Control-Allow-Origin` to the same value as the `Origin`\nheader provided by the client.\n\nWhen config has the wildcard (\"*\") in allowOrigins, and the request\nis not credentialed (e.g., it is a preflight request), the\n`Access-Control-Allow-Origin` response header either contains the\nwildcard as well or the Origin from the request.\n\nWhen the request is credentialed, the gateway must not specify the `*`\nwildcard in the `Access-Control-Allow-Origin` response header. When\nalso the `AllowCredentials` field is true and `AllowOrigins` field\nspecified with the `*` wildcard, the gateway must return a single origin\nin the value of the `Access-Control-Allow-Origin` response header,\ninstead of specifying the `*` wildcard. The value of the header\n`Access-Control-Allow-Origin` is same as the `Origin` header provided by\nthe client.\n\nSupport: Extended";
          type = (types.nullOr (types.listOf types.str));
        };
        "exposeHeaders" = mkOption {
          description = "ExposeHeaders indicates which HTTP response headers can be exposed\nto client-side scripts in response to a cross-origin request.\n\nA CORS-safelisted response header is an HTTP header in a CORS response\nthat it is considered safe to expose to the client scripts.\nThe CORS-safelisted response headers include the following headers:\n`Cache-Control`\n`Content-Language`\n`Content-Length`\n`Content-Type`\n`Expires`\n`Last-Modified`\n`Pragma`\n(See <https://fetch.spec.whatwg.org/#cors-safelisted-response-header-name)>\nThe CORS-safelisted response headers are exposed to client by default.\n\nWhen an HTTP header name is specified using the `ExposeHeaders` field,\nthis additional header will be exposed as part of the response to the\nclient.\n\nHeader names are not case-sensitive.\n\nMultiple header names in the value of the `Access-Control-Expose-Headers`\nresponse header are separated by a comma (\",\").\n\nA wildcard indicates that the responses with all HTTP headers are exposed\nto clients. The `Access-Control-Expose-Headers` response header can only\nuse `*` wildcard as value when the request is not credentialed.\n\nWhen the `exposeHeaders` config field contains the \"*\" wildcard and\nthe request is credentialed, the gateway cannot use the `*` wildcard in\nthe `Access-Control-Expose-Headers` response header.\n\nSupport: Extended";
          type = (types.nullOr (types.listOf types.str));
        };
        "maxAge" = mkOption {
          description = "MaxAge indicates the duration (in seconds) for the client to cache the\nresults of a \"preflight\" request.\n\nThe information provided by the `Access-Control-Allow-Methods` and\n`Access-Control-Allow-Headers` response headers can be cached by the\nclient until the time specified by `Access-Control-Max-Age` elapses.\n\nThe default value of `Access-Control-Max-Age` response header is 5\n(seconds).\n\nWhen the `MaxAge` field is unspecified, the gateway sets the response\nheader \"Access-Control-Max-Age: 5\" by default.";
          type = (types.nullOr types.int);
        };
      };

      config = {
        "allowCredentials" = mkOverride 1002 null;
        "allowHeaders" = mkOverride 1002 null;
        "allowMethods" = mkOverride 1002 null;
        "allowOrigins" = mkOverride 1002 null;
        "exposeHeaders" = mkOverride 1002 null;
        "maxAge" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecGatewayRulesFiltersExtensionRef" = {

      options = {
        "group" = mkOption {
          description = "Group is the group of the referent. For example, \"gateway.networking.k8s.io\".\nWhen unspecified or empty string, core API group is inferred.";
          type = types.str;
        };
        "kind" = mkOption {
          description = "Kind is kind of the referent. For example \"HTTPRoute\" or \"Service\".";
          type = types.str;
        };
        "name" = mkOption {
          description = "Name is the name of the referent.";
          type = types.str;
        };
      };

      config = { };

    };
    "kaniop.rs.v1beta1.KanidmSpecGatewayRulesFiltersRequestHeaderModifier" = {

      options = {
        "add" = mkOption {
          description = "Add adds the given header(s) (name, value) to the request\nbefore the action. It appends to any existing values associated\nwith the header name.\n\nInput:\n  GET /foo HTTP/1.1\n  my-header: foo\n\nConfig:\n  add:\n  - name: \"my-header\"\n    value: \"bar,baz\"\n\nOutput:\n  GET /foo HTTP/1.1\n  my-header: foo,bar,baz";
          type = (
            types.nullOr (
              coerceAttrsOfSubmodulesToListByKey
                "kaniop.rs.v1beta1.KanidmSpecGatewayRulesFiltersRequestHeaderModifierAdd"
                "name"
                [ ]
            )
          );
          apply = attrsToList;
        };
        "remove" = mkOption {
          description = "Remove the given header(s) from the HTTP request before the action. The\nvalue of Remove is a list of HTTP header names. Note that the header\nnames are case-insensitive (see\n<https://datatracker.ietf.org/doc/html/rfc2616#section-4.2).>\n\nInput:\n  GET /foo HTTP/1.1\n  my-header1: foo\n  my-header2: bar\n  my-header3: baz\n\nConfig:\n  remove: [\"my-header1\", \"my-header3\"]\n\nOutput:\n  GET /foo HTTP/1.1\n  my-header2: bar";
          type = (types.nullOr (types.listOf types.str));
        };
        "set" = mkOption {
          description = "Set overwrites the request with the given header (name, value)\nbefore the action.\n\nInput:\n  GET /foo HTTP/1.1\n  my-header: foo\n\nConfig:\n  set:\n  - name: \"my-header\"\n    value: \"bar\"\n\nOutput:\n  GET /foo HTTP/1.1\n  my-header: bar";
          type = (
            types.nullOr (
              coerceAttrsOfSubmodulesToListByKey
                "kaniop.rs.v1beta1.KanidmSpecGatewayRulesFiltersRequestHeaderModifierSet"
                "name"
                [ ]
            )
          );
          apply = attrsToList;
        };
      };

      config = {
        "add" = mkOverride 1002 null;
        "remove" = mkOverride 1002 null;
        "set" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecGatewayRulesFiltersRequestHeaderModifierAdd" = {

      options = {
        "name" = mkOption {
          description = "Name is the name of the HTTP Header to be matched. Name matching MUST be\ncase-insensitive. (See <https://tools.ietf.org/html/rfc7230#section-3.2).>\n\nIf multiple entries specify equivalent header names, the first entry with\nan equivalent name MUST be considered for a match. Subsequent entries\nwith an equivalent header name MUST be ignored. Due to the\ncase-insensitivity of header names, \"foo\" and \"Foo\" are considered\nequivalent.";
          type = types.str;
        };
        "value" = mkOption {
          description = "Value is the value of HTTP Header to be matched.";
          type = types.str;
        };
      };

      config = { };

    };
    "kaniop.rs.v1beta1.KanidmSpecGatewayRulesFiltersRequestHeaderModifierSet" = {

      options = {
        "name" = mkOption {
          description = "Name is the name of the HTTP Header to be matched. Name matching MUST be\ncase-insensitive. (See <https://tools.ietf.org/html/rfc7230#section-3.2).>\n\nIf multiple entries specify equivalent header names, the first entry with\nan equivalent name MUST be considered for a match. Subsequent entries\nwith an equivalent header name MUST be ignored. Due to the\ncase-insensitivity of header names, \"foo\" and \"Foo\" are considered\nequivalent.";
          type = types.str;
        };
        "value" = mkOption {
          description = "Value is the value of HTTP Header to be matched.";
          type = types.str;
        };
      };

      config = { };

    };
    "kaniop.rs.v1beta1.KanidmSpecGatewayRulesFiltersRequestMirror" = {

      options = {
        "backendRef" = mkOption {
          description = "BackendRef references a resource where mirrored requests are sent.\n\nMirrored requests must be sent only to a single destination endpoint\nwithin this BackendRef, irrespective of how many endpoints are present\nwithin this BackendRef.\n\nIf the referent cannot be found, this BackendRef is invalid and must be\ndropped from the Gateway. The controller must ensure the \"ResolvedRefs\"\ncondition on the Route status is set to `status: False` and not configure\nthis backend in the underlying implementation.\n\nIf there is a cross-namespace reference to an *existing* object\nthat is not allowed by a ReferenceGrant, the controller must ensure the\n\"ResolvedRefs\"  condition on the Route is set to `status: False`,\nwith the \"RefNotPermitted\" reason and not configure this backend in the\nunderlying implementation.\n\nIn either error case, the Message of the `ResolvedRefs` Condition\nshould be used to provide more detail about the problem.\n\nSupport: Extended for Kubernetes Service\n\nSupport: Implementation-specific for any other resource";
          type = (submoduleOf "kaniop.rs.v1beta1.KanidmSpecGatewayRulesFiltersRequestMirrorBackendRef");
        };
        "fraction" = mkOption {
          description = "Fraction represents the fraction of requests that should be\nmirrored to BackendRef.\n\nOnly one of Fraction or Percent may be specified. If neither field\nis specified, 100% of requests will be mirrored.";
          type = (
            types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecGatewayRulesFiltersRequestMirrorFraction")
          );
        };
        "percent" = mkOption {
          description = "Percent represents the percentage of requests that should be\nmirrored to BackendRef. Its minimum value is 0 (indicating 0% of\nrequests) and its maximum value is 100 (indicating 100% of requests).\n\nOnly one of Fraction or Percent may be specified. If neither field\nis specified, 100% of requests will be mirrored.";
          type = (types.nullOr types.int);
        };
      };

      config = {
        "fraction" = mkOverride 1002 null;
        "percent" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecGatewayRulesFiltersRequestMirrorBackendRef" = {

      options = {
        "group" = mkOption {
          description = "Group is the group of the referent. For example, \"gateway.networking.k8s.io\".\nWhen unspecified or empty string, core API group is inferred.";
          type = (types.nullOr types.str);
        };
        "kind" = mkOption {
          description = "Kind is the Kubernetes resource kind of the referent. For example\n\"Service\".\n\nDefaults to \"Service\" when not specified.\n\nExternalName services can refer to CNAME DNS records that may live\noutside of the cluster and as such are difficult to reason about in\nterms of conformance. They also may not be safe to forward to (see\nCVE-2021-25740 for more information). Implementations SHOULD NOT\nsupport ExternalName Services.\n\nSupport: Core (Services with a type other than ExternalName)\n\nSupport: Implementation-specific (Services with type ExternalName)";
          type = (types.nullOr types.str);
        };
        "name" = mkOption {
          description = "Name is the name of the referent.";
          type = types.str;
        };
        "namespace" = mkOption {
          description = "Namespace is the namespace of the backend. When unspecified, the local\nnamespace is inferred.\n\nNote that when a namespace different than the local namespace is specified,\na ReferenceGrant object is required in the referent namespace to allow that\nnamespace's owner to accept the reference. See the ReferenceGrant\ndocumentation for details.\n\nSupport: Core";
          type = (types.nullOr types.str);
        };
        "port" = mkOption {
          description = "Port specifies the destination port number to use for this resource.\nPort is required when the referent is a Kubernetes Service. In this\ncase, the port number is the service port number, not the target port.\nFor other resources, destination port might be derived from the referent\nresource or this field.";
          type = (types.nullOr types.int);
        };
      };

      config = {
        "group" = mkOverride 1002 null;
        "kind" = mkOverride 1002 null;
        "namespace" = mkOverride 1002 null;
        "port" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecGatewayRulesFiltersRequestMirrorFraction" = {

      options = {
        "denominator" = mkOption {
          description = "";
          type = (types.nullOr types.int);
        };
        "numerator" = mkOption {
          description = "";
          type = types.int;
        };
      };

      config = {
        "denominator" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecGatewayRulesFiltersRequestRedirect" = {

      options = {
        "hostname" = mkOption {
          description = "Hostname is the hostname to be used in the value of the `Location`\nheader in the response.\nWhen empty, the hostname in the `Host` header of the request is used.\n\nSupport: Core";
          type = (types.nullOr types.str);
        };
        "path" = mkOption {
          description = "Path defines parameters used to modify the path of the incoming request.\nThe modified path is then used to construct the `Location` header. When\nempty, the request path is used as-is.\n\nSupport: Extended";
          type = (
            types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecGatewayRulesFiltersRequestRedirectPath")
          );
        };
        "port" = mkOption {
          description = "Port is the port to be used in the value of the `Location`\nheader in the response.\n\nIf no port is specified, the redirect port MUST be derived using the\nfollowing rules:\n\n* If redirect scheme is not-empty, the redirect port MUST be the well-known\n  port associated with the redirect scheme. Specifically \"http\" to port 80\n  and \"https\" to port 443. If the redirect scheme does not have a\n  well-known port, the listener port of the Gateway SHOULD be used.\n* If redirect scheme is empty, the redirect port MUST be the Gateway\n  Listener port.\n\nImplementations SHOULD NOT add the port number in the 'Location'\nheader in the following cases:\n\n* A Location header that will use HTTP (whether that is determined via\n  the Listener protocol or the Scheme field) _and_ use port 80.\n* A Location header that will use HTTPS (whether that is determined via\n  the Listener protocol or the Scheme field) _and_ use port 443.\n\nSupport: Extended";
          type = (types.nullOr types.int);
        };
        "scheme" = mkOption {
          description = "Scheme is the scheme to be used in the value of the `Location` header in\nthe response. When empty, the scheme of the request is used.\n\nScheme redirects can affect the port of the redirect, for more information,\nrefer to the documentation for the port field of this filter.\n\nNote that values may be added to this enum, implementations\nmust ensure that unknown values will not cause a crash.\n\nUnknown values here must result in the implementation setting the\nAccepted Condition for the Route to `status: False`, with a\nReason of `UnsupportedValue`.\n\nSupport: Extended";
          type = (
            types.nullOr (
              types.enum [
                "http"
                "https"
                null
              ]
            )
          );
        };
        "statusCode" = mkOption {
          description = "StatusCode is the HTTP status code to be used in response.\n\nNote that values may be added to this enum, implementations\nmust ensure that unknown values will not cause a crash.\n\nUnknown values here must result in the implementation setting the\nAccepted Condition for the Route to `status: False`, with a\nReason of `UnsupportedValue`.\n\nSupport: Core";
          type = (types.nullOr types.int);
        };
      };

      config = {
        "hostname" = mkOverride 1002 null;
        "path" = mkOverride 1002 null;
        "port" = mkOverride 1002 null;
        "scheme" = mkOverride 1002 null;
        "statusCode" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecGatewayRulesFiltersRequestRedirectPath" = {

      options = {
        "replaceFullPath" = mkOption {
          description = "ReplaceFullPath specifies the value with which to replace the full path\nof a request during a rewrite or redirect.";
          type = (types.nullOr types.str);
        };
        "replacePrefixMatch" = mkOption {
          description = "ReplacePrefixMatch specifies the value with which to replace the prefix\nmatch of a request during a rewrite or redirect. For example, a request\nto \"/foo/bar\" with a prefix match of \"/foo\" and a ReplacePrefixMatch\nof \"/xyz\" would be modified to \"/xyz/bar\".\n\nNote that this matches the behavior of the PathPrefix match type. This\nmatches full path elements. A path element refers to the list of labels\nin the path split by the `/` separator. When specified, a trailing `/` is\nignored. For example, the paths `/abc`, `/abc/`, and `/abc/def` would all\nmatch the prefix `/abc`, but the path `/abcd` would not.\n\nReplacePrefixMatch is only compatible with a `PathPrefix` HTTPRouteMatch.\nUsing any other HTTPRouteMatch type on the same HTTPRouteRule will result in\nthe implementation setting the Accepted Condition for the Route to `status: False`.\n\nRequest Path | Prefix Match | Replace Prefix | Modified Path";
          type = (types.nullOr types.str);
        };
        "type" = mkOption {
          description = "Type defines the type of path modifier. Additional types may be\nadded in a future release of the API.\n\nNote that values may be added to this enum, implementations\nmust ensure that unknown values will not cause a crash.\n\nUnknown values here must result in the implementation setting the\nAccepted Condition for the Route to `status: False`, with a\nReason of `UnsupportedValue`.";
          type = (
            types.enum [
              "ReplaceFullPath"
              "ReplacePrefixMatch"
            ]
          );
        };
      };

      config = {
        "replaceFullPath" = mkOverride 1002 null;
        "replacePrefixMatch" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecGatewayRulesFiltersResponseHeaderModifier" = {

      options = {
        "add" = mkOption {
          description = "Add adds the given header(s) (name, value) to the request\nbefore the action. It appends to any existing values associated\nwith the header name.\n\nInput:\n  GET /foo HTTP/1.1\n  my-header: foo\n\nConfig:\n  add:\n  - name: \"my-header\"\n    value: \"bar,baz\"\n\nOutput:\n  GET /foo HTTP/1.1\n  my-header: foo,bar,baz";
          type = (
            types.nullOr (
              coerceAttrsOfSubmodulesToListByKey
                "kaniop.rs.v1beta1.KanidmSpecGatewayRulesFiltersResponseHeaderModifierAdd"
                "name"
                [ ]
            )
          );
          apply = attrsToList;
        };
        "remove" = mkOption {
          description = "Remove the given header(s) from the HTTP request before the action. The\nvalue of Remove is a list of HTTP header names. Note that the header\nnames are case-insensitive (see\n<https://datatracker.ietf.org/doc/html/rfc2616#section-4.2).>\n\nInput:\n  GET /foo HTTP/1.1\n  my-header1: foo\n  my-header2: bar\n  my-header3: baz\n\nConfig:\n  remove: [\"my-header1\", \"my-header3\"]\n\nOutput:\n  GET /foo HTTP/1.1\n  my-header2: bar";
          type = (types.nullOr (types.listOf types.str));
        };
        "set" = mkOption {
          description = "Set overwrites the request with the given header (name, value)\nbefore the action.\n\nInput:\n  GET /foo HTTP/1.1\n  my-header: foo\n\nConfig:\n  set:\n  - name: \"my-header\"\n    value: \"bar\"\n\nOutput:\n  GET /foo HTTP/1.1\n  my-header: bar";
          type = (
            types.nullOr (
              coerceAttrsOfSubmodulesToListByKey
                "kaniop.rs.v1beta1.KanidmSpecGatewayRulesFiltersResponseHeaderModifierSet"
                "name"
                [ ]
            )
          );
          apply = attrsToList;
        };
      };

      config = {
        "add" = mkOverride 1002 null;
        "remove" = mkOverride 1002 null;
        "set" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecGatewayRulesFiltersResponseHeaderModifierAdd" = {

      options = {
        "name" = mkOption {
          description = "Name is the name of the HTTP Header to be matched. Name matching MUST be\ncase-insensitive. (See <https://tools.ietf.org/html/rfc7230#section-3.2).>\n\nIf multiple entries specify equivalent header names, the first entry with\nan equivalent name MUST be considered for a match. Subsequent entries\nwith an equivalent header name MUST be ignored. Due to the\ncase-insensitivity of header names, \"foo\" and \"Foo\" are considered\nequivalent.";
          type = types.str;
        };
        "value" = mkOption {
          description = "Value is the value of HTTP Header to be matched.";
          type = types.str;
        };
      };

      config = { };

    };
    "kaniop.rs.v1beta1.KanidmSpecGatewayRulesFiltersResponseHeaderModifierSet" = {

      options = {
        "name" = mkOption {
          description = "Name is the name of the HTTP Header to be matched. Name matching MUST be\ncase-insensitive. (See <https://tools.ietf.org/html/rfc7230#section-3.2).>\n\nIf multiple entries specify equivalent header names, the first entry with\nan equivalent name MUST be considered for a match. Subsequent entries\nwith an equivalent header name MUST be ignored. Due to the\ncase-insensitivity of header names, \"foo\" and \"Foo\" are considered\nequivalent.";
          type = types.str;
        };
        "value" = mkOption {
          description = "Value is the value of HTTP Header to be matched.";
          type = types.str;
        };
      };

      config = { };

    };
    "kaniop.rs.v1beta1.KanidmSpecGatewayRulesFiltersUrlRewrite" = {

      options = {
        "hostname" = mkOption {
          description = "Hostname is the value to be used to replace the Host header value during\nforwarding.\n\nSupport: Extended";
          type = (types.nullOr types.str);
        };
        "path" = mkOption {
          description = "Path defines a path rewrite.\n\nSupport: Extended";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecGatewayRulesFiltersUrlRewritePath"));
        };
      };

      config = {
        "hostname" = mkOverride 1002 null;
        "path" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecGatewayRulesFiltersUrlRewritePath" = {

      options = {
        "replaceFullPath" = mkOption {
          description = "ReplaceFullPath specifies the value with which to replace the full path\nof a request during a rewrite or redirect.";
          type = (types.nullOr types.str);
        };
        "replacePrefixMatch" = mkOption {
          description = "ReplacePrefixMatch specifies the value with which to replace the prefix\nmatch of a request during a rewrite or redirect. For example, a request\nto \"/foo/bar\" with a prefix match of \"/foo\" and a ReplacePrefixMatch\nof \"/xyz\" would be modified to \"/xyz/bar\".\n\nNote that this matches the behavior of the PathPrefix match type. This\nmatches full path elements. A path element refers to the list of labels\nin the path split by the `/` separator. When specified, a trailing `/` is\nignored. For example, the paths `/abc`, `/abc/`, and `/abc/def` would all\nmatch the prefix `/abc`, but the path `/abcd` would not.\n\nReplacePrefixMatch is only compatible with a `PathPrefix` HTTPRouteMatch.\nUsing any other HTTPRouteMatch type on the same HTTPRouteRule will result in\nthe implementation setting the Accepted Condition for the Route to `status: False`.\n\nRequest Path | Prefix Match | Replace Prefix | Modified Path";
          type = (types.nullOr types.str);
        };
        "type" = mkOption {
          description = "Type defines the type of path modifier. Additional types may be\nadded in a future release of the API.\n\nNote that values may be added to this enum, implementations\nmust ensure that unknown values will not cause a crash.\n\nUnknown values here must result in the implementation setting the\nAccepted Condition for the Route to `status: False`, with a\nReason of `UnsupportedValue`.";
          type = (
            types.enum [
              "ReplaceFullPath"
              "ReplacePrefixMatch"
            ]
          );
        };
      };

      config = {
        "replaceFullPath" = mkOverride 1002 null;
        "replacePrefixMatch" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecGatewayRulesMatches" = {

      options = {
        "headers" = mkOption {
          description = "Headers specifies HTTP request header matchers. Multiple match values are\nANDed together, meaning, a request must match all the specified headers\nto select the route.";
          type = (
            types.nullOr (
              coerceAttrsOfSubmodulesToListByKey "kaniop.rs.v1beta1.KanidmSpecGatewayRulesMatchesHeaders" "name"
                [ ]
            )
          );
          apply = attrsToList;
        };
        "method" = mkOption {
          description = "Method specifies HTTP method matcher.\nWhen specified, this route will be matched only if the request has the\nspecified method.\n\nSupport: Extended";
          type = (
            types.nullOr (
              types.enum [
                "GET"
                "HEAD"
                "POST"
                "PUT"
                "DELETE"
                "CONNECT"
                "OPTIONS"
                "TRACE"
                "PATCH"
                null
              ]
            )
          );
        };
        "path" = mkOption {
          description = "Path specifies a HTTP request path matcher. If this field is not\nspecified, a default prefix match on the \"/\" path is provided.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecGatewayRulesMatchesPath"));
        };
        "queryParams" = mkOption {
          description = "QueryParams specifies HTTP query parameter matchers. Multiple match\nvalues are ANDed together, meaning, a request must match all the\nspecified query parameters to select the route.\n\nSupport: Extended";
          type = (
            types.nullOr (
              coerceAttrsOfSubmodulesToListByKey "kaniop.rs.v1beta1.KanidmSpecGatewayRulesMatchesQueryParams"
                "name"
                [ ]
            )
          );
          apply = attrsToList;
        };
      };

      config = {
        "headers" = mkOverride 1002 null;
        "method" = mkOverride 1002 null;
        "path" = mkOverride 1002 null;
        "queryParams" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecGatewayRulesMatchesHeaders" = {

      options = {
        "name" = mkOption {
          description = "Name is the name of the HTTP Header to be matched. Name matching MUST be\ncase-insensitive. (See <https://tools.ietf.org/html/rfc7230#section-3.2).>\n\nIf multiple entries specify equivalent header names, only the first\nentry with an equivalent name MUST be considered for a match. Subsequent\nentries with an equivalent header name MUST be ignored. Due to the\ncase-insensitivity of header names, \"foo\" and \"Foo\" are considered\nequivalent.\n\nWhen a header is repeated in an HTTP request, it is\nimplementation-specific behavior as to how this is represented.\nGenerally, proxies should follow the guidance from the RFC:\n<https://www.rfc-editor.org/rfc/rfc7230.html#section-3.2.2> regarding\nprocessing a repeated header, with special handling for \"Set-Cookie\".";
          type = types.str;
        };
        "type" = mkOption {
          description = "Type specifies how to match against the value of the header.\n\nSupport: Core (Exact)\n\nSupport: Implementation-specific (RegularExpression)\n\nSince RegularExpression HeaderMatchType has implementation-specific\nconformance, implementations can support POSIX, PCRE or any other dialects\nof regular expressions. Please read the implementation's documentation to\ndetermine the supported dialect.";
          type = (
            types.nullOr (
              types.enum [
                "Exact"
                "RegularExpression"
                null
              ]
            )
          );
        };
        "value" = mkOption {
          description = "Value is the value of HTTP Header to be matched.";
          type = types.str;
        };
      };

      config = {
        "type" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecGatewayRulesMatchesPath" = {

      options = {
        "type" = mkOption {
          description = "Type specifies how to match against the path Value.\n\nSupport: Core (Exact, PathPrefix)\n\nSupport: Implementation-specific (RegularExpression)";
          type = (
            types.nullOr (
              types.enum [
                "Exact"
                "PathPrefix"
                "RegularExpression"
                null
              ]
            )
          );
        };
        "value" = mkOption {
          description = "Value of the HTTP path to match against.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "type" = mkOverride 1002 null;
        "value" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecGatewayRulesMatchesQueryParams" = {

      options = {
        "name" = mkOption {
          description = "Name is the name of the HTTP query param to be matched. This must be an\nexact string match. (See\n<https://tools.ietf.org/html/rfc7230#section-2.7.3).>\n\nIf multiple entries specify equivalent query param names, only the first\nentry with an equivalent name MUST be considered for a match. Subsequent\nentries with an equivalent query param name MUST be ignored.\n\nIf a query param is repeated in an HTTP request, the behavior is\npurposely left undefined, since different data planes have different\ncapabilities. However, it is *recommended* that implementations should\nmatch against the first value of the param if the data plane supports it,\nas this behavior is expected in other load balancing contexts outside of\nthe Gateway API.\n\nUsers SHOULD NOT route traffic based on repeated query params to guard\nthemselves against potential differences in the implementations.";
          type = types.str;
        };
        "type" = mkOption {
          description = "Type specifies how to match against the value of the query parameter.\n\nSupport: Extended (Exact)\n\nSupport: Implementation-specific (RegularExpression)\n\nSince RegularExpression QueryParamMatchType has Implementation-specific\nconformance, implementations can support POSIX, PCRE or any other\ndialects of regular expressions. Please read the implementation's\ndocumentation to determine the supported dialect.";
          type = (
            types.nullOr (
              types.enum [
                "Exact"
                "RegularExpression"
                null
              ]
            )
          );
        };
        "value" = mkOption {
          description = "Value is the value of HTTP query param to be matched.";
          type = types.str;
        };
      };

      config = {
        "type" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecGatewayRulesTimeouts" = {

      options = {
        "backendRequest" = mkOption {
          description = "BackendRequest specifies a timeout for an individual request from the gateway\nto a backend. This covers the time from when the request first starts being\nsent from the gateway to when the full response has been received from the backend.\n\nSetting a timeout to the zero duration (e.g. \"0s\") SHOULD disable the timeout\ncompletely. Implementations that cannot completely disable the timeout MUST\ninstead interpret the zero duration as the longest possible value to which\nthe timeout can be set.\n\nAn entire client HTTP transaction with a gateway, covered by the Request timeout,\nmay result in more than one call from the gateway to the destination backend,\nfor example, if automatic retries are supported.\n\nThe value of BackendRequest must be a Gateway API Duration string as defined by\nGEP-2257.  When this field is unspecified, its behavior is implementation-specific;\nwhen specified, the value of BackendRequest must be no more than the value of the\nRequest timeout (since the Request timeout encompasses the BackendRequest timeout).\n\nSupport: Extended";
          type = (types.nullOr types.str);
        };
        "request" = mkOption {
          description = "Request specifies the maximum duration for a gateway to respond to an HTTP request.\nIf the gateway has not been able to respond before this deadline is met, the gateway\nMUST return a timeout error.\n\nFor example, setting the `rules.timeouts.request` field to the value `10s` in an\n`HTTPRoute` will cause a timeout if a client request is taking longer than 10 seconds\nto complete.\n\nSetting a timeout to the zero duration (e.g. \"0s\") SHOULD disable the timeout\ncompletely. Implementations that cannot completely disable the timeout MUST\ninstead interpret the zero duration as the longest possible value to which\nthe timeout can be set.\n\nThis timeout is intended to cover as close to the whole request-response transaction\nas possible although an implementation MAY choose to start the timeout after the entire\nrequest stream has been received instead of immediately after the transaction is\ninitiated by the client.\n\nThe value of Request is a Gateway API Duration string as defined by GEP-2257. When this\nfield is unspecified, request timeout behavior is implementation-specific.\n\nSupport: Extended";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "backendRequest" = mkOverride 1002 null;
        "request" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecGroupNamespaceSelector" = {

      options = {
        "matchExpressions" = mkOption {
          description = "matchExpressions is a list of label selector requirements. The requirements are ANDed.";
          type = (
            types.nullOr (
              types.listOf (submoduleOf "kaniop.rs.v1beta1.KanidmSpecGroupNamespaceSelectorMatchExpressions")
            )
          );
        };
        "matchLabels" = mkOption {
          description = "matchLabels is a map of {key,value} pairs. A single {key,value} in the matchLabels map is equivalent to an element of matchExpressions, whose key field is \"key\", the operator is \"In\", and the values array contains only \"value\". The requirements are ANDed.";
          type = (types.nullOr (types.attrsOf types.str));
        };
      };

      config = {
        "matchExpressions" = mkOverride 1002 null;
        "matchLabels" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecGroupNamespaceSelectorMatchExpressions" = {

      options = {
        "key" = mkOption {
          description = "key is the label key that the selector applies to.";
          type = types.str;
        };
        "operator" = mkOption {
          description = "operator represents a key's relationship to a set of values. Valid operators are In, NotIn, Exists and DoesNotExist.";
          type = types.str;
        };
        "values" = mkOption {
          description = "values is an array of string values. If the operator is In or NotIn, the values array must be non-empty. If the operator is Exists or DoesNotExist, the values array must be empty. This array is replaced during a strategic merge patch.";
          type = (types.nullOr (types.listOf types.str));
        };
      };

      config = {
        "values" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecHostAliases" = {

      options = {
        "hostnames" = mkOption {
          description = "Hostnames for the above IP address.";
          type = (types.nullOr (types.listOf types.str));
        };
        "ip" = mkOption {
          description = "IP address of the host file entry.";
          type = types.str;
        };
      };

      config = {
        "hostnames" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecIngress" = {

      options = {
        "annotations" = mkOption {
          description = "Annotations is an unstructured key value map stored with a resource that may be set by\nexternal tools to store and retrieve arbitrary metadata. They are not queryable and should\nbe preserved when modifying objects.\nMore info: https://kubernetes.io/docs/concepts/overview/working-with-objects/annotations";
          type = (types.nullOr (types.attrsOf types.str));
        };
        "extraTlsHosts" = mkOption {
          description = "Additional Subject Alternative Names (SANs) to include in the TLS certificate.\nThe main domain from the Kanidm spec is automatically included.\nThis does not add additional hosts to the ingress resource, only certificate SANs.";
          type = (types.nullOr (types.listOf types.str));
        };
        "ingressClassName" = mkOption {
          description = "ingressClassName is the name of an IngressClass cluster resource. Ingress controller\nimplementations use this field to know whether they should be serving this Ingress resource,\nby a transitive connection (controller -\\> IngressClass -\\> Ingress resource). Although the\n`kubernetes.io/ingress.class` annotation (simple constant name) was never formally defined,\nit was widely supported by Ingress controllers to create a direct binding between Ingress\ncontroller and Ingress resources. Newly created Ingress resources should prefer using the\nfield. However, even though the annotation is officially deprecated, for backwards\ncompatibility reasons, ingress controllers should still honor that annotation if present.";
          type = (types.nullOr types.str);
        };
        "tlsSecretName" = mkOption {
          description = "Defines the name of the secret that contains the TLS private key and certificate for the\nserver. If not defined, the default will be the Kanidm name appended with `-tls`.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "annotations" = mkOverride 1002 null;
        "extraTlsHosts" = mkOverride 1002 null;
        "ingressClassName" = mkOverride 1002 null;
        "tlsSecretName" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecInitContainers" = {

      options = {
        "args" = mkOption {
          description = "Arguments to the entrypoint. The container image's CMD is used if this is not provided. Variable references $(VAR_NAME) are expanded using the container's environment. If a variable cannot be resolved, the reference in the input string will be unchanged. Double $$ are reduced to a single $, which allows for escaping the $(VAR_NAME) syntax: i.e. \"$$(VAR_NAME)\" will produce the string literal \"$(VAR_NAME)\". Escaped references will never be expanded, regardless of whether the variable exists or not. Cannot be updated. More info: https://kubernetes.io/docs/tasks/inject-data-application/define-command-argument-container/#running-a-command-in-a-shell";
          type = (types.nullOr (types.listOf types.str));
        };
        "command" = mkOption {
          description = "Entrypoint array. Not executed within a shell. The container image's ENTRYPOINT is used if this is not provided. Variable references $(VAR_NAME) are expanded using the container's environment. If a variable cannot be resolved, the reference in the input string will be unchanged. Double $$ are reduced to a single $, which allows for escaping the $(VAR_NAME) syntax: i.e. \"$$(VAR_NAME)\" will produce the string literal \"$(VAR_NAME)\". Escaped references will never be expanded, regardless of whether the variable exists or not. Cannot be updated. More info: https://kubernetes.io/docs/tasks/inject-data-application/define-command-argument-container/#running-a-command-in-a-shell";
          type = (types.nullOr (types.listOf types.str));
        };
        "env" = mkOption {
          description = "List of environment variables to set in the container. Cannot be updated.";
          type = (
            types.nullOr (
              coerceAttrsOfSubmodulesToListByKey "kaniop.rs.v1beta1.KanidmSpecInitContainersEnv" "name" [ ]
            )
          );
          apply = attrsToList;
        };
        "envFrom" = mkOption {
          description = "List of sources to populate environment variables in the container. The keys defined within a source must be a C_IDENTIFIER. All invalid keys will be reported as an event when the container is starting. When a key exists in multiple sources, the value associated with the last source will take precedence. Values defined by an Env with a duplicate key will take precedence. Cannot be updated.";
          type = (
            types.nullOr (types.listOf (submoduleOf "kaniop.rs.v1beta1.KanidmSpecInitContainersEnvFrom"))
          );
        };
        "image" = mkOption {
          description = "Container image name. More info: https://kubernetes.io/docs/concepts/containers/images This field is optional to allow higher level config management to default or override container images in workload controllers like Deployments and StatefulSets.";
          type = (types.nullOr types.str);
        };
        "imagePullPolicy" = mkOption {
          description = "Image pull policy. One of Always, Never, IfNotPresent. Defaults to Always if :latest tag is specified, or IfNotPresent otherwise. Cannot be updated. More info: https://kubernetes.io/docs/concepts/containers/images#updating-images";
          type = (types.nullOr types.str);
        };
        "lifecycle" = mkOption {
          description = "Actions that the management system should take in response to container lifecycle events. Cannot be updated.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecInitContainersLifecycle"));
        };
        "livenessProbe" = mkOption {
          description = "Periodic probe of container liveness. Container will be restarted if the probe fails. Cannot be updated. More info: https://kubernetes.io/docs/concepts/workloads/pods/pod-lifecycle#container-probes";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecInitContainersLivenessProbe"));
        };
        "name" = mkOption {
          description = "Name of the container specified as a DNS_LABEL. Each container in a pod must have a unique name (DNS_LABEL). Cannot be updated.";
          type = types.str;
        };
        "ports" = mkOption {
          description = "List of ports to expose from the container. Not specifying a port here DOES NOT prevent that port from being exposed. Any port which is listening on the default \"0.0.0.0\" address inside a container will be accessible from the network. Modifying this array with strategic merge patch may corrupt the data. For more information See https://github.com/kubernetes/kubernetes/issues/108255. Cannot be updated.";
          type = (
            types.nullOr (
              coerceAttrsOfSubmodulesToListByKey "kaniop.rs.v1beta1.KanidmSpecInitContainersPorts" "name" [ ]
            )
          );
          apply = attrsToList;
        };
        "readinessProbe" = mkOption {
          description = "Periodic probe of container service readiness. Container will be removed from service endpoints if the probe fails. Cannot be updated. More info: https://kubernetes.io/docs/concepts/workloads/pods/pod-lifecycle#container-probes";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecInitContainersReadinessProbe"));
        };
        "resizePolicy" = mkOption {
          description = "Resources resize policy for the container.";
          type = (
            types.nullOr (types.listOf (submoduleOf "kaniop.rs.v1beta1.KanidmSpecInitContainersResizePolicy"))
          );
        };
        "resources" = mkOption {
          description = "Compute Resources required by this container. Cannot be updated. More info: https://kubernetes.io/docs/concepts/configuration/manage-resources-containers/";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecInitContainersResources"));
        };
        "restartPolicy" = mkOption {
          description = "RestartPolicy defines the restart behavior of individual containers in a pod. This field may only be set for init containers, and the only allowed value is \"Always\". For non-init containers or when this field is not specified, the restart behavior is defined by the Pod's restart policy and the container type. Setting the RestartPolicy as \"Always\" for the init container will have the following effect: this init container will be continually restarted on exit until all regular containers have terminated. Once all regular containers have completed, all init containers with restartPolicy \"Always\" will be shut down. This lifecycle differs from normal init containers and is often referred to as a \"sidecar\" container. Although this init container still starts in the init container sequence, it does not wait for the container to complete before proceeding to the next init container. Instead, the next init container starts immediately after this init container is started, or after any startupProbe has successfully completed.";
          type = (types.nullOr types.str);
        };
        "securityContext" = mkOption {
          description = "SecurityContext defines the security options the container should be run with. If set, the fields of SecurityContext override the equivalent fields of PodSecurityContext. More info: https://kubernetes.io/docs/tasks/configure-pod-container/security-context/";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecInitContainersSecurityContext"));
        };
        "startupProbe" = mkOption {
          description = "StartupProbe indicates that the Pod has successfully initialized. If specified, no other probes are executed until this completes successfully. If this probe fails, the Pod will be restarted, just as if the livenessProbe failed. This can be used to provide different probe parameters at the beginning of a Pod's lifecycle, when it might take a long time to load data or warm a cache, than during steady-state operation. This cannot be updated. More info: https://kubernetes.io/docs/concepts/workloads/pods/pod-lifecycle#container-probes";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecInitContainersStartupProbe"));
        };
        "stdin" = mkOption {
          description = "Whether this container should allocate a buffer for stdin in the container runtime. If this is not set, reads from stdin in the container will always result in EOF. Default is false.";
          type = (types.nullOr types.bool);
        };
        "stdinOnce" = mkOption {
          description = "Whether the container runtime should close the stdin channel after it has been opened by a single attach. When stdin is true the stdin stream will remain open across multiple attach sessions. If stdinOnce is set to true, stdin is opened on container start, is empty until the first client attaches to stdin, and then remains open and accepts data until the client disconnects, at which time stdin is closed and remains closed until the container is restarted. If this flag is false, a container processes that reads from stdin will never receive an EOF. Default is false";
          type = (types.nullOr types.bool);
        };
        "terminationMessagePath" = mkOption {
          description = "Optional: Path at which the file to which the container's termination message will be written is mounted into the container's filesystem. Message written is intended to be brief final status, such as an assertion failure message. Will be truncated by the node if greater than 4096 bytes. The total message length across all containers will be limited to 12kb. Defaults to /dev/termination-log. Cannot be updated.";
          type = (types.nullOr types.str);
        };
        "terminationMessagePolicy" = mkOption {
          description = "Indicate how the termination message should be populated. File will use the contents of terminationMessagePath to populate the container status message on both success and failure. FallbackToLogsOnError will use the last chunk of container log output if the termination message file is empty and the container exited with an error. The log output is limited to 2048 bytes or 80 lines, whichever is smaller. Defaults to File. Cannot be updated.";
          type = (types.nullOr types.str);
        };
        "tty" = mkOption {
          description = "Whether this container should allocate a TTY for itself, also requires 'stdin' to be true. Default is false.";
          type = (types.nullOr types.bool);
        };
        "volumeDevices" = mkOption {
          description = "volumeDevices is the list of block devices to be used by the container.";
          type = (
            types.nullOr (
              coerceAttrsOfSubmodulesToListByKey "kaniop.rs.v1beta1.KanidmSpecInitContainersVolumeDevices" "name"
                [ ]
            )
          );
          apply = attrsToList;
        };
        "volumeMounts" = mkOption {
          description = "Pod volumes to mount into the container's filesystem. Cannot be updated.";
          type = (
            types.nullOr (
              coerceAttrsOfSubmodulesToListByKey "kaniop.rs.v1beta1.KanidmSpecInitContainersVolumeMounts" "name"
                [ ]
            )
          );
          apply = attrsToList;
        };
        "workingDir" = mkOption {
          description = "Container's working directory. If not specified, the container runtime's default will be used, which might be configured in the container image. Cannot be updated.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "args" = mkOverride 1002 null;
        "command" = mkOverride 1002 null;
        "env" = mkOverride 1002 null;
        "envFrom" = mkOverride 1002 null;
        "image" = mkOverride 1002 null;
        "imagePullPolicy" = mkOverride 1002 null;
        "lifecycle" = mkOverride 1002 null;
        "livenessProbe" = mkOverride 1002 null;
        "ports" = mkOverride 1002 null;
        "readinessProbe" = mkOverride 1002 null;
        "resizePolicy" = mkOverride 1002 null;
        "resources" = mkOverride 1002 null;
        "restartPolicy" = mkOverride 1002 null;
        "securityContext" = mkOverride 1002 null;
        "startupProbe" = mkOverride 1002 null;
        "stdin" = mkOverride 1002 null;
        "stdinOnce" = mkOverride 1002 null;
        "terminationMessagePath" = mkOverride 1002 null;
        "terminationMessagePolicy" = mkOverride 1002 null;
        "tty" = mkOverride 1002 null;
        "volumeDevices" = mkOverride 1002 null;
        "volumeMounts" = mkOverride 1002 null;
        "workingDir" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecInitContainersEnv" = {

      options = {
        "name" = mkOption {
          description = "Name of the environment variable. Must be a C_IDENTIFIER.";
          type = types.str;
        };
        "value" = mkOption {
          description = "Variable references $(VAR_NAME) are expanded using the previously defined environment variables in the container and any service environment variables. If a variable cannot be resolved, the reference in the input string will be unchanged. Double $$ are reduced to a single $, which allows for escaping the $(VAR_NAME) syntax: i.e. \"$$(VAR_NAME)\" will produce the string literal \"$(VAR_NAME)\". Escaped references will never be expanded, regardless of whether the variable exists or not. Defaults to \"\".";
          type = (types.nullOr types.str);
        };
        "valueFrom" = mkOption {
          description = "Source for the environment variable's value. Cannot be used if value is not empty.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecInitContainersEnvValueFrom"));
        };
      };

      config = {
        "value" = mkOverride 1002 null;
        "valueFrom" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecInitContainersEnvFrom" = {

      options = {
        "configMapRef" = mkOption {
          description = "The ConfigMap to select from";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecInitContainersEnvFromConfigMapRef"));
        };
        "prefix" = mkOption {
          description = "An optional identifier to prepend to each key in the ConfigMap. Must be a C_IDENTIFIER.";
          type = (types.nullOr types.str);
        };
        "secretRef" = mkOption {
          description = "The Secret to select from";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecInitContainersEnvFromSecretRef"));
        };
      };

      config = {
        "configMapRef" = mkOverride 1002 null;
        "prefix" = mkOverride 1002 null;
        "secretRef" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecInitContainersEnvFromConfigMapRef" = {

      options = {
        "name" = mkOption {
          description = "Name of the referent. This field is effectively required, but due to backwards compatibility is allowed to be empty. Instances of this type with an empty value here are almost certainly wrong. More info: https://kubernetes.io/docs/concepts/overview/working-with-objects/names/#names";
          type = types.str;
        };
        "optional" = mkOption {
          description = "Specify whether the ConfigMap must be defined";
          type = (types.nullOr types.bool);
        };
      };

      config = {
        "optional" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecInitContainersEnvFromSecretRef" = {

      options = {
        "name" = mkOption {
          description = "Name of the referent. This field is effectively required, but due to backwards compatibility is allowed to be empty. Instances of this type with an empty value here are almost certainly wrong. More info: https://kubernetes.io/docs/concepts/overview/working-with-objects/names/#names";
          type = types.str;
        };
        "optional" = mkOption {
          description = "Specify whether the Secret must be defined";
          type = (types.nullOr types.bool);
        };
      };

      config = {
        "optional" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecInitContainersEnvValueFrom" = {

      options = {
        "configMapKeyRef" = mkOption {
          description = "Selects a key of a ConfigMap.";
          type = (
            types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecInitContainersEnvValueFromConfigMapKeyRef")
          );
        };
        "fieldRef" = mkOption {
          description = "Selects a field of the pod: supports metadata.name, metadata.namespace, `metadata.labels['<KEY>']`, `metadata.annotations['<KEY>']`, spec.nodeName, spec.serviceAccountName, status.hostIP, status.podIP, status.podIPs.";
          type = (
            types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecInitContainersEnvValueFromFieldRef")
          );
        };
        "resourceFieldRef" = mkOption {
          description = "Selects a resource of the container: only resources limits and requests (limits.cpu, limits.memory, limits.ephemeral-storage, requests.cpu, requests.memory and requests.ephemeral-storage) are currently supported.";
          type = (
            types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecInitContainersEnvValueFromResourceFieldRef")
          );
        };
        "secretKeyRef" = mkOption {
          description = "Selects a key of a secret in the pod's namespace";
          type = (
            types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecInitContainersEnvValueFromSecretKeyRef")
          );
        };
      };

      config = {
        "configMapKeyRef" = mkOverride 1002 null;
        "fieldRef" = mkOverride 1002 null;
        "resourceFieldRef" = mkOverride 1002 null;
        "secretKeyRef" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecInitContainersEnvValueFromConfigMapKeyRef" = {

      options = {
        "key" = mkOption {
          description = "The key to select.";
          type = types.str;
        };
        "name" = mkOption {
          description = "Name of the referent. This field is effectively required, but due to backwards compatibility is allowed to be empty. Instances of this type with an empty value here are almost certainly wrong. More info: https://kubernetes.io/docs/concepts/overview/working-with-objects/names/#names";
          type = types.str;
        };
        "optional" = mkOption {
          description = "Specify whether the ConfigMap or its key must be defined";
          type = (types.nullOr types.bool);
        };
      };

      config = {
        "optional" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecInitContainersEnvValueFromFieldRef" = {

      options = {
        "apiVersion" = mkOption {
          description = "Version of the schema the FieldPath is written in terms of, defaults to \"v1\".";
          type = (types.nullOr types.str);
        };
        "fieldPath" = mkOption {
          description = "Path of the field to select in the specified API version.";
          type = types.str;
        };
      };

      config = {
        "apiVersion" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecInitContainersEnvValueFromResourceFieldRef" = {

      options = {
        "containerName" = mkOption {
          description = "Container name: required for volumes, optional for env vars";
          type = (types.nullOr types.str);
        };
        "divisor" = mkOption {
          description = "Specifies the output format of the exposed resources, defaults to \"1\"";
          type = (types.nullOr (types.either types.int types.str));
        };
        "resource" = mkOption {
          description = "Required: resource to select";
          type = types.str;
        };
      };

      config = {
        "containerName" = mkOverride 1002 null;
        "divisor" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecInitContainersEnvValueFromSecretKeyRef" = {

      options = {
        "key" = mkOption {
          description = "The key of the secret to select from.  Must be a valid secret key.";
          type = types.str;
        };
        "name" = mkOption {
          description = "Name of the referent. This field is effectively required, but due to backwards compatibility is allowed to be empty. Instances of this type with an empty value here are almost certainly wrong. More info: https://kubernetes.io/docs/concepts/overview/working-with-objects/names/#names";
          type = types.str;
        };
        "optional" = mkOption {
          description = "Specify whether the Secret or its key must be defined";
          type = (types.nullOr types.bool);
        };
      };

      config = {
        "optional" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecInitContainersLifecycle" = {

      options = {
        "postStart" = mkOption {
          description = "PostStart is called immediately after a container is created. If the handler fails, the container is terminated and restarted according to its restart policy. Other management of the container blocks until the hook completes. More info: https://kubernetes.io/docs/concepts/containers/container-lifecycle-hooks/#container-hooks";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecInitContainersLifecyclePostStart"));
        };
        "preStop" = mkOption {
          description = "PreStop is called immediately before a container is terminated due to an API request or management event such as liveness/startup probe failure, preemption, resource contention, etc. The handler is not called if the container crashes or exits. The Pod's termination grace period countdown begins before the PreStop hook is executed. Regardless of the outcome of the handler, the container will eventually terminate within the Pod's termination grace period (unless delayed by finalizers). Other management of the container blocks until the hook completes or until the termination grace period is reached. More info: https://kubernetes.io/docs/concepts/containers/container-lifecycle-hooks/#container-hooks";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecInitContainersLifecyclePreStop"));
        };
      };

      config = {
        "postStart" = mkOverride 1002 null;
        "preStop" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecInitContainersLifecyclePostStart" = {

      options = {
        "exec" = mkOption {
          description = "Exec specifies a command to execute in the container.";
          type = (
            types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecInitContainersLifecyclePostStartExec")
          );
        };
        "httpGet" = mkOption {
          description = "HTTPGet specifies an HTTP GET request to perform.";
          type = (
            types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecInitContainersLifecyclePostStartHttpGet")
          );
        };
        "sleep" = mkOption {
          description = "Sleep represents a duration that the container should sleep.";
          type = (
            types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecInitContainersLifecyclePostStartSleep")
          );
        };
        "tcpSocket" = mkOption {
          description = "Deprecated. TCPSocket is NOT supported as a LifecycleHandler and kept for backward compatibility. There is no validation of this field and lifecycle hooks will fail at runtime when it is specified.";
          type = (
            types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecInitContainersLifecyclePostStartTcpSocket")
          );
        };
      };

      config = {
        "exec" = mkOverride 1002 null;
        "httpGet" = mkOverride 1002 null;
        "sleep" = mkOverride 1002 null;
        "tcpSocket" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecInitContainersLifecyclePostStartExec" = {

      options = {
        "command" = mkOption {
          description = "Command is the command line to execute inside the container, the working directory for the command  is root ('/') in the container's filesystem. The command is simply exec'd, it is not run inside a shell, so traditional shell instructions ('|', etc) won't work. To use a shell, you need to explicitly call out to that shell. Exit status of 0 is treated as live/healthy and non-zero is unhealthy.";
          type = (types.nullOr (types.listOf types.str));
        };
      };

      config = {
        "command" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecInitContainersLifecyclePostStartHttpGet" = {

      options = {
        "host" = mkOption {
          description = "Host name to connect to, defaults to the pod IP. You probably want to set \"Host\" in httpHeaders instead.";
          type = (types.nullOr types.str);
        };
        "httpHeaders" = mkOption {
          description = "Custom headers to set in the request. HTTP allows repeated headers.";
          type = (
            types.nullOr (
              coerceAttrsOfSubmodulesToListByKey
                "kaniop.rs.v1beta1.KanidmSpecInitContainersLifecyclePostStartHttpGetHttpHeaders"
                "name"
                [ ]
            )
          );
          apply = attrsToList;
        };
        "path" = mkOption {
          description = "Path to access on the HTTP server.";
          type = (types.nullOr types.str);
        };
        "port" = mkOption {
          description = "Name or number of the port to access on the container. Number must be in the range 1 to 65535. Name must be an IANA_SVC_NAME.";
          type = (types.either types.int types.str);
        };
        "scheme" = mkOption {
          description = "Scheme to use for connecting to the host. Defaults to HTTP.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "host" = mkOverride 1002 null;
        "httpHeaders" = mkOverride 1002 null;
        "path" = mkOverride 1002 null;
        "scheme" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecInitContainersLifecyclePostStartHttpGetHttpHeaders" = {

      options = {
        "name" = mkOption {
          description = "The header field name. This will be canonicalized upon output, so case-variant names will be understood as the same header.";
          type = types.str;
        };
        "value" = mkOption {
          description = "The header field value";
          type = types.str;
        };
      };

      config = { };

    };
    "kaniop.rs.v1beta1.KanidmSpecInitContainersLifecyclePostStartSleep" = {

      options = {
        "seconds" = mkOption {
          description = "Seconds is the number of seconds to sleep.";
          type = types.int;
        };
      };

      config = { };

    };
    "kaniop.rs.v1beta1.KanidmSpecInitContainersLifecyclePostStartTcpSocket" = {

      options = {
        "host" = mkOption {
          description = "Optional: Host name to connect to, defaults to the pod IP.";
          type = (types.nullOr types.str);
        };
        "port" = mkOption {
          description = "Number or name of the port to access on the container. Number must be in the range 1 to 65535. Name must be an IANA_SVC_NAME.";
          type = (types.either types.int types.str);
        };
      };

      config = {
        "host" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecInitContainersLifecyclePreStop" = {

      options = {
        "exec" = mkOption {
          description = "Exec specifies a command to execute in the container.";
          type = (
            types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecInitContainersLifecyclePreStopExec")
          );
        };
        "httpGet" = mkOption {
          description = "HTTPGet specifies an HTTP GET request to perform.";
          type = (
            types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecInitContainersLifecyclePreStopHttpGet")
          );
        };
        "sleep" = mkOption {
          description = "Sleep represents a duration that the container should sleep.";
          type = (
            types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecInitContainersLifecyclePreStopSleep")
          );
        };
        "tcpSocket" = mkOption {
          description = "Deprecated. TCPSocket is NOT supported as a LifecycleHandler and kept for backward compatibility. There is no validation of this field and lifecycle hooks will fail at runtime when it is specified.";
          type = (
            types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecInitContainersLifecyclePreStopTcpSocket")
          );
        };
      };

      config = {
        "exec" = mkOverride 1002 null;
        "httpGet" = mkOverride 1002 null;
        "sleep" = mkOverride 1002 null;
        "tcpSocket" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecInitContainersLifecyclePreStopExec" = {

      options = {
        "command" = mkOption {
          description = "Command is the command line to execute inside the container, the working directory for the command  is root ('/') in the container's filesystem. The command is simply exec'd, it is not run inside a shell, so traditional shell instructions ('|', etc) won't work. To use a shell, you need to explicitly call out to that shell. Exit status of 0 is treated as live/healthy and non-zero is unhealthy.";
          type = (types.nullOr (types.listOf types.str));
        };
      };

      config = {
        "command" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecInitContainersLifecyclePreStopHttpGet" = {

      options = {
        "host" = mkOption {
          description = "Host name to connect to, defaults to the pod IP. You probably want to set \"Host\" in httpHeaders instead.";
          type = (types.nullOr types.str);
        };
        "httpHeaders" = mkOption {
          description = "Custom headers to set in the request. HTTP allows repeated headers.";
          type = (
            types.nullOr (
              coerceAttrsOfSubmodulesToListByKey
                "kaniop.rs.v1beta1.KanidmSpecInitContainersLifecyclePreStopHttpGetHttpHeaders"
                "name"
                [ ]
            )
          );
          apply = attrsToList;
        };
        "path" = mkOption {
          description = "Path to access on the HTTP server.";
          type = (types.nullOr types.str);
        };
        "port" = mkOption {
          description = "Name or number of the port to access on the container. Number must be in the range 1 to 65535. Name must be an IANA_SVC_NAME.";
          type = (types.either types.int types.str);
        };
        "scheme" = mkOption {
          description = "Scheme to use for connecting to the host. Defaults to HTTP.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "host" = mkOverride 1002 null;
        "httpHeaders" = mkOverride 1002 null;
        "path" = mkOverride 1002 null;
        "scheme" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecInitContainersLifecyclePreStopHttpGetHttpHeaders" = {

      options = {
        "name" = mkOption {
          description = "The header field name. This will be canonicalized upon output, so case-variant names will be understood as the same header.";
          type = types.str;
        };
        "value" = mkOption {
          description = "The header field value";
          type = types.str;
        };
      };

      config = { };

    };
    "kaniop.rs.v1beta1.KanidmSpecInitContainersLifecyclePreStopSleep" = {

      options = {
        "seconds" = mkOption {
          description = "Seconds is the number of seconds to sleep.";
          type = types.int;
        };
      };

      config = { };

    };
    "kaniop.rs.v1beta1.KanidmSpecInitContainersLifecyclePreStopTcpSocket" = {

      options = {
        "host" = mkOption {
          description = "Optional: Host name to connect to, defaults to the pod IP.";
          type = (types.nullOr types.str);
        };
        "port" = mkOption {
          description = "Number or name of the port to access on the container. Number must be in the range 1 to 65535. Name must be an IANA_SVC_NAME.";
          type = (types.either types.int types.str);
        };
      };

      config = {
        "host" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecInitContainersLivenessProbe" = {

      options = {
        "exec" = mkOption {
          description = "Exec specifies a command to execute in the container.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecInitContainersLivenessProbeExec"));
        };
        "failureThreshold" = mkOption {
          description = "Minimum consecutive failures for the probe to be considered failed after having succeeded. Defaults to 3. Minimum value is 1.";
          type = (types.nullOr types.int);
        };
        "grpc" = mkOption {
          description = "GRPC specifies a GRPC HealthCheckRequest.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecInitContainersLivenessProbeGrpc"));
        };
        "httpGet" = mkOption {
          description = "HTTPGet specifies an HTTP GET request to perform.";
          type = (
            types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecInitContainersLivenessProbeHttpGet")
          );
        };
        "initialDelaySeconds" = mkOption {
          description = "Number of seconds after the container has started before liveness probes are initiated. More info: https://kubernetes.io/docs/concepts/workloads/pods/pod-lifecycle#container-probes";
          type = (types.nullOr types.int);
        };
        "periodSeconds" = mkOption {
          description = "How often (in seconds) to perform the probe. Default to 10 seconds. Minimum value is 1.";
          type = (types.nullOr types.int);
        };
        "successThreshold" = mkOption {
          description = "Minimum consecutive successes for the probe to be considered successful after having failed. Defaults to 1. Must be 1 for liveness and startup. Minimum value is 1.";
          type = (types.nullOr types.int);
        };
        "tcpSocket" = mkOption {
          description = "TCPSocket specifies a connection to a TCP port.";
          type = (
            types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecInitContainersLivenessProbeTcpSocket")
          );
        };
        "terminationGracePeriodSeconds" = mkOption {
          description = "Optional duration in seconds the pod needs to terminate gracefully upon probe failure. The grace period is the duration in seconds after the processes running in the pod are sent a termination signal and the time when the processes are forcibly halted with a kill signal. Set this value longer than the expected cleanup time for your process. If this value is nil, the pod's terminationGracePeriodSeconds will be used. Otherwise, this value overrides the value provided by the pod spec. Value must be non-negative integer. The value zero indicates stop immediately via the kill signal (no opportunity to shut down). This is a beta field and requires enabling ProbeTerminationGracePeriod feature gate. Minimum value is 1. spec.terminationGracePeriodSeconds is used if unset.";
          type = (types.nullOr types.int);
        };
        "timeoutSeconds" = mkOption {
          description = "Number of seconds after which the probe times out. Defaults to 1 second. Minimum value is 1. More info: https://kubernetes.io/docs/concepts/workloads/pods/pod-lifecycle#container-probes";
          type = (types.nullOr types.int);
        };
      };

      config = {
        "exec" = mkOverride 1002 null;
        "failureThreshold" = mkOverride 1002 null;
        "grpc" = mkOverride 1002 null;
        "httpGet" = mkOverride 1002 null;
        "initialDelaySeconds" = mkOverride 1002 null;
        "periodSeconds" = mkOverride 1002 null;
        "successThreshold" = mkOverride 1002 null;
        "tcpSocket" = mkOverride 1002 null;
        "terminationGracePeriodSeconds" = mkOverride 1002 null;
        "timeoutSeconds" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecInitContainersLivenessProbeExec" = {

      options = {
        "command" = mkOption {
          description = "Command is the command line to execute inside the container, the working directory for the command  is root ('/') in the container's filesystem. The command is simply exec'd, it is not run inside a shell, so traditional shell instructions ('|', etc) won't work. To use a shell, you need to explicitly call out to that shell. Exit status of 0 is treated as live/healthy and non-zero is unhealthy.";
          type = (types.nullOr (types.listOf types.str));
        };
      };

      config = {
        "command" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecInitContainersLivenessProbeGrpc" = {

      options = {
        "port" = mkOption {
          description = "Port number of the gRPC service. Number must be in the range 1 to 65535.";
          type = types.int;
        };
        "service" = mkOption {
          description = "Service is the name of the service to place in the gRPC HealthCheckRequest (see https://github.com/grpc/grpc/blob/master/doc/health-checking.md).\n\nIf this is not specified, the default behavior is defined by gRPC.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "service" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecInitContainersLivenessProbeHttpGet" = {

      options = {
        "host" = mkOption {
          description = "Host name to connect to, defaults to the pod IP. You probably want to set \"Host\" in httpHeaders instead.";
          type = (types.nullOr types.str);
        };
        "httpHeaders" = mkOption {
          description = "Custom headers to set in the request. HTTP allows repeated headers.";
          type = (
            types.nullOr (
              coerceAttrsOfSubmodulesToListByKey
                "kaniop.rs.v1beta1.KanidmSpecInitContainersLivenessProbeHttpGetHttpHeaders"
                "name"
                [ ]
            )
          );
          apply = attrsToList;
        };
        "path" = mkOption {
          description = "Path to access on the HTTP server.";
          type = (types.nullOr types.str);
        };
        "port" = mkOption {
          description = "Name or number of the port to access on the container. Number must be in the range 1 to 65535. Name must be an IANA_SVC_NAME.";
          type = (types.either types.int types.str);
        };
        "scheme" = mkOption {
          description = "Scheme to use for connecting to the host. Defaults to HTTP.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "host" = mkOverride 1002 null;
        "httpHeaders" = mkOverride 1002 null;
        "path" = mkOverride 1002 null;
        "scheme" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecInitContainersLivenessProbeHttpGetHttpHeaders" = {

      options = {
        "name" = mkOption {
          description = "The header field name. This will be canonicalized upon output, so case-variant names will be understood as the same header.";
          type = types.str;
        };
        "value" = mkOption {
          description = "The header field value";
          type = types.str;
        };
      };

      config = { };

    };
    "kaniop.rs.v1beta1.KanidmSpecInitContainersLivenessProbeTcpSocket" = {

      options = {
        "host" = mkOption {
          description = "Optional: Host name to connect to, defaults to the pod IP.";
          type = (types.nullOr types.str);
        };
        "port" = mkOption {
          description = "Number or name of the port to access on the container. Number must be in the range 1 to 65535. Name must be an IANA_SVC_NAME.";
          type = (types.either types.int types.str);
        };
      };

      config = {
        "host" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecInitContainersPorts" = {

      options = {
        "containerPort" = mkOption {
          description = "Number of port to expose on the pod's IP address. This must be a valid port number, 0 < x < 65536.";
          type = types.int;
        };
        "hostIP" = mkOption {
          description = "What host IP to bind the external port to.";
          type = (types.nullOr types.str);
        };
        "hostPort" = mkOption {
          description = "Number of port to expose on the host. If specified, this must be a valid port number, 0 < x < 65536. If HostNetwork is specified, this must match ContainerPort. Most containers do not need this.";
          type = (types.nullOr types.int);
        };
        "name" = mkOption {
          description = "If specified, this must be an IANA_SVC_NAME and unique within the pod. Each named port in a pod must have a unique name. Name for the port that can be referred to by services.";
          type = (types.nullOr types.str);
        };
        "protocol" = mkOption {
          description = "Protocol for port. Must be UDP, TCP, or SCTP. Defaults to \"TCP\".";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "hostIP" = mkOverride 1002 null;
        "hostPort" = mkOverride 1002 null;
        "name" = mkOverride 1002 null;
        "protocol" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecInitContainersReadinessProbe" = {

      options = {
        "exec" = mkOption {
          description = "Exec specifies a command to execute in the container.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecInitContainersReadinessProbeExec"));
        };
        "failureThreshold" = mkOption {
          description = "Minimum consecutive failures for the probe to be considered failed after having succeeded. Defaults to 3. Minimum value is 1.";
          type = (types.nullOr types.int);
        };
        "grpc" = mkOption {
          description = "GRPC specifies a GRPC HealthCheckRequest.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecInitContainersReadinessProbeGrpc"));
        };
        "httpGet" = mkOption {
          description = "HTTPGet specifies an HTTP GET request to perform.";
          type = (
            types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecInitContainersReadinessProbeHttpGet")
          );
        };
        "initialDelaySeconds" = mkOption {
          description = "Number of seconds after the container has started before liveness probes are initiated. More info: https://kubernetes.io/docs/concepts/workloads/pods/pod-lifecycle#container-probes";
          type = (types.nullOr types.int);
        };
        "periodSeconds" = mkOption {
          description = "How often (in seconds) to perform the probe. Default to 10 seconds. Minimum value is 1.";
          type = (types.nullOr types.int);
        };
        "successThreshold" = mkOption {
          description = "Minimum consecutive successes for the probe to be considered successful after having failed. Defaults to 1. Must be 1 for liveness and startup. Minimum value is 1.";
          type = (types.nullOr types.int);
        };
        "tcpSocket" = mkOption {
          description = "TCPSocket specifies a connection to a TCP port.";
          type = (
            types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecInitContainersReadinessProbeTcpSocket")
          );
        };
        "terminationGracePeriodSeconds" = mkOption {
          description = "Optional duration in seconds the pod needs to terminate gracefully upon probe failure. The grace period is the duration in seconds after the processes running in the pod are sent a termination signal and the time when the processes are forcibly halted with a kill signal. Set this value longer than the expected cleanup time for your process. If this value is nil, the pod's terminationGracePeriodSeconds will be used. Otherwise, this value overrides the value provided by the pod spec. Value must be non-negative integer. The value zero indicates stop immediately via the kill signal (no opportunity to shut down). This is a beta field and requires enabling ProbeTerminationGracePeriod feature gate. Minimum value is 1. spec.terminationGracePeriodSeconds is used if unset.";
          type = (types.nullOr types.int);
        };
        "timeoutSeconds" = mkOption {
          description = "Number of seconds after which the probe times out. Defaults to 1 second. Minimum value is 1. More info: https://kubernetes.io/docs/concepts/workloads/pods/pod-lifecycle#container-probes";
          type = (types.nullOr types.int);
        };
      };

      config = {
        "exec" = mkOverride 1002 null;
        "failureThreshold" = mkOverride 1002 null;
        "grpc" = mkOverride 1002 null;
        "httpGet" = mkOverride 1002 null;
        "initialDelaySeconds" = mkOverride 1002 null;
        "periodSeconds" = mkOverride 1002 null;
        "successThreshold" = mkOverride 1002 null;
        "tcpSocket" = mkOverride 1002 null;
        "terminationGracePeriodSeconds" = mkOverride 1002 null;
        "timeoutSeconds" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecInitContainersReadinessProbeExec" = {

      options = {
        "command" = mkOption {
          description = "Command is the command line to execute inside the container, the working directory for the command  is root ('/') in the container's filesystem. The command is simply exec'd, it is not run inside a shell, so traditional shell instructions ('|', etc) won't work. To use a shell, you need to explicitly call out to that shell. Exit status of 0 is treated as live/healthy and non-zero is unhealthy.";
          type = (types.nullOr (types.listOf types.str));
        };
      };

      config = {
        "command" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecInitContainersReadinessProbeGrpc" = {

      options = {
        "port" = mkOption {
          description = "Port number of the gRPC service. Number must be in the range 1 to 65535.";
          type = types.int;
        };
        "service" = mkOption {
          description = "Service is the name of the service to place in the gRPC HealthCheckRequest (see https://github.com/grpc/grpc/blob/master/doc/health-checking.md).\n\nIf this is not specified, the default behavior is defined by gRPC.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "service" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecInitContainersReadinessProbeHttpGet" = {

      options = {
        "host" = mkOption {
          description = "Host name to connect to, defaults to the pod IP. You probably want to set \"Host\" in httpHeaders instead.";
          type = (types.nullOr types.str);
        };
        "httpHeaders" = mkOption {
          description = "Custom headers to set in the request. HTTP allows repeated headers.";
          type = (
            types.nullOr (
              coerceAttrsOfSubmodulesToListByKey
                "kaniop.rs.v1beta1.KanidmSpecInitContainersReadinessProbeHttpGetHttpHeaders"
                "name"
                [ ]
            )
          );
          apply = attrsToList;
        };
        "path" = mkOption {
          description = "Path to access on the HTTP server.";
          type = (types.nullOr types.str);
        };
        "port" = mkOption {
          description = "Name or number of the port to access on the container. Number must be in the range 1 to 65535. Name must be an IANA_SVC_NAME.";
          type = (types.either types.int types.str);
        };
        "scheme" = mkOption {
          description = "Scheme to use for connecting to the host. Defaults to HTTP.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "host" = mkOverride 1002 null;
        "httpHeaders" = mkOverride 1002 null;
        "path" = mkOverride 1002 null;
        "scheme" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecInitContainersReadinessProbeHttpGetHttpHeaders" = {

      options = {
        "name" = mkOption {
          description = "The header field name. This will be canonicalized upon output, so case-variant names will be understood as the same header.";
          type = types.str;
        };
        "value" = mkOption {
          description = "The header field value";
          type = types.str;
        };
      };

      config = { };

    };
    "kaniop.rs.v1beta1.KanidmSpecInitContainersReadinessProbeTcpSocket" = {

      options = {
        "host" = mkOption {
          description = "Optional: Host name to connect to, defaults to the pod IP.";
          type = (types.nullOr types.str);
        };
        "port" = mkOption {
          description = "Number or name of the port to access on the container. Number must be in the range 1 to 65535. Name must be an IANA_SVC_NAME.";
          type = (types.either types.int types.str);
        };
      };

      config = {
        "host" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecInitContainersResizePolicy" = {

      options = {
        "resourceName" = mkOption {
          description = "Name of the resource to which this resource resize policy applies. Supported values: cpu, memory.";
          type = types.str;
        };
        "restartPolicy" = mkOption {
          description = "Restart policy to apply when specified resource is resized. If not specified, it defaults to NotRequired.";
          type = types.str;
        };
      };

      config = { };

    };
    "kaniop.rs.v1beta1.KanidmSpecInitContainersResources" = {

      options = {
        "claims" = mkOption {
          description = "Claims lists the names of resources, defined in spec.resourceClaims, that are used by this container.\n\nThis is an alpha field and requires enabling the DynamicResourceAllocation feature gate.\n\nThis field is immutable. It can only be set for containers.";
          type = (
            types.nullOr (
              coerceAttrsOfSubmodulesToListByKey "kaniop.rs.v1beta1.KanidmSpecInitContainersResourcesClaims"
                "name"
                [ ]
            )
          );
          apply = attrsToList;
        };
        "limits" = mkOption {
          description = "Limits describes the maximum amount of compute resources allowed. More info: https://kubernetes.io/docs/concepts/configuration/manage-resources-containers/";
          type = (types.nullOr (types.attrsOf (types.either types.int types.str)));
        };
        "requests" = mkOption {
          description = "Requests describes the minimum amount of compute resources required. If Requests is omitted for a container, it defaults to Limits if that is explicitly specified, otherwise to an implementation-defined value. Requests cannot exceed Limits. More info: https://kubernetes.io/docs/concepts/configuration/manage-resources-containers/";
          type = (types.nullOr (types.attrsOf (types.either types.int types.str)));
        };
      };

      config = {
        "claims" = mkOverride 1002 null;
        "limits" = mkOverride 1002 null;
        "requests" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecInitContainersResourcesClaims" = {

      options = {
        "name" = mkOption {
          description = "Name must match the name of one entry in pod.spec.resourceClaims of the Pod where this field is used. It makes that resource available inside a container.";
          type = types.str;
        };
        "request" = mkOption {
          description = "Request is the name chosen for a request in the referenced claim. If empty, everything from the claim is made available, otherwise only the result of this request.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "request" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecInitContainersSecurityContext" = {

      options = {
        "allowPrivilegeEscalation" = mkOption {
          description = "AllowPrivilegeEscalation controls whether a process can gain more privileges than its parent process. This bool directly controls if the no_new_privs flag will be set on the container process. AllowPrivilegeEscalation is true always when the container is: 1) run as Privileged 2) has CAP_SYS_ADMIN Note that this field cannot be set when spec.os.name is windows.";
          type = (types.nullOr types.bool);
        };
        "appArmorProfile" = mkOption {
          description = "appArmorProfile is the AppArmor options to use by this container. If set, this profile overrides the pod's appArmorProfile. Note that this field cannot be set when spec.os.name is windows.";
          type = (
            types.nullOr (
              submoduleOf "kaniop.rs.v1beta1.KanidmSpecInitContainersSecurityContextAppArmorProfile"
            )
          );
        };
        "capabilities" = mkOption {
          description = "The capabilities to add/drop when running containers. Defaults to the default set of capabilities granted by the container runtime. Note that this field cannot be set when spec.os.name is windows.";
          type = (
            types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecInitContainersSecurityContextCapabilities")
          );
        };
        "privileged" = mkOption {
          description = "Run container in privileged mode. Processes in privileged containers are essentially equivalent to root on the host. Defaults to false. Note that this field cannot be set when spec.os.name is windows.";
          type = (types.nullOr types.bool);
        };
        "procMount" = mkOption {
          description = "procMount denotes the type of proc mount to use for the containers. The default value is Default which uses the container runtime defaults for readonly paths and masked paths. This requires the ProcMountType feature flag to be enabled. Note that this field cannot be set when spec.os.name is windows.";
          type = (types.nullOr types.str);
        };
        "readOnlyRootFilesystem" = mkOption {
          description = "Whether this container has a read-only root filesystem. Default is false. Note that this field cannot be set when spec.os.name is windows.";
          type = (types.nullOr types.bool);
        };
        "runAsGroup" = mkOption {
          description = "The GID to run the entrypoint of the container process. Uses runtime default if unset. May also be set in PodSecurityContext.  If set in both SecurityContext and PodSecurityContext, the value specified in SecurityContext takes precedence. Note that this field cannot be set when spec.os.name is windows.";
          type = (types.nullOr types.int);
        };
        "runAsNonRoot" = mkOption {
          description = "Indicates that the container must run as a non-root user. If true, the Kubelet will validate the image at runtime to ensure that it does not run as UID 0 (root) and fail to start the container if it does. If unset or false, no such validation will be performed. May also be set in PodSecurityContext.  If set in both SecurityContext and PodSecurityContext, the value specified in SecurityContext takes precedence.";
          type = (types.nullOr types.bool);
        };
        "runAsUser" = mkOption {
          description = "The UID to run the entrypoint of the container process. Defaults to user specified in image metadata if unspecified. May also be set in PodSecurityContext.  If set in both SecurityContext and PodSecurityContext, the value specified in SecurityContext takes precedence. Note that this field cannot be set when spec.os.name is windows.";
          type = (types.nullOr types.int);
        };
        "seLinuxOptions" = mkOption {
          description = "The SELinux context to be applied to the container. If unspecified, the container runtime will allocate a random SELinux context for each container.  May also be set in PodSecurityContext.  If set in both SecurityContext and PodSecurityContext, the value specified in SecurityContext takes precedence. Note that this field cannot be set when spec.os.name is windows.";
          type = (
            types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecInitContainersSecurityContextSeLinuxOptions")
          );
        };
        "seccompProfile" = mkOption {
          description = "The seccomp options to use by this container. If seccomp options are provided at both the pod & container level, the container options override the pod options. Note that this field cannot be set when spec.os.name is windows.";
          type = (
            types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecInitContainersSecurityContextSeccompProfile")
          );
        };
        "windowsOptions" = mkOption {
          description = "The Windows specific settings applied to all containers. If unspecified, the options from the PodSecurityContext will be used. If set in both SecurityContext and PodSecurityContext, the value specified in SecurityContext takes precedence. Note that this field cannot be set when spec.os.name is linux.";
          type = (
            types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecInitContainersSecurityContextWindowsOptions")
          );
        };
      };

      config = {
        "allowPrivilegeEscalation" = mkOverride 1002 null;
        "appArmorProfile" = mkOverride 1002 null;
        "capabilities" = mkOverride 1002 null;
        "privileged" = mkOverride 1002 null;
        "procMount" = mkOverride 1002 null;
        "readOnlyRootFilesystem" = mkOverride 1002 null;
        "runAsGroup" = mkOverride 1002 null;
        "runAsNonRoot" = mkOverride 1002 null;
        "runAsUser" = mkOverride 1002 null;
        "seLinuxOptions" = mkOverride 1002 null;
        "seccompProfile" = mkOverride 1002 null;
        "windowsOptions" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecInitContainersSecurityContextAppArmorProfile" = {

      options = {
        "localhostProfile" = mkOption {
          description = "localhostProfile indicates a profile loaded on the node that should be used. The profile must be preconfigured on the node to work. Must match the loaded name of the profile. Must be set if and only if type is \"Localhost\".";
          type = (types.nullOr types.str);
        };
        "type" = mkOption {
          description = "type indicates which kind of AppArmor profile will be applied. Valid options are:\n  Localhost - a profile pre-loaded on the node.\n  RuntimeDefault - the container runtime's default profile.\n  Unconfined - no AppArmor enforcement.";
          type = types.str;
        };
      };

      config = {
        "localhostProfile" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecInitContainersSecurityContextCapabilities" = {

      options = {
        "add" = mkOption {
          description = "Added capabilities";
          type = (types.nullOr (types.listOf types.str));
        };
        "drop" = mkOption {
          description = "Removed capabilities";
          type = (types.nullOr (types.listOf types.str));
        };
      };

      config = {
        "add" = mkOverride 1002 null;
        "drop" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecInitContainersSecurityContextSeLinuxOptions" = {

      options = {
        "level" = mkOption {
          description = "Level is SELinux level label that applies to the container.";
          type = (types.nullOr types.str);
        };
        "role" = mkOption {
          description = "Role is a SELinux role label that applies to the container.";
          type = (types.nullOr types.str);
        };
        "type" = mkOption {
          description = "Type is a SELinux type label that applies to the container.";
          type = (types.nullOr types.str);
        };
        "user" = mkOption {
          description = "User is a SELinux user label that applies to the container.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "level" = mkOverride 1002 null;
        "role" = mkOverride 1002 null;
        "type" = mkOverride 1002 null;
        "user" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecInitContainersSecurityContextSeccompProfile" = {

      options = {
        "localhostProfile" = mkOption {
          description = "localhostProfile indicates a profile defined in a file on the node should be used. The profile must be preconfigured on the node to work. Must be a descending path, relative to the kubelet's configured seccomp profile location. Must be set if type is \"Localhost\". Must NOT be set for any other type.";
          type = (types.nullOr types.str);
        };
        "type" = mkOption {
          description = "type indicates which kind of seccomp profile will be applied. Valid options are:\n\nLocalhost - a profile defined in a file on the node should be used. RuntimeDefault - the container runtime default profile should be used. Unconfined - no profile should be applied.";
          type = types.str;
        };
      };

      config = {
        "localhostProfile" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecInitContainersSecurityContextWindowsOptions" = {

      options = {
        "gmsaCredentialSpec" = mkOption {
          description = "GMSACredentialSpec is where the GMSA admission webhook (https://github.com/kubernetes-sigs/windows-gmsa) inlines the contents of the GMSA credential spec named by the GMSACredentialSpecName field.";
          type = (types.nullOr types.str);
        };
        "gmsaCredentialSpecName" = mkOption {
          description = "GMSACredentialSpecName is the name of the GMSA credential spec to use.";
          type = (types.nullOr types.str);
        };
        "hostProcess" = mkOption {
          description = "HostProcess determines if a container should be run as a 'Host Process' container. All of a Pod's containers must have the same effective HostProcess value (it is not allowed to have a mix of HostProcess containers and non-HostProcess containers). In addition, if HostProcess is true then HostNetwork must also be set to true.";
          type = (types.nullOr types.bool);
        };
        "runAsUserName" = mkOption {
          description = "The UserName in Windows to run the entrypoint of the container process. Defaults to the user specified in image metadata if unspecified. May also be set in PodSecurityContext. If set in both SecurityContext and PodSecurityContext, the value specified in SecurityContext takes precedence.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "gmsaCredentialSpec" = mkOverride 1002 null;
        "gmsaCredentialSpecName" = mkOverride 1002 null;
        "hostProcess" = mkOverride 1002 null;
        "runAsUserName" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecInitContainersStartupProbe" = {

      options = {
        "exec" = mkOption {
          description = "Exec specifies a command to execute in the container.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecInitContainersStartupProbeExec"));
        };
        "failureThreshold" = mkOption {
          description = "Minimum consecutive failures for the probe to be considered failed after having succeeded. Defaults to 3. Minimum value is 1.";
          type = (types.nullOr types.int);
        };
        "grpc" = mkOption {
          description = "GRPC specifies a GRPC HealthCheckRequest.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecInitContainersStartupProbeGrpc"));
        };
        "httpGet" = mkOption {
          description = "HTTPGet specifies an HTTP GET request to perform.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecInitContainersStartupProbeHttpGet"));
        };
        "initialDelaySeconds" = mkOption {
          description = "Number of seconds after the container has started before liveness probes are initiated. More info: https://kubernetes.io/docs/concepts/workloads/pods/pod-lifecycle#container-probes";
          type = (types.nullOr types.int);
        };
        "periodSeconds" = mkOption {
          description = "How often (in seconds) to perform the probe. Default to 10 seconds. Minimum value is 1.";
          type = (types.nullOr types.int);
        };
        "successThreshold" = mkOption {
          description = "Minimum consecutive successes for the probe to be considered successful after having failed. Defaults to 1. Must be 1 for liveness and startup. Minimum value is 1.";
          type = (types.nullOr types.int);
        };
        "tcpSocket" = mkOption {
          description = "TCPSocket specifies a connection to a TCP port.";
          type = (
            types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecInitContainersStartupProbeTcpSocket")
          );
        };
        "terminationGracePeriodSeconds" = mkOption {
          description = "Optional duration in seconds the pod needs to terminate gracefully upon probe failure. The grace period is the duration in seconds after the processes running in the pod are sent a termination signal and the time when the processes are forcibly halted with a kill signal. Set this value longer than the expected cleanup time for your process. If this value is nil, the pod's terminationGracePeriodSeconds will be used. Otherwise, this value overrides the value provided by the pod spec. Value must be non-negative integer. The value zero indicates stop immediately via the kill signal (no opportunity to shut down). This is a beta field and requires enabling ProbeTerminationGracePeriod feature gate. Minimum value is 1. spec.terminationGracePeriodSeconds is used if unset.";
          type = (types.nullOr types.int);
        };
        "timeoutSeconds" = mkOption {
          description = "Number of seconds after which the probe times out. Defaults to 1 second. Minimum value is 1. More info: https://kubernetes.io/docs/concepts/workloads/pods/pod-lifecycle#container-probes";
          type = (types.nullOr types.int);
        };
      };

      config = {
        "exec" = mkOverride 1002 null;
        "failureThreshold" = mkOverride 1002 null;
        "grpc" = mkOverride 1002 null;
        "httpGet" = mkOverride 1002 null;
        "initialDelaySeconds" = mkOverride 1002 null;
        "periodSeconds" = mkOverride 1002 null;
        "successThreshold" = mkOverride 1002 null;
        "tcpSocket" = mkOverride 1002 null;
        "terminationGracePeriodSeconds" = mkOverride 1002 null;
        "timeoutSeconds" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecInitContainersStartupProbeExec" = {

      options = {
        "command" = mkOption {
          description = "Command is the command line to execute inside the container, the working directory for the command  is root ('/') in the container's filesystem. The command is simply exec'd, it is not run inside a shell, so traditional shell instructions ('|', etc) won't work. To use a shell, you need to explicitly call out to that shell. Exit status of 0 is treated as live/healthy and non-zero is unhealthy.";
          type = (types.nullOr (types.listOf types.str));
        };
      };

      config = {
        "command" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecInitContainersStartupProbeGrpc" = {

      options = {
        "port" = mkOption {
          description = "Port number of the gRPC service. Number must be in the range 1 to 65535.";
          type = types.int;
        };
        "service" = mkOption {
          description = "Service is the name of the service to place in the gRPC HealthCheckRequest (see https://github.com/grpc/grpc/blob/master/doc/health-checking.md).\n\nIf this is not specified, the default behavior is defined by gRPC.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "service" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecInitContainersStartupProbeHttpGet" = {

      options = {
        "host" = mkOption {
          description = "Host name to connect to, defaults to the pod IP. You probably want to set \"Host\" in httpHeaders instead.";
          type = (types.nullOr types.str);
        };
        "httpHeaders" = mkOption {
          description = "Custom headers to set in the request. HTTP allows repeated headers.";
          type = (
            types.nullOr (
              coerceAttrsOfSubmodulesToListByKey
                "kaniop.rs.v1beta1.KanidmSpecInitContainersStartupProbeHttpGetHttpHeaders"
                "name"
                [ ]
            )
          );
          apply = attrsToList;
        };
        "path" = mkOption {
          description = "Path to access on the HTTP server.";
          type = (types.nullOr types.str);
        };
        "port" = mkOption {
          description = "Name or number of the port to access on the container. Number must be in the range 1 to 65535. Name must be an IANA_SVC_NAME.";
          type = (types.either types.int types.str);
        };
        "scheme" = mkOption {
          description = "Scheme to use for connecting to the host. Defaults to HTTP.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "host" = mkOverride 1002 null;
        "httpHeaders" = mkOverride 1002 null;
        "path" = mkOverride 1002 null;
        "scheme" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecInitContainersStartupProbeHttpGetHttpHeaders" = {

      options = {
        "name" = mkOption {
          description = "The header field name. This will be canonicalized upon output, so case-variant names will be understood as the same header.";
          type = types.str;
        };
        "value" = mkOption {
          description = "The header field value";
          type = types.str;
        };
      };

      config = { };

    };
    "kaniop.rs.v1beta1.KanidmSpecInitContainersStartupProbeTcpSocket" = {

      options = {
        "host" = mkOption {
          description = "Optional: Host name to connect to, defaults to the pod IP.";
          type = (types.nullOr types.str);
        };
        "port" = mkOption {
          description = "Number or name of the port to access on the container. Number must be in the range 1 to 65535. Name must be an IANA_SVC_NAME.";
          type = (types.either types.int types.str);
        };
      };

      config = {
        "host" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecInitContainersVolumeDevices" = {

      options = {
        "devicePath" = mkOption {
          description = "devicePath is the path inside of the container that the device will be mapped to.";
          type = types.str;
        };
        "name" = mkOption {
          description = "name must match the name of a persistentVolumeClaim in the pod";
          type = types.str;
        };
      };

      config = { };

    };
    "kaniop.rs.v1beta1.KanidmSpecInitContainersVolumeMounts" = {

      options = {
        "mountPath" = mkOption {
          description = "Path within the container at which the volume should be mounted.  Must not contain ':'.";
          type = types.str;
        };
        "mountPropagation" = mkOption {
          description = "mountPropagation determines how mounts are propagated from the host to container and the other way around. When not set, MountPropagationNone is used. This field is beta in 1.10. When RecursiveReadOnly is set to IfPossible or to Enabled, MountPropagation must be None or unspecified (which defaults to None).";
          type = (types.nullOr types.str);
        };
        "name" = mkOption {
          description = "This must match the Name of a Volume.";
          type = types.str;
        };
        "readOnly" = mkOption {
          description = "Mounted read-only if true, read-write otherwise (false or unspecified). Defaults to false.";
          type = (types.nullOr types.bool);
        };
        "recursiveReadOnly" = mkOption {
          description = "RecursiveReadOnly specifies whether read-only mounts should be handled recursively.\n\nIf ReadOnly is false, this field has no meaning and must be unspecified.\n\nIf ReadOnly is true, and this field is set to Disabled, the mount is not made recursively read-only.  If this field is set to IfPossible, the mount is made recursively read-only, if it is supported by the container runtime.  If this field is set to Enabled, the mount is made recursively read-only if it is supported by the container runtime, otherwise the pod will not be started and an error will be generated to indicate the reason.\n\nIf this field is set to IfPossible or Enabled, MountPropagation must be set to None (or be unspecified, which defaults to None).\n\nIf this field is not specified, it is treated as an equivalent of Disabled.";
          type = (types.nullOr types.str);
        };
        "subPath" = mkOption {
          description = "Path within the volume from which the container's volume should be mounted. Defaults to \"\" (volume's root).";
          type = (types.nullOr types.str);
        };
        "subPathExpr" = mkOption {
          description = "Expanded path within the volume from which the container's volume should be mounted. Behaves similarly to SubPath but environment variable references $(VAR_NAME) are expanded using the container's environment. Defaults to \"\" (volume's root). SubPathExpr and SubPath are mutually exclusive.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "mountPropagation" = mkOverride 1002 null;
        "readOnly" = mkOverride 1002 null;
        "recursiveReadOnly" = mkOverride 1002 null;
        "subPath" = mkOverride 1002 null;
        "subPathExpr" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecMailSender" = {

      options = {
        "affinity" = mkOption {
          description = "Optional affinity rules for the mail sender deployment.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecMailSenderAffinity"));
        };
        "caBundleRef" = mkOption {
          description = "Optional same-namespace ConfigMap containing a PEM-encoded CA bundle for\nverifying the Kanidm HTTPS endpoint used by the mail sender.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecMailSenderCaBundleRef"));
        };
        "connectTimeoutSeconds" = mkOption {
          description = "Optional SMTP connection timeout in seconds.\nDefaults to 15 seconds.";
          type = (types.nullOr types.int);
        };
        "credentialsSecret" = mkOption {
          description = "Optional Secret containing SMTP credentials (username and password).\nOmit for relays without SMTP AUTH. When present, it must contain the\nconfigured username and password keys (defaults to \"username\" and \"password\").";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecMailSenderCredentialsSecret"));
        };
        "fromAddress" = mkOption {
          description = "Email address used as the \"From\" address in sent emails.\nExample: `kanidm@example.com`";
          type = types.str;
        };
        "image" = mkOption {
          description = "Optional custom image for the mail sender deployment.\nDefaults to `kanidm/tools:<version>` matching the Kanidm server image version.";
          type = (types.nullOr types.str);
        };
        "logLevel" = mkOption {
          description = "Optional log level for the mail sender process (sets RUST_LOG).\nOne of trace, debug, info, warn, error, off.\nIf omitted, no RUST_LOG override is set and the mail sender keeps its default.\nChanging this field triggers a rollout of the mail sender Deployment.";
          type = (
            types.nullOr (
              types.enum [
                "trace"
                "debug"
                "info"
                "warn"
                "error"
                "off"
                null
              ]
            )
          );
        };
        "nodeSelector" = mkOption {
          description = "Optional node selector for the mail sender deployment.";
          type = (types.nullOr (types.attrsOf types.str));
        };
        "queuePollIntervalSeconds" = mkOption {
          description = "Optional queue polling interval in seconds.\nHow often the mail sender checks Kanidm's message queue.\nDefaults to 5 seconds.";
          type = (types.nullOr types.int);
        };
        "relay" = mkOption {
          description = "SMTP relay URL for sending emails.\nMust be a valid SMTP URL: `smtp://hostname:port` or `smtps://hostname` (default port 465).\nExample: `smtps://smtp.example.com` or `smtp://smtp.example.com:587`";
          type = types.str;
        };
        "replyToAddress" = mkOption {
          description = "Optional email address for the \"Reply-To\" header.\nExample: `admin@example.com`";
          type = (types.nullOr types.str);
        };
        "resources" = mkOption {
          description = "Optional resource requirements for the mail sender deployment.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecMailSenderResources"));
        };
        "securityContext" = mkOption {
          description = "Optional container-level security context for the mail sender.\nUnspecified fields retain the restricted Pod Security defaults or inherit\nthe pod-level settings from spec.securityContext where applicable.\nExplicit values override the defaults. This does not modify the Kanidm server.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecMailSenderSecurityContext"));
        };
        "smtpCaBundleRef" = mkOption {
          description = "Optional same-namespace ConfigMap containing a PEM-encoded CA bundle for\nverifying the SMTP relay's certificate. Independent of caBundleRef,\nwhich applies to Kanidm HTTPS. Native system CA roots are also trusted.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecMailSenderSmtpCaBundleRef"));
        };
        "tolerations" = mkOption {
          description = "Optional tolerations for the mail sender deployment.";
          type = (
            types.nullOr (types.listOf (submoduleOf "kaniop.rs.v1beta1.KanidmSpecMailSenderTolerations"))
          );
        };
      };

      config = {
        "affinity" = mkOverride 1002 null;
        "caBundleRef" = mkOverride 1002 null;
        "connectTimeoutSeconds" = mkOverride 1002 null;
        "credentialsSecret" = mkOverride 1002 null;
        "image" = mkOverride 1002 null;
        "logLevel" = mkOverride 1002 null;
        "nodeSelector" = mkOverride 1002 null;
        "queuePollIntervalSeconds" = mkOverride 1002 null;
        "replyToAddress" = mkOverride 1002 null;
        "resources" = mkOverride 1002 null;
        "securityContext" = mkOverride 1002 null;
        "smtpCaBundleRef" = mkOverride 1002 null;
        "tolerations" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecMailSenderAffinity" = {

      options = {
        "nodeAffinity" = mkOption {
          description = "Describes node affinity scheduling rules for the pod.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecMailSenderAffinityNodeAffinity"));
        };
        "podAffinity" = mkOption {
          description = "Describes pod affinity scheduling rules (e.g. co-locate this pod in the same node, zone, etc. as some other pod(s)).";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecMailSenderAffinityPodAffinity"));
        };
        "podAntiAffinity" = mkOption {
          description = "Describes pod anti-affinity scheduling rules (e.g. avoid putting this pod in the same node, zone, etc. as some other pod(s)).";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecMailSenderAffinityPodAntiAffinity"));
        };
      };

      config = {
        "nodeAffinity" = mkOverride 1002 null;
        "podAffinity" = mkOverride 1002 null;
        "podAntiAffinity" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecMailSenderAffinityNodeAffinity" = {

      options = {
        "preferredDuringSchedulingIgnoredDuringExecution" = mkOption {
          description = "The scheduler will prefer to schedule pods to nodes that satisfy the affinity expressions specified by this field, but it may choose a node that violates one or more of the expressions. The node that is most preferred is the one with the greatest sum of weights, i.e. for each node that meets all of the scheduling requirements (resource request, requiredDuringScheduling affinity expressions, etc.), compute a sum by iterating through the elements of this field and adding \"weight\" to the sum if the node matches the corresponding matchExpressions; the node(s) with the highest sum are the most preferred.";
          type = (
            types.nullOr (
              types.listOf (
                submoduleOf "kaniop.rs.v1beta1.KanidmSpecMailSenderAffinityNodeAffinityPreferredDuringSchedulingIgnoredDuringExecution"
              )
            )
          );
        };
        "requiredDuringSchedulingIgnoredDuringExecution" = mkOption {
          description = "If the affinity requirements specified by this field are not met at scheduling time, the pod will not be scheduled onto the node. If the affinity requirements specified by this field cease to be met at some point during pod execution (e.g. due to an update), the system may or may not try to eventually evict the pod from its node.";
          type = (
            types.nullOr (
              submoduleOf "kaniop.rs.v1beta1.KanidmSpecMailSenderAffinityNodeAffinityRequiredDuringSchedulingIgnoredDuringExecution"
            )
          );
        };
      };

      config = {
        "preferredDuringSchedulingIgnoredDuringExecution" = mkOverride 1002 null;
        "requiredDuringSchedulingIgnoredDuringExecution" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecMailSenderAffinityNodeAffinityPreferredDuringSchedulingIgnoredDuringExecution" =
      {

        options = {
          "preference" = mkOption {
            description = "A node selector term, associated with the corresponding weight.";
            type = (
              submoduleOf "kaniop.rs.v1beta1.KanidmSpecMailSenderAffinityNodeAffinityPreferredDuringSchedulingIgnoredDuringExecutionPreference"
            );
          };
          "weight" = mkOption {
            description = "Weight associated with matching the corresponding nodeSelectorTerm, in the range 1-100.";
            type = types.int;
          };
        };

        config = { };

      };
    "kaniop.rs.v1beta1.KanidmSpecMailSenderAffinityNodeAffinityPreferredDuringSchedulingIgnoredDuringExecutionPreference" =
      {

        options = {
          "matchExpressions" = mkOption {
            description = "A list of node selector requirements by node's labels.";
            type = (
              types.nullOr (
                types.listOf (
                  submoduleOf "kaniop.rs.v1beta1.KanidmSpecMailSenderAffinityNodeAffinityPreferredDuringSchedulingIgnoredDuringExecutionPreferenceMatchExpressions"
                )
              )
            );
          };
          "matchFields" = mkOption {
            description = "A list of node selector requirements by node's fields.";
            type = (
              types.nullOr (
                types.listOf (
                  submoduleOf "kaniop.rs.v1beta1.KanidmSpecMailSenderAffinityNodeAffinityPreferredDuringSchedulingIgnoredDuringExecutionPreferenceMatchFields"
                )
              )
            );
          };
        };

        config = {
          "matchExpressions" = mkOverride 1002 null;
          "matchFields" = mkOverride 1002 null;
        };

      };
    "kaniop.rs.v1beta1.KanidmSpecMailSenderAffinityNodeAffinityPreferredDuringSchedulingIgnoredDuringExecutionPreferenceMatchExpressions" =
      {

        options = {
          "key" = mkOption {
            description = "The label key that the selector applies to.";
            type = types.str;
          };
          "operator" = mkOption {
            description = "Represents a key's relationship to a set of values. Valid operators are In, NotIn, Exists, DoesNotExist. Gt, and Lt.";
            type = types.str;
          };
          "values" = mkOption {
            description = "An array of string values. If the operator is In or NotIn, the values array must be non-empty. If the operator is Exists or DoesNotExist, the values array must be empty. If the operator is Gt or Lt, the values array must have a single element, which will be interpreted as an integer. This array is replaced during a strategic merge patch.";
            type = (types.nullOr (types.listOf types.str));
          };
        };

        config = {
          "values" = mkOverride 1002 null;
        };

      };
    "kaniop.rs.v1beta1.KanidmSpecMailSenderAffinityNodeAffinityPreferredDuringSchedulingIgnoredDuringExecutionPreferenceMatchFields" =
      {

        options = {
          "key" = mkOption {
            description = "The label key that the selector applies to.";
            type = types.str;
          };
          "operator" = mkOption {
            description = "Represents a key's relationship to a set of values. Valid operators are In, NotIn, Exists, DoesNotExist. Gt, and Lt.";
            type = types.str;
          };
          "values" = mkOption {
            description = "An array of string values. If the operator is In or NotIn, the values array must be non-empty. If the operator is Exists or DoesNotExist, the values array must be empty. If the operator is Gt or Lt, the values array must have a single element, which will be interpreted as an integer. This array is replaced during a strategic merge patch.";
            type = (types.nullOr (types.listOf types.str));
          };
        };

        config = {
          "values" = mkOverride 1002 null;
        };

      };
    "kaniop.rs.v1beta1.KanidmSpecMailSenderAffinityNodeAffinityRequiredDuringSchedulingIgnoredDuringExecution" =
      {

        options = {
          "nodeSelectorTerms" = mkOption {
            description = "Required. A list of node selector terms. The terms are ORed.";
            type = (
              types.listOf (
                submoduleOf "kaniop.rs.v1beta1.KanidmSpecMailSenderAffinityNodeAffinityRequiredDuringSchedulingIgnoredDuringExecutionNodeSelectorTerms"
              )
            );
          };
        };

        config = { };

      };
    "kaniop.rs.v1beta1.KanidmSpecMailSenderAffinityNodeAffinityRequiredDuringSchedulingIgnoredDuringExecutionNodeSelectorTerms" =
      {

        options = {
          "matchExpressions" = mkOption {
            description = "A list of node selector requirements by node's labels.";
            type = (
              types.nullOr (
                types.listOf (
                  submoduleOf "kaniop.rs.v1beta1.KanidmSpecMailSenderAffinityNodeAffinityRequiredDuringSchedulingIgnoredDuringExecutionNodeSelectorTermsMatchExpressions"
                )
              )
            );
          };
          "matchFields" = mkOption {
            description = "A list of node selector requirements by node's fields.";
            type = (
              types.nullOr (
                types.listOf (
                  submoduleOf "kaniop.rs.v1beta1.KanidmSpecMailSenderAffinityNodeAffinityRequiredDuringSchedulingIgnoredDuringExecutionNodeSelectorTermsMatchFields"
                )
              )
            );
          };
        };

        config = {
          "matchExpressions" = mkOverride 1002 null;
          "matchFields" = mkOverride 1002 null;
        };

      };
    "kaniop.rs.v1beta1.KanidmSpecMailSenderAffinityNodeAffinityRequiredDuringSchedulingIgnoredDuringExecutionNodeSelectorTermsMatchExpressions" =
      {

        options = {
          "key" = mkOption {
            description = "The label key that the selector applies to.";
            type = types.str;
          };
          "operator" = mkOption {
            description = "Represents a key's relationship to a set of values. Valid operators are In, NotIn, Exists, DoesNotExist. Gt, and Lt.";
            type = types.str;
          };
          "values" = mkOption {
            description = "An array of string values. If the operator is In or NotIn, the values array must be non-empty. If the operator is Exists or DoesNotExist, the values array must be empty. If the operator is Gt or Lt, the values array must have a single element, which will be interpreted as an integer. This array is replaced during a strategic merge patch.";
            type = (types.nullOr (types.listOf types.str));
          };
        };

        config = {
          "values" = mkOverride 1002 null;
        };

      };
    "kaniop.rs.v1beta1.KanidmSpecMailSenderAffinityNodeAffinityRequiredDuringSchedulingIgnoredDuringExecutionNodeSelectorTermsMatchFields" =
      {

        options = {
          "key" = mkOption {
            description = "The label key that the selector applies to.";
            type = types.str;
          };
          "operator" = mkOption {
            description = "Represents a key's relationship to a set of values. Valid operators are In, NotIn, Exists, DoesNotExist. Gt, and Lt.";
            type = types.str;
          };
          "values" = mkOption {
            description = "An array of string values. If the operator is In or NotIn, the values array must be non-empty. If the operator is Exists or DoesNotExist, the values array must be empty. If the operator is Gt or Lt, the values array must have a single element, which will be interpreted as an integer. This array is replaced during a strategic merge patch.";
            type = (types.nullOr (types.listOf types.str));
          };
        };

        config = {
          "values" = mkOverride 1002 null;
        };

      };
    "kaniop.rs.v1beta1.KanidmSpecMailSenderAffinityPodAffinity" = {

      options = {
        "preferredDuringSchedulingIgnoredDuringExecution" = mkOption {
          description = "The scheduler will prefer to schedule pods to nodes that satisfy the affinity expressions specified by this field, but it may choose a node that violates one or more of the expressions. The node that is most preferred is the one with the greatest sum of weights, i.e. for each node that meets all of the scheduling requirements (resource request, requiredDuringScheduling affinity expressions, etc.), compute a sum by iterating through the elements of this field and adding \"weight\" to the sum if the node has pods which matches the corresponding podAffinityTerm; the node(s) with the highest sum are the most preferred.";
          type = (
            types.nullOr (
              types.listOf (
                submoduleOf "kaniop.rs.v1beta1.KanidmSpecMailSenderAffinityPodAffinityPreferredDuringSchedulingIgnoredDuringExecution"
              )
            )
          );
        };
        "requiredDuringSchedulingIgnoredDuringExecution" = mkOption {
          description = "If the affinity requirements specified by this field are not met at scheduling time, the pod will not be scheduled onto the node. If the affinity requirements specified by this field cease to be met at some point during pod execution (e.g. due to a pod label update), the system may or may not try to eventually evict the pod from its node. When there are multiple elements, the lists of nodes corresponding to each podAffinityTerm are intersected, i.e. all terms must be satisfied.";
          type = (
            types.nullOr (
              types.listOf (
                submoduleOf "kaniop.rs.v1beta1.KanidmSpecMailSenderAffinityPodAffinityRequiredDuringSchedulingIgnoredDuringExecution"
              )
            )
          );
        };
      };

      config = {
        "preferredDuringSchedulingIgnoredDuringExecution" = mkOverride 1002 null;
        "requiredDuringSchedulingIgnoredDuringExecution" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecMailSenderAffinityPodAffinityPreferredDuringSchedulingIgnoredDuringExecution" =
      {

        options = {
          "podAffinityTerm" = mkOption {
            description = "Required. A pod affinity term, associated with the corresponding weight.";
            type = (
              submoduleOf "kaniop.rs.v1beta1.KanidmSpecMailSenderAffinityPodAffinityPreferredDuringSchedulingIgnoredDuringExecutionPodAffinityTerm"
            );
          };
          "weight" = mkOption {
            description = "weight associated with matching the corresponding podAffinityTerm, in the range 1-100.";
            type = types.int;
          };
        };

        config = { };

      };
    "kaniop.rs.v1beta1.KanidmSpecMailSenderAffinityPodAffinityPreferredDuringSchedulingIgnoredDuringExecutionPodAffinityTerm" =
      {

        options = {
          "labelSelector" = mkOption {
            description = "A label query over a set of resources, in this case pods. If it's null, this PodAffinityTerm matches with no Pods.";
            type = (
              types.nullOr (
                submoduleOf "kaniop.rs.v1beta1.KanidmSpecMailSenderAffinityPodAffinityPreferredDuringSchedulingIgnoredDuringExecutionPodAffinityTermLabelSelector"
              )
            );
          };
          "matchLabelKeys" = mkOption {
            description = "MatchLabelKeys is a set of pod label keys to select which pods will be taken into consideration. The keys are used to lookup values from the incoming pod labels, those key-value labels are merged with `labelSelector` as `key in (value)` to select the group of existing pods which pods will be taken into consideration for the incoming pod's pod (anti) affinity. Keys that don't exist in the incoming pod labels will be ignored. The default value is empty. The same key is forbidden to exist in both matchLabelKeys and labelSelector. Also, matchLabelKeys cannot be set when labelSelector isn't set. This is a beta field and requires enabling MatchLabelKeysInPodAffinity feature gate (enabled by default).";
            type = (types.nullOr (types.listOf types.str));
          };
          "mismatchLabelKeys" = mkOption {
            description = "MismatchLabelKeys is a set of pod label keys to select which pods will be taken into consideration. The keys are used to lookup values from the incoming pod labels, those key-value labels are merged with `labelSelector` as `key notin (value)` to select the group of existing pods which pods will be taken into consideration for the incoming pod's pod (anti) affinity. Keys that don't exist in the incoming pod labels will be ignored. The default value is empty. The same key is forbidden to exist in both mismatchLabelKeys and labelSelector. Also, mismatchLabelKeys cannot be set when labelSelector isn't set. This is a beta field and requires enabling MatchLabelKeysInPodAffinity feature gate (enabled by default).";
            type = (types.nullOr (types.listOf types.str));
          };
          "namespaceSelector" = mkOption {
            description = "A label query over the set of namespaces that the term applies to. The term is applied to the union of the namespaces selected by this field and the ones listed in the namespaces field. null selector and null or empty namespaces list means \"this pod's namespace\". An empty selector ({}) matches all namespaces.";
            type = (
              types.nullOr (
                submoduleOf "kaniop.rs.v1beta1.KanidmSpecMailSenderAffinityPodAffinityPreferredDuringSchedulingIgnoredDuringExecutionPodAffinityTermNamespaceSelector"
              )
            );
          };
          "namespaces" = mkOption {
            description = "namespaces specifies a static list of namespace names that the term applies to. The term is applied to the union of the namespaces listed in this field and the ones selected by namespaceSelector. null or empty namespaces list and null namespaceSelector means \"this pod's namespace\".";
            type = (types.nullOr (types.listOf types.str));
          };
          "topologyKey" = mkOption {
            description = "This pod should be co-located (affinity) or not co-located (anti-affinity) with the pods matching the labelSelector in the specified namespaces, where co-located is defined as running on a node whose value of the label with key topologyKey matches that of any node on which any of the selected pods is running. Empty topologyKey is not allowed.";
            type = types.str;
          };
        };

        config = {
          "labelSelector" = mkOverride 1002 null;
          "matchLabelKeys" = mkOverride 1002 null;
          "mismatchLabelKeys" = mkOverride 1002 null;
          "namespaceSelector" = mkOverride 1002 null;
          "namespaces" = mkOverride 1002 null;
        };

      };
    "kaniop.rs.v1beta1.KanidmSpecMailSenderAffinityPodAffinityPreferredDuringSchedulingIgnoredDuringExecutionPodAffinityTermLabelSelector" =
      {

        options = {
          "matchExpressions" = mkOption {
            description = "matchExpressions is a list of label selector requirements. The requirements are ANDed.";
            type = (
              types.nullOr (
                types.listOf (
                  submoduleOf "kaniop.rs.v1beta1.KanidmSpecMailSenderAffinityPodAffinityPreferredDuringSchedulingIgnoredDuringExecutionPodAffinityTermLabelSelectorMatchExpressions"
                )
              )
            );
          };
          "matchLabels" = mkOption {
            description = "matchLabels is a map of {key,value} pairs. A single {key,value} in the matchLabels map is equivalent to an element of matchExpressions, whose key field is \"key\", the operator is \"In\", and the values array contains only \"value\". The requirements are ANDed.";
            type = (types.nullOr (types.attrsOf types.str));
          };
        };

        config = {
          "matchExpressions" = mkOverride 1002 null;
          "matchLabels" = mkOverride 1002 null;
        };

      };
    "kaniop.rs.v1beta1.KanidmSpecMailSenderAffinityPodAffinityPreferredDuringSchedulingIgnoredDuringExecutionPodAffinityTermLabelSelectorMatchExpressions" =
      {

        options = {
          "key" = mkOption {
            description = "key is the label key that the selector applies to.";
            type = types.str;
          };
          "operator" = mkOption {
            description = "operator represents a key's relationship to a set of values. Valid operators are In, NotIn, Exists and DoesNotExist.";
            type = types.str;
          };
          "values" = mkOption {
            description = "values is an array of string values. If the operator is In or NotIn, the values array must be non-empty. If the operator is Exists or DoesNotExist, the values array must be empty. This array is replaced during a strategic merge patch.";
            type = (types.nullOr (types.listOf types.str));
          };
        };

        config = {
          "values" = mkOverride 1002 null;
        };

      };
    "kaniop.rs.v1beta1.KanidmSpecMailSenderAffinityPodAffinityPreferredDuringSchedulingIgnoredDuringExecutionPodAffinityTermNamespaceSelector" =
      {

        options = {
          "matchExpressions" = mkOption {
            description = "matchExpressions is a list of label selector requirements. The requirements are ANDed.";
            type = (
              types.nullOr (
                types.listOf (
                  submoduleOf "kaniop.rs.v1beta1.KanidmSpecMailSenderAffinityPodAffinityPreferredDuringSchedulingIgnoredDuringExecutionPodAffinityTermNamespaceSelectorMatchExpressions"
                )
              )
            );
          };
          "matchLabels" = mkOption {
            description = "matchLabels is a map of {key,value} pairs. A single {key,value} in the matchLabels map is equivalent to an element of matchExpressions, whose key field is \"key\", the operator is \"In\", and the values array contains only \"value\". The requirements are ANDed.";
            type = (types.nullOr (types.attrsOf types.str));
          };
        };

        config = {
          "matchExpressions" = mkOverride 1002 null;
          "matchLabels" = mkOverride 1002 null;
        };

      };
    "kaniop.rs.v1beta1.KanidmSpecMailSenderAffinityPodAffinityPreferredDuringSchedulingIgnoredDuringExecutionPodAffinityTermNamespaceSelectorMatchExpressions" =
      {

        options = {
          "key" = mkOption {
            description = "key is the label key that the selector applies to.";
            type = types.str;
          };
          "operator" = mkOption {
            description = "operator represents a key's relationship to a set of values. Valid operators are In, NotIn, Exists and DoesNotExist.";
            type = types.str;
          };
          "values" = mkOption {
            description = "values is an array of string values. If the operator is In or NotIn, the values array must be non-empty. If the operator is Exists or DoesNotExist, the values array must be empty. This array is replaced during a strategic merge patch.";
            type = (types.nullOr (types.listOf types.str));
          };
        };

        config = {
          "values" = mkOverride 1002 null;
        };

      };
    "kaniop.rs.v1beta1.KanidmSpecMailSenderAffinityPodAffinityRequiredDuringSchedulingIgnoredDuringExecution" =
      {

        options = {
          "labelSelector" = mkOption {
            description = "A label query over a set of resources, in this case pods. If it's null, this PodAffinityTerm matches with no Pods.";
            type = (
              types.nullOr (
                submoduleOf "kaniop.rs.v1beta1.KanidmSpecMailSenderAffinityPodAffinityRequiredDuringSchedulingIgnoredDuringExecutionLabelSelector"
              )
            );
          };
          "matchLabelKeys" = mkOption {
            description = "MatchLabelKeys is a set of pod label keys to select which pods will be taken into consideration. The keys are used to lookup values from the incoming pod labels, those key-value labels are merged with `labelSelector` as `key in (value)` to select the group of existing pods which pods will be taken into consideration for the incoming pod's pod (anti) affinity. Keys that don't exist in the incoming pod labels will be ignored. The default value is empty. The same key is forbidden to exist in both matchLabelKeys and labelSelector. Also, matchLabelKeys cannot be set when labelSelector isn't set. This is a beta field and requires enabling MatchLabelKeysInPodAffinity feature gate (enabled by default).";
            type = (types.nullOr (types.listOf types.str));
          };
          "mismatchLabelKeys" = mkOption {
            description = "MismatchLabelKeys is a set of pod label keys to select which pods will be taken into consideration. The keys are used to lookup values from the incoming pod labels, those key-value labels are merged with `labelSelector` as `key notin (value)` to select the group of existing pods which pods will be taken into consideration for the incoming pod's pod (anti) affinity. Keys that don't exist in the incoming pod labels will be ignored. The default value is empty. The same key is forbidden to exist in both mismatchLabelKeys and labelSelector. Also, mismatchLabelKeys cannot be set when labelSelector isn't set. This is a beta field and requires enabling MatchLabelKeysInPodAffinity feature gate (enabled by default).";
            type = (types.nullOr (types.listOf types.str));
          };
          "namespaceSelector" = mkOption {
            description = "A label query over the set of namespaces that the term applies to. The term is applied to the union of the namespaces selected by this field and the ones listed in the namespaces field. null selector and null or empty namespaces list means \"this pod's namespace\". An empty selector ({}) matches all namespaces.";
            type = (
              types.nullOr (
                submoduleOf "kaniop.rs.v1beta1.KanidmSpecMailSenderAffinityPodAffinityRequiredDuringSchedulingIgnoredDuringExecutionNamespaceSelector"
              )
            );
          };
          "namespaces" = mkOption {
            description = "namespaces specifies a static list of namespace names that the term applies to. The term is applied to the union of the namespaces listed in this field and the ones selected by namespaceSelector. null or empty namespaces list and null namespaceSelector means \"this pod's namespace\".";
            type = (types.nullOr (types.listOf types.str));
          };
          "topologyKey" = mkOption {
            description = "This pod should be co-located (affinity) or not co-located (anti-affinity) with the pods matching the labelSelector in the specified namespaces, where co-located is defined as running on a node whose value of the label with key topologyKey matches that of any node on which any of the selected pods is running. Empty topologyKey is not allowed.";
            type = types.str;
          };
        };

        config = {
          "labelSelector" = mkOverride 1002 null;
          "matchLabelKeys" = mkOverride 1002 null;
          "mismatchLabelKeys" = mkOverride 1002 null;
          "namespaceSelector" = mkOverride 1002 null;
          "namespaces" = mkOverride 1002 null;
        };

      };
    "kaniop.rs.v1beta1.KanidmSpecMailSenderAffinityPodAffinityRequiredDuringSchedulingIgnoredDuringExecutionLabelSelector" =
      {

        options = {
          "matchExpressions" = mkOption {
            description = "matchExpressions is a list of label selector requirements. The requirements are ANDed.";
            type = (
              types.nullOr (
                types.listOf (
                  submoduleOf "kaniop.rs.v1beta1.KanidmSpecMailSenderAffinityPodAffinityRequiredDuringSchedulingIgnoredDuringExecutionLabelSelectorMatchExpressions"
                )
              )
            );
          };
          "matchLabels" = mkOption {
            description = "matchLabels is a map of {key,value} pairs. A single {key,value} in the matchLabels map is equivalent to an element of matchExpressions, whose key field is \"key\", the operator is \"In\", and the values array contains only \"value\". The requirements are ANDed.";
            type = (types.nullOr (types.attrsOf types.str));
          };
        };

        config = {
          "matchExpressions" = mkOverride 1002 null;
          "matchLabels" = mkOverride 1002 null;
        };

      };
    "kaniop.rs.v1beta1.KanidmSpecMailSenderAffinityPodAffinityRequiredDuringSchedulingIgnoredDuringExecutionLabelSelectorMatchExpressions" =
      {

        options = {
          "key" = mkOption {
            description = "key is the label key that the selector applies to.";
            type = types.str;
          };
          "operator" = mkOption {
            description = "operator represents a key's relationship to a set of values. Valid operators are In, NotIn, Exists and DoesNotExist.";
            type = types.str;
          };
          "values" = mkOption {
            description = "values is an array of string values. If the operator is In or NotIn, the values array must be non-empty. If the operator is Exists or DoesNotExist, the values array must be empty. This array is replaced during a strategic merge patch.";
            type = (types.nullOr (types.listOf types.str));
          };
        };

        config = {
          "values" = mkOverride 1002 null;
        };

      };
    "kaniop.rs.v1beta1.KanidmSpecMailSenderAffinityPodAffinityRequiredDuringSchedulingIgnoredDuringExecutionNamespaceSelector" =
      {

        options = {
          "matchExpressions" = mkOption {
            description = "matchExpressions is a list of label selector requirements. The requirements are ANDed.";
            type = (
              types.nullOr (
                types.listOf (
                  submoduleOf "kaniop.rs.v1beta1.KanidmSpecMailSenderAffinityPodAffinityRequiredDuringSchedulingIgnoredDuringExecutionNamespaceSelectorMatchExpressions"
                )
              )
            );
          };
          "matchLabels" = mkOption {
            description = "matchLabels is a map of {key,value} pairs. A single {key,value} in the matchLabels map is equivalent to an element of matchExpressions, whose key field is \"key\", the operator is \"In\", and the values array contains only \"value\". The requirements are ANDed.";
            type = (types.nullOr (types.attrsOf types.str));
          };
        };

        config = {
          "matchExpressions" = mkOverride 1002 null;
          "matchLabels" = mkOverride 1002 null;
        };

      };
    "kaniop.rs.v1beta1.KanidmSpecMailSenderAffinityPodAffinityRequiredDuringSchedulingIgnoredDuringExecutionNamespaceSelectorMatchExpressions" =
      {

        options = {
          "key" = mkOption {
            description = "key is the label key that the selector applies to.";
            type = types.str;
          };
          "operator" = mkOption {
            description = "operator represents a key's relationship to a set of values. Valid operators are In, NotIn, Exists and DoesNotExist.";
            type = types.str;
          };
          "values" = mkOption {
            description = "values is an array of string values. If the operator is In or NotIn, the values array must be non-empty. If the operator is Exists or DoesNotExist, the values array must be empty. This array is replaced during a strategic merge patch.";
            type = (types.nullOr (types.listOf types.str));
          };
        };

        config = {
          "values" = mkOverride 1002 null;
        };

      };
    "kaniop.rs.v1beta1.KanidmSpecMailSenderAffinityPodAntiAffinity" = {

      options = {
        "preferredDuringSchedulingIgnoredDuringExecution" = mkOption {
          description = "The scheduler will prefer to schedule pods to nodes that satisfy the anti-affinity expressions specified by this field, but it may choose a node that violates one or more of the expressions. The node that is most preferred is the one with the greatest sum of weights, i.e. for each node that meets all of the scheduling requirements (resource request, requiredDuringScheduling anti-affinity expressions, etc.), compute a sum by iterating through the elements of this field and adding \"weight\" to the sum if the node has pods which matches the corresponding podAffinityTerm; the node(s) with the highest sum are the most preferred.";
          type = (
            types.nullOr (
              types.listOf (
                submoduleOf "kaniop.rs.v1beta1.KanidmSpecMailSenderAffinityPodAntiAffinityPreferredDuringSchedulingIgnoredDuringExecution"
              )
            )
          );
        };
        "requiredDuringSchedulingIgnoredDuringExecution" = mkOption {
          description = "If the anti-affinity requirements specified by this field are not met at scheduling time, the pod will not be scheduled onto the node. If the anti-affinity requirements specified by this field cease to be met at some point during pod execution (e.g. due to a pod label update), the system may or may not try to eventually evict the pod from its node. When there are multiple elements, the lists of nodes corresponding to each podAffinityTerm are intersected, i.e. all terms must be satisfied.";
          type = (
            types.nullOr (
              types.listOf (
                submoduleOf "kaniop.rs.v1beta1.KanidmSpecMailSenderAffinityPodAntiAffinityRequiredDuringSchedulingIgnoredDuringExecution"
              )
            )
          );
        };
      };

      config = {
        "preferredDuringSchedulingIgnoredDuringExecution" = mkOverride 1002 null;
        "requiredDuringSchedulingIgnoredDuringExecution" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecMailSenderAffinityPodAntiAffinityPreferredDuringSchedulingIgnoredDuringExecution" =
      {

        options = {
          "podAffinityTerm" = mkOption {
            description = "Required. A pod affinity term, associated with the corresponding weight.";
            type = (
              submoduleOf "kaniop.rs.v1beta1.KanidmSpecMailSenderAffinityPodAntiAffinityPreferredDuringSchedulingIgnoredDuringExecutionPodAffinityTerm"
            );
          };
          "weight" = mkOption {
            description = "weight associated with matching the corresponding podAffinityTerm, in the range 1-100.";
            type = types.int;
          };
        };

        config = { };

      };
    "kaniop.rs.v1beta1.KanidmSpecMailSenderAffinityPodAntiAffinityPreferredDuringSchedulingIgnoredDuringExecutionPodAffinityTerm" =
      {

        options = {
          "labelSelector" = mkOption {
            description = "A label query over a set of resources, in this case pods. If it's null, this PodAffinityTerm matches with no Pods.";
            type = (
              types.nullOr (
                submoduleOf "kaniop.rs.v1beta1.KanidmSpecMailSenderAffinityPodAntiAffinityPreferredDuringSchedulingIgnoredDuringExecutionPodAffinityTermLabelSelector"
              )
            );
          };
          "matchLabelKeys" = mkOption {
            description = "MatchLabelKeys is a set of pod label keys to select which pods will be taken into consideration. The keys are used to lookup values from the incoming pod labels, those key-value labels are merged with `labelSelector` as `key in (value)` to select the group of existing pods which pods will be taken into consideration for the incoming pod's pod (anti) affinity. Keys that don't exist in the incoming pod labels will be ignored. The default value is empty. The same key is forbidden to exist in both matchLabelKeys and labelSelector. Also, matchLabelKeys cannot be set when labelSelector isn't set. This is a beta field and requires enabling MatchLabelKeysInPodAffinity feature gate (enabled by default).";
            type = (types.nullOr (types.listOf types.str));
          };
          "mismatchLabelKeys" = mkOption {
            description = "MismatchLabelKeys is a set of pod label keys to select which pods will be taken into consideration. The keys are used to lookup values from the incoming pod labels, those key-value labels are merged with `labelSelector` as `key notin (value)` to select the group of existing pods which pods will be taken into consideration for the incoming pod's pod (anti) affinity. Keys that don't exist in the incoming pod labels will be ignored. The default value is empty. The same key is forbidden to exist in both mismatchLabelKeys and labelSelector. Also, mismatchLabelKeys cannot be set when labelSelector isn't set. This is a beta field and requires enabling MatchLabelKeysInPodAffinity feature gate (enabled by default).";
            type = (types.nullOr (types.listOf types.str));
          };
          "namespaceSelector" = mkOption {
            description = "A label query over the set of namespaces that the term applies to. The term is applied to the union of the namespaces selected by this field and the ones listed in the namespaces field. null selector and null or empty namespaces list means \"this pod's namespace\". An empty selector ({}) matches all namespaces.";
            type = (
              types.nullOr (
                submoduleOf "kaniop.rs.v1beta1.KanidmSpecMailSenderAffinityPodAntiAffinityPreferredDuringSchedulingIgnoredDuringExecutionPodAffinityTermNamespaceSelector"
              )
            );
          };
          "namespaces" = mkOption {
            description = "namespaces specifies a static list of namespace names that the term applies to. The term is applied to the union of the namespaces listed in this field and the ones selected by namespaceSelector. null or empty namespaces list and null namespaceSelector means \"this pod's namespace\".";
            type = (types.nullOr (types.listOf types.str));
          };
          "topologyKey" = mkOption {
            description = "This pod should be co-located (affinity) or not co-located (anti-affinity) with the pods matching the labelSelector in the specified namespaces, where co-located is defined as running on a node whose value of the label with key topologyKey matches that of any node on which any of the selected pods is running. Empty topologyKey is not allowed.";
            type = types.str;
          };
        };

        config = {
          "labelSelector" = mkOverride 1002 null;
          "matchLabelKeys" = mkOverride 1002 null;
          "mismatchLabelKeys" = mkOverride 1002 null;
          "namespaceSelector" = mkOverride 1002 null;
          "namespaces" = mkOverride 1002 null;
        };

      };
    "kaniop.rs.v1beta1.KanidmSpecMailSenderAffinityPodAntiAffinityPreferredDuringSchedulingIgnoredDuringExecutionPodAffinityTermLabelSelector" =
      {

        options = {
          "matchExpressions" = mkOption {
            description = "matchExpressions is a list of label selector requirements. The requirements are ANDed.";
            type = (
              types.nullOr (
                types.listOf (
                  submoduleOf "kaniop.rs.v1beta1.KanidmSpecMailSenderAffinityPodAntiAffinityPreferredDuringSchedulingIgnoredDuringExecutionPodAffinityTermLabelSelectorMatchExpressions"
                )
              )
            );
          };
          "matchLabels" = mkOption {
            description = "matchLabels is a map of {key,value} pairs. A single {key,value} in the matchLabels map is equivalent to an element of matchExpressions, whose key field is \"key\", the operator is \"In\", and the values array contains only \"value\". The requirements are ANDed.";
            type = (types.nullOr (types.attrsOf types.str));
          };
        };

        config = {
          "matchExpressions" = mkOverride 1002 null;
          "matchLabels" = mkOverride 1002 null;
        };

      };
    "kaniop.rs.v1beta1.KanidmSpecMailSenderAffinityPodAntiAffinityPreferredDuringSchedulingIgnoredDuringExecutionPodAffinityTermLabelSelectorMatchExpressions" =
      {

        options = {
          "key" = mkOption {
            description = "key is the label key that the selector applies to.";
            type = types.str;
          };
          "operator" = mkOption {
            description = "operator represents a key's relationship to a set of values. Valid operators are In, NotIn, Exists and DoesNotExist.";
            type = types.str;
          };
          "values" = mkOption {
            description = "values is an array of string values. If the operator is In or NotIn, the values array must be non-empty. If the operator is Exists or DoesNotExist, the values array must be empty. This array is replaced during a strategic merge patch.";
            type = (types.nullOr (types.listOf types.str));
          };
        };

        config = {
          "values" = mkOverride 1002 null;
        };

      };
    "kaniop.rs.v1beta1.KanidmSpecMailSenderAffinityPodAntiAffinityPreferredDuringSchedulingIgnoredDuringExecutionPodAffinityTermNamespaceSelector" =
      {

        options = {
          "matchExpressions" = mkOption {
            description = "matchExpressions is a list of label selector requirements. The requirements are ANDed.";
            type = (
              types.nullOr (
                types.listOf (
                  submoduleOf "kaniop.rs.v1beta1.KanidmSpecMailSenderAffinityPodAntiAffinityPreferredDuringSchedulingIgnoredDuringExecutionPodAffinityTermNamespaceSelectorMatchExpressions"
                )
              )
            );
          };
          "matchLabels" = mkOption {
            description = "matchLabels is a map of {key,value} pairs. A single {key,value} in the matchLabels map is equivalent to an element of matchExpressions, whose key field is \"key\", the operator is \"In\", and the values array contains only \"value\". The requirements are ANDed.";
            type = (types.nullOr (types.attrsOf types.str));
          };
        };

        config = {
          "matchExpressions" = mkOverride 1002 null;
          "matchLabels" = mkOverride 1002 null;
        };

      };
    "kaniop.rs.v1beta1.KanidmSpecMailSenderAffinityPodAntiAffinityPreferredDuringSchedulingIgnoredDuringExecutionPodAffinityTermNamespaceSelectorMatchExpressions" =
      {

        options = {
          "key" = mkOption {
            description = "key is the label key that the selector applies to.";
            type = types.str;
          };
          "operator" = mkOption {
            description = "operator represents a key's relationship to a set of values. Valid operators are In, NotIn, Exists and DoesNotExist.";
            type = types.str;
          };
          "values" = mkOption {
            description = "values is an array of string values. If the operator is In or NotIn, the values array must be non-empty. If the operator is Exists or DoesNotExist, the values array must be empty. This array is replaced during a strategic merge patch.";
            type = (types.nullOr (types.listOf types.str));
          };
        };

        config = {
          "values" = mkOverride 1002 null;
        };

      };
    "kaniop.rs.v1beta1.KanidmSpecMailSenderAffinityPodAntiAffinityRequiredDuringSchedulingIgnoredDuringExecution" =
      {

        options = {
          "labelSelector" = mkOption {
            description = "A label query over a set of resources, in this case pods. If it's null, this PodAffinityTerm matches with no Pods.";
            type = (
              types.nullOr (
                submoduleOf "kaniop.rs.v1beta1.KanidmSpecMailSenderAffinityPodAntiAffinityRequiredDuringSchedulingIgnoredDuringExecutionLabelSelector"
              )
            );
          };
          "matchLabelKeys" = mkOption {
            description = "MatchLabelKeys is a set of pod label keys to select which pods will be taken into consideration. The keys are used to lookup values from the incoming pod labels, those key-value labels are merged with `labelSelector` as `key in (value)` to select the group of existing pods which pods will be taken into consideration for the incoming pod's pod (anti) affinity. Keys that don't exist in the incoming pod labels will be ignored. The default value is empty. The same key is forbidden to exist in both matchLabelKeys and labelSelector. Also, matchLabelKeys cannot be set when labelSelector isn't set. This is a beta field and requires enabling MatchLabelKeysInPodAffinity feature gate (enabled by default).";
            type = (types.nullOr (types.listOf types.str));
          };
          "mismatchLabelKeys" = mkOption {
            description = "MismatchLabelKeys is a set of pod label keys to select which pods will be taken into consideration. The keys are used to lookup values from the incoming pod labels, those key-value labels are merged with `labelSelector` as `key notin (value)` to select the group of existing pods which pods will be taken into consideration for the incoming pod's pod (anti) affinity. Keys that don't exist in the incoming pod labels will be ignored. The default value is empty. The same key is forbidden to exist in both mismatchLabelKeys and labelSelector. Also, mismatchLabelKeys cannot be set when labelSelector isn't set. This is a beta field and requires enabling MatchLabelKeysInPodAffinity feature gate (enabled by default).";
            type = (types.nullOr (types.listOf types.str));
          };
          "namespaceSelector" = mkOption {
            description = "A label query over the set of namespaces that the term applies to. The term is applied to the union of the namespaces selected by this field and the ones listed in the namespaces field. null selector and null or empty namespaces list means \"this pod's namespace\". An empty selector ({}) matches all namespaces.";
            type = (
              types.nullOr (
                submoduleOf "kaniop.rs.v1beta1.KanidmSpecMailSenderAffinityPodAntiAffinityRequiredDuringSchedulingIgnoredDuringExecutionNamespaceSelector"
              )
            );
          };
          "namespaces" = mkOption {
            description = "namespaces specifies a static list of namespace names that the term applies to. The term is applied to the union of the namespaces listed in this field and the ones selected by namespaceSelector. null or empty namespaces list and null namespaceSelector means \"this pod's namespace\".";
            type = (types.nullOr (types.listOf types.str));
          };
          "topologyKey" = mkOption {
            description = "This pod should be co-located (affinity) or not co-located (anti-affinity) with the pods matching the labelSelector in the specified namespaces, where co-located is defined as running on a node whose value of the label with key topologyKey matches that of any node on which any of the selected pods is running. Empty topologyKey is not allowed.";
            type = types.str;
          };
        };

        config = {
          "labelSelector" = mkOverride 1002 null;
          "matchLabelKeys" = mkOverride 1002 null;
          "mismatchLabelKeys" = mkOverride 1002 null;
          "namespaceSelector" = mkOverride 1002 null;
          "namespaces" = mkOverride 1002 null;
        };

      };
    "kaniop.rs.v1beta1.KanidmSpecMailSenderAffinityPodAntiAffinityRequiredDuringSchedulingIgnoredDuringExecutionLabelSelector" =
      {

        options = {
          "matchExpressions" = mkOption {
            description = "matchExpressions is a list of label selector requirements. The requirements are ANDed.";
            type = (
              types.nullOr (
                types.listOf (
                  submoduleOf "kaniop.rs.v1beta1.KanidmSpecMailSenderAffinityPodAntiAffinityRequiredDuringSchedulingIgnoredDuringExecutionLabelSelectorMatchExpressions"
                )
              )
            );
          };
          "matchLabels" = mkOption {
            description = "matchLabels is a map of {key,value} pairs. A single {key,value} in the matchLabels map is equivalent to an element of matchExpressions, whose key field is \"key\", the operator is \"In\", and the values array contains only \"value\". The requirements are ANDed.";
            type = (types.nullOr (types.attrsOf types.str));
          };
        };

        config = {
          "matchExpressions" = mkOverride 1002 null;
          "matchLabels" = mkOverride 1002 null;
        };

      };
    "kaniop.rs.v1beta1.KanidmSpecMailSenderAffinityPodAntiAffinityRequiredDuringSchedulingIgnoredDuringExecutionLabelSelectorMatchExpressions" =
      {

        options = {
          "key" = mkOption {
            description = "key is the label key that the selector applies to.";
            type = types.str;
          };
          "operator" = mkOption {
            description = "operator represents a key's relationship to a set of values. Valid operators are In, NotIn, Exists and DoesNotExist.";
            type = types.str;
          };
          "values" = mkOption {
            description = "values is an array of string values. If the operator is In or NotIn, the values array must be non-empty. If the operator is Exists or DoesNotExist, the values array must be empty. This array is replaced during a strategic merge patch.";
            type = (types.nullOr (types.listOf types.str));
          };
        };

        config = {
          "values" = mkOverride 1002 null;
        };

      };
    "kaniop.rs.v1beta1.KanidmSpecMailSenderAffinityPodAntiAffinityRequiredDuringSchedulingIgnoredDuringExecutionNamespaceSelector" =
      {

        options = {
          "matchExpressions" = mkOption {
            description = "matchExpressions is a list of label selector requirements. The requirements are ANDed.";
            type = (
              types.nullOr (
                types.listOf (
                  submoduleOf "kaniop.rs.v1beta1.KanidmSpecMailSenderAffinityPodAntiAffinityRequiredDuringSchedulingIgnoredDuringExecutionNamespaceSelectorMatchExpressions"
                )
              )
            );
          };
          "matchLabels" = mkOption {
            description = "matchLabels is a map of {key,value} pairs. A single {key,value} in the matchLabels map is equivalent to an element of matchExpressions, whose key field is \"key\", the operator is \"In\", and the values array contains only \"value\". The requirements are ANDed.";
            type = (types.nullOr (types.attrsOf types.str));
          };
        };

        config = {
          "matchExpressions" = mkOverride 1002 null;
          "matchLabels" = mkOverride 1002 null;
        };

      };
    "kaniop.rs.v1beta1.KanidmSpecMailSenderAffinityPodAntiAffinityRequiredDuringSchedulingIgnoredDuringExecutionNamespaceSelectorMatchExpressions" =
      {

        options = {
          "key" = mkOption {
            description = "key is the label key that the selector applies to.";
            type = types.str;
          };
          "operator" = mkOption {
            description = "operator represents a key's relationship to a set of values. Valid operators are In, NotIn, Exists and DoesNotExist.";
            type = types.str;
          };
          "values" = mkOption {
            description = "values is an array of string values. If the operator is In or NotIn, the values array must be non-empty. If the operator is Exists or DoesNotExist, the values array must be empty. This array is replaced during a strategic merge patch.";
            type = (types.nullOr (types.listOf types.str));
          };
        };

        config = {
          "values" = mkOverride 1002 null;
        };

      };
    "kaniop.rs.v1beta1.KanidmSpecMailSenderCaBundleRef" = {

      options = {
        "key" = mkOption {
          description = "Key in the ConfigMap containing a PEM-encoded CA bundle.";
          type = types.str;
        };
        "name" = mkOption {
          description = "Name of the ConfigMap containing trusted CA certificates.";
          type = types.str;
        };
      };

      config = { };

    };
    "kaniop.rs.v1beta1.KanidmSpecMailSenderCredentialsSecret" = {

      options = {
        "name" = mkOption {
          description = "Name of the Kubernetes secret containing SMTP credentials.";
          type = types.str;
        };
        "passwordKey" = mkOption {
          description = "Key in the secret containing the SMTP password.\nDefaults to \"password\".";
          type = (types.nullOr types.str);
        };
        "usernameKey" = mkOption {
          description = "Key in the secret containing the SMTP username.\nDefaults to \"username\".";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "passwordKey" = mkOverride 1002 null;
        "usernameKey" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecMailSenderResources" = {

      options = {
        "claims" = mkOption {
          description = "Claims lists the names of resources, defined in spec.resourceClaims, that are used by this container.\n\nThis is an alpha field and requires enabling the DynamicResourceAllocation feature gate.\n\nThis field is immutable. It can only be set for containers.";
          type = (
            types.nullOr (
              coerceAttrsOfSubmodulesToListByKey "kaniop.rs.v1beta1.KanidmSpecMailSenderResourcesClaims" "name"
                [ ]
            )
          );
          apply = attrsToList;
        };
        "limits" = mkOption {
          description = "Limits describes the maximum amount of compute resources allowed. More info: https://kubernetes.io/docs/concepts/configuration/manage-resources-containers/";
          type = (types.nullOr (types.attrsOf (types.either types.int types.str)));
        };
        "requests" = mkOption {
          description = "Requests describes the minimum amount of compute resources required. If Requests is omitted for a container, it defaults to Limits if that is explicitly specified, otherwise to an implementation-defined value. Requests cannot exceed Limits. More info: https://kubernetes.io/docs/concepts/configuration/manage-resources-containers/";
          type = (types.nullOr (types.attrsOf (types.either types.int types.str)));
        };
      };

      config = {
        "claims" = mkOverride 1002 null;
        "limits" = mkOverride 1002 null;
        "requests" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecMailSenderResourcesClaims" = {

      options = {
        "name" = mkOption {
          description = "Name must match the name of one entry in pod.spec.resourceClaims of the Pod where this field is used. It makes that resource available inside a container.";
          type = types.str;
        };
        "request" = mkOption {
          description = "Request is the name chosen for a request in the referenced claim. If empty, everything from the claim is made available, otherwise only the result of this request.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "request" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecMailSenderSecurityContext" = {

      options = {
        "allowPrivilegeEscalation" = mkOption {
          description = "AllowPrivilegeEscalation controls whether a process can gain more privileges than its parent process. This bool directly controls if the no_new_privs flag will be set on the container process. AllowPrivilegeEscalation is true always when the container is: 1) run as Privileged 2) has CAP_SYS_ADMIN Note that this field cannot be set when spec.os.name is windows.";
          type = (types.nullOr types.bool);
        };
        "appArmorProfile" = mkOption {
          description = "appArmorProfile is the AppArmor options to use by this container. If set, this profile overrides the pod's appArmorProfile. Note that this field cannot be set when spec.os.name is windows.";
          type = (
            types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecMailSenderSecurityContextAppArmorProfile")
          );
        };
        "capabilities" = mkOption {
          description = "The capabilities to add/drop when running containers. Defaults to the default set of capabilities granted by the container runtime. Note that this field cannot be set when spec.os.name is windows.";
          type = (
            types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecMailSenderSecurityContextCapabilities")
          );
        };
        "privileged" = mkOption {
          description = "Run container in privileged mode. Processes in privileged containers are essentially equivalent to root on the host. Defaults to false. Note that this field cannot be set when spec.os.name is windows.";
          type = (types.nullOr types.bool);
        };
        "procMount" = mkOption {
          description = "procMount denotes the type of proc mount to use for the containers. The default value is Default which uses the container runtime defaults for readonly paths and masked paths. This requires the ProcMountType feature flag to be enabled. Note that this field cannot be set when spec.os.name is windows.";
          type = (types.nullOr types.str);
        };
        "readOnlyRootFilesystem" = mkOption {
          description = "Whether this container has a read-only root filesystem. Default is false. Note that this field cannot be set when spec.os.name is windows.";
          type = (types.nullOr types.bool);
        };
        "runAsGroup" = mkOption {
          description = "The GID to run the entrypoint of the container process. Uses runtime default if unset. May also be set in PodSecurityContext.  If set in both SecurityContext and PodSecurityContext, the value specified in SecurityContext takes precedence. Note that this field cannot be set when spec.os.name is windows.";
          type = (types.nullOr types.int);
        };
        "runAsNonRoot" = mkOption {
          description = "Indicates that the container must run as a non-root user. If true, the Kubelet will validate the image at runtime to ensure that it does not run as UID 0 (root) and fail to start the container if it does. If unset or false, no such validation will be performed. May also be set in PodSecurityContext.  If set in both SecurityContext and PodSecurityContext, the value specified in SecurityContext takes precedence.";
          type = (types.nullOr types.bool);
        };
        "runAsUser" = mkOption {
          description = "The UID to run the entrypoint of the container process. Defaults to user specified in image metadata if unspecified. May also be set in PodSecurityContext.  If set in both SecurityContext and PodSecurityContext, the value specified in SecurityContext takes precedence. Note that this field cannot be set when spec.os.name is windows.";
          type = (types.nullOr types.int);
        };
        "seLinuxOptions" = mkOption {
          description = "The SELinux context to be applied to the container. If unspecified, the container runtime will allocate a random SELinux context for each container.  May also be set in PodSecurityContext.  If set in both SecurityContext and PodSecurityContext, the value specified in SecurityContext takes precedence. Note that this field cannot be set when spec.os.name is windows.";
          type = (
            types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecMailSenderSecurityContextSeLinuxOptions")
          );
        };
        "seccompProfile" = mkOption {
          description = "The seccomp options to use by this container. If seccomp options are provided at both the pod & container level, the container options override the pod options. Note that this field cannot be set when spec.os.name is windows.";
          type = (
            types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecMailSenderSecurityContextSeccompProfile")
          );
        };
        "windowsOptions" = mkOption {
          description = "The Windows specific settings applied to all containers. If unspecified, the options from the PodSecurityContext will be used. If set in both SecurityContext and PodSecurityContext, the value specified in SecurityContext takes precedence. Note that this field cannot be set when spec.os.name is linux.";
          type = (
            types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecMailSenderSecurityContextWindowsOptions")
          );
        };
      };

      config = {
        "allowPrivilegeEscalation" = mkOverride 1002 null;
        "appArmorProfile" = mkOverride 1002 null;
        "capabilities" = mkOverride 1002 null;
        "privileged" = mkOverride 1002 null;
        "procMount" = mkOverride 1002 null;
        "readOnlyRootFilesystem" = mkOverride 1002 null;
        "runAsGroup" = mkOverride 1002 null;
        "runAsNonRoot" = mkOverride 1002 null;
        "runAsUser" = mkOverride 1002 null;
        "seLinuxOptions" = mkOverride 1002 null;
        "seccompProfile" = mkOverride 1002 null;
        "windowsOptions" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecMailSenderSecurityContextAppArmorProfile" = {

      options = {
        "localhostProfile" = mkOption {
          description = "localhostProfile indicates a profile loaded on the node that should be used. The profile must be preconfigured on the node to work. Must match the loaded name of the profile. Must be set if and only if type is \"Localhost\".";
          type = (types.nullOr types.str);
        };
        "type" = mkOption {
          description = "type indicates which kind of AppArmor profile will be applied. Valid options are:\n  Localhost - a profile pre-loaded on the node.\n  RuntimeDefault - the container runtime's default profile.\n  Unconfined - no AppArmor enforcement.";
          type = types.str;
        };
      };

      config = {
        "localhostProfile" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecMailSenderSecurityContextCapabilities" = {

      options = {
        "add" = mkOption {
          description = "Added capabilities";
          type = (types.nullOr (types.listOf types.str));
        };
        "drop" = mkOption {
          description = "Removed capabilities";
          type = (types.nullOr (types.listOf types.str));
        };
      };

      config = {
        "add" = mkOverride 1002 null;
        "drop" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecMailSenderSecurityContextSeLinuxOptions" = {

      options = {
        "level" = mkOption {
          description = "Level is SELinux level label that applies to the container.";
          type = (types.nullOr types.str);
        };
        "role" = mkOption {
          description = "Role is a SELinux role label that applies to the container.";
          type = (types.nullOr types.str);
        };
        "type" = mkOption {
          description = "Type is a SELinux type label that applies to the container.";
          type = (types.nullOr types.str);
        };
        "user" = mkOption {
          description = "User is a SELinux user label that applies to the container.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "level" = mkOverride 1002 null;
        "role" = mkOverride 1002 null;
        "type" = mkOverride 1002 null;
        "user" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecMailSenderSecurityContextSeccompProfile" = {

      options = {
        "localhostProfile" = mkOption {
          description = "localhostProfile indicates a profile defined in a file on the node should be used. The profile must be preconfigured on the node to work. Must be a descending path, relative to the kubelet's configured seccomp profile location. Must be set if type is \"Localhost\". Must NOT be set for any other type.";
          type = (types.nullOr types.str);
        };
        "type" = mkOption {
          description = "type indicates which kind of seccomp profile will be applied. Valid options are:\n\nLocalhost - a profile defined in a file on the node should be used. RuntimeDefault - the container runtime default profile should be used. Unconfined - no profile should be applied.";
          type = types.str;
        };
      };

      config = {
        "localhostProfile" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecMailSenderSecurityContextWindowsOptions" = {

      options = {
        "gmsaCredentialSpec" = mkOption {
          description = "GMSACredentialSpec is where the GMSA admission webhook (https://github.com/kubernetes-sigs/windows-gmsa) inlines the contents of the GMSA credential spec named by the GMSACredentialSpecName field.";
          type = (types.nullOr types.str);
        };
        "gmsaCredentialSpecName" = mkOption {
          description = "GMSACredentialSpecName is the name of the GMSA credential spec to use.";
          type = (types.nullOr types.str);
        };
        "hostProcess" = mkOption {
          description = "HostProcess determines if a container should be run as a 'Host Process' container. All of a Pod's containers must have the same effective HostProcess value (it is not allowed to have a mix of HostProcess containers and non-HostProcess containers). In addition, if HostProcess is true then HostNetwork must also be set to true.";
          type = (types.nullOr types.bool);
        };
        "runAsUserName" = mkOption {
          description = "The UserName in Windows to run the entrypoint of the container process. Defaults to the user specified in image metadata if unspecified. May also be set in PodSecurityContext. If set in both SecurityContext and PodSecurityContext, the value specified in SecurityContext takes precedence.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "gmsaCredentialSpec" = mkOverride 1002 null;
        "gmsaCredentialSpecName" = mkOverride 1002 null;
        "hostProcess" = mkOverride 1002 null;
        "runAsUserName" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecMailSenderSmtpCaBundleRef" = {

      options = {
        "key" = mkOption {
          description = "Key in the ConfigMap containing a PEM-encoded CA bundle.";
          type = types.str;
        };
        "name" = mkOption {
          description = "Name of the ConfigMap containing trusted CA certificates.";
          type = types.str;
        };
      };

      config = { };

    };
    "kaniop.rs.v1beta1.KanidmSpecMailSenderTolerations" = {

      options = {
        "effect" = mkOption {
          description = "Effect indicates the taint effect to match. Empty means match all taint effects. When specified, allowed values are NoSchedule, PreferNoSchedule and NoExecute.";
          type = (types.nullOr types.str);
        };
        "key" = mkOption {
          description = "Key is the taint key that the toleration applies to. Empty means match all taint keys. If the key is empty, operator must be Exists; this combination means to match all values and all keys.";
          type = (types.nullOr types.str);
        };
        "operator" = mkOption {
          description = "Operator represents a key's relationship to the value. Valid operators are Exists and Equal. Defaults to Equal. Exists is equivalent to wildcard for value, so that a pod can tolerate all taints of a particular category.";
          type = (types.nullOr types.str);
        };
        "tolerationSeconds" = mkOption {
          description = "TolerationSeconds represents the period of time the toleration (which must be of effect NoExecute, otherwise this field is ignored) tolerates the taint. By default, it is not set, which means tolerate the taint forever (do not evict). Zero and negative values will be treated as 0 (evict immediately) by the system.";
          type = (types.nullOr types.int);
        };
        "value" = mkOption {
          description = "Value is the taint value the toleration matches to. If the operator is Exists, the value should be empty, otherwise just a regular string.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "effect" = mkOverride 1002 null;
        "key" = mkOverride 1002 null;
        "operator" = mkOverride 1002 null;
        "tolerationSeconds" = mkOverride 1002 null;
        "value" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecOauth2ClientNamespaceSelector" = {

      options = {
        "matchExpressions" = mkOption {
          description = "matchExpressions is a list of label selector requirements. The requirements are ANDed.";
          type = (
            types.nullOr (
              types.listOf (
                submoduleOf "kaniop.rs.v1beta1.KanidmSpecOauth2ClientNamespaceSelectorMatchExpressions"
              )
            )
          );
        };
        "matchLabels" = mkOption {
          description = "matchLabels is a map of {key,value} pairs. A single {key,value} in the matchLabels map is equivalent to an element of matchExpressions, whose key field is \"key\", the operator is \"In\", and the values array contains only \"value\". The requirements are ANDed.";
          type = (types.nullOr (types.attrsOf types.str));
        };
      };

      config = {
        "matchExpressions" = mkOverride 1002 null;
        "matchLabels" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecOauth2ClientNamespaceSelectorMatchExpressions" = {

      options = {
        "key" = mkOption {
          description = "key is the label key that the selector applies to.";
          type = types.str;
        };
        "operator" = mkOption {
          description = "operator represents a key's relationship to a set of values. Valid operators are In, NotIn, Exists and DoesNotExist.";
          type = types.str;
        };
        "values" = mkOption {
          description = "values is an array of string values. If the operator is In or NotIn, the values array must be non-empty. If the operator is Exists or DoesNotExist, the values array must be empty. This array is replaced during a strategic merge patch.";
          type = (types.nullOr (types.listOf types.str));
        };
      };

      config = {
        "values" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecPersistentVolumeClaimRetentionPolicy" = {

      options = {
        "whenDeleted" = mkOption {
          description = "WhenDeleted specifies what happens to PVCs created from StatefulSet VolumeClaimTemplates when the StatefulSet is deleted. The default policy of `Retain` causes PVCs to not be affected by StatefulSet deletion. The `Delete` policy causes those PVCs to be deleted.";
          type = (types.nullOr types.str);
        };
        "whenScaled" = mkOption {
          description = "WhenScaled specifies what happens to PVCs created from StatefulSet VolumeClaimTemplates when the StatefulSet is scaled down. The default policy of `Retain` causes PVCs to not be affected by a scaledown. The `Delete` policy causes the associated PVCs for any excess pods above the replica count to be deleted.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "whenDeleted" = mkOverride 1002 null;
        "whenScaled" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecPersonNamespaceSelector" = {

      options = {
        "matchExpressions" = mkOption {
          description = "matchExpressions is a list of label selector requirements. The requirements are ANDed.";
          type = (
            types.nullOr (
              types.listOf (submoduleOf "kaniop.rs.v1beta1.KanidmSpecPersonNamespaceSelectorMatchExpressions")
            )
          );
        };
        "matchLabels" = mkOption {
          description = "matchLabels is a map of {key,value} pairs. A single {key,value} in the matchLabels map is equivalent to an element of matchExpressions, whose key field is \"key\", the operator is \"In\", and the values array contains only \"value\". The requirements are ANDed.";
          type = (types.nullOr (types.attrsOf types.str));
        };
      };

      config = {
        "matchExpressions" = mkOverride 1002 null;
        "matchLabels" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecPersonNamespaceSelectorMatchExpressions" = {

      options = {
        "key" = mkOption {
          description = "key is the label key that the selector applies to.";
          type = types.str;
        };
        "operator" = mkOption {
          description = "operator represents a key's relationship to a set of values. Valid operators are In, NotIn, Exists and DoesNotExist.";
          type = types.str;
        };
        "values" = mkOption {
          description = "values is an array of string values. If the operator is In or NotIn, the values array must be non-empty. If the operator is Exists or DoesNotExist, the values array must be empty. This array is replaced during a strategic merge patch.";
          type = (types.nullOr (types.listOf types.str));
        };
      };

      config = {
        "values" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecRadiusServerNamespaceSelector" = {

      options = {
        "matchExpressions" = mkOption {
          description = "matchExpressions is a list of label selector requirements. The requirements are ANDed.";
          type = (
            types.nullOr (
              types.listOf (
                submoduleOf "kaniop.rs.v1beta1.KanidmSpecRadiusServerNamespaceSelectorMatchExpressions"
              )
            )
          );
        };
        "matchLabels" = mkOption {
          description = "matchLabels is a map of {key,value} pairs. A single {key,value} in the matchLabels map is equivalent to an element of matchExpressions, whose key field is \"key\", the operator is \"In\", and the values array contains only \"value\". The requirements are ANDed.";
          type = (types.nullOr (types.attrsOf types.str));
        };
      };

      config = {
        "matchExpressions" = mkOverride 1002 null;
        "matchLabels" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecRadiusServerNamespaceSelectorMatchExpressions" = {

      options = {
        "key" = mkOption {
          description = "key is the label key that the selector applies to.";
          type = types.str;
        };
        "operator" = mkOption {
          description = "operator represents a key's relationship to a set of values. Valid operators are In, NotIn, Exists and DoesNotExist.";
          type = types.str;
        };
        "values" = mkOption {
          description = "values is an array of string values. If the operator is In or NotIn, the values array must be non-empty. If the operator is Exists or DoesNotExist, the values array must be empty. This array is replaced during a strategic merge patch.";
          type = (types.nullOr (types.listOf types.str));
        };
      };

      config = {
        "values" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecRegionIngress" = {

      options = {
        "annotations" = mkOption {
          description = "Annotations is an unstructured key value map stored with a resource that may be set by\nexternal tools to store and retrieve arbitrary metadata. They are not queryable and should\nbe preserved when modifying objects.\nMore info: https://kubernetes.io/docs/concepts/overview/working-with-objects/annotations";
          type = (types.nullOr (types.attrsOf types.str));
        };
        "ingressClassName" = mkOption {
          description = "ingressClassName is the name of an IngressClass cluster resource. Ingress controller\nimplementations use this field to know whether they should be serving this Ingress resource,\nby a transitive connection (controller -\\> IngressClass -\\> Ingress resource). Although the\n`kubernetes.io/ingress.class` annotation (simple constant name) was never formally defined,\nit was widely supported by Ingress controllers to create a direct binding between Ingress\ncontroller and Ingress resources. Newly created Ingress resources should prefer using the\nfield. However, even though the annotation is officially deprecated, for backwards\ncompatibility reasons, ingress controllers should still honor that annotation if present.";
          type = (types.nullOr types.str);
        };
        "region" = mkOption {
          description = "Region identifier for this ingress. Used as a subdomain of the main Kanidm domain to route\ntraffic for a specific region.";
          type = types.str;
        };
        "tlsSecretName" = mkOption {
          description = "Defines the name of the secret that contains the TLS private key and certificate for the\nserver. If not defined, the default will be the Kanidm name appended with `-region-tls`.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "annotations" = mkOverride 1002 null;
        "ingressClassName" = mkOverride 1002 null;
        "tlsSecretName" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecReplicaGroups" = {

      options = {
        "affinity" = mkOption {
          description = "Defines the Pods' affinity scheduling rules if specified.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsAffinity"));
        };
        "name" = mkOption {
          description = "The name of the replica group.";
          type = types.str;
        };
        "nodeSelector" = mkOption {
          description = "Defines on which Nodes the Pods are scheduled.";
          type = (types.nullOr (types.attrsOf types.str));
        };
        "podAnnotations" = mkOption {
          description = "Annotations to add to the Pod template of the StatefulSet created for this replica group.\n\nThese annotations are applied to `spec.template.metadata.annotations` and override\ntop-level `podAnnotations` entries with the same key.\n\nThe operator-managed `kanidm.kaniop.rs/tls-secret-hash` annotation always takes precedence\nover user-provided values.\nMore info: https://kubernetes.io/docs/concepts/overview/working-with-objects/annotations";
          type = (types.nullOr (types.attrsOf types.str));
        };
        "podLabels" = mkOption {
          description = "Labels to add to the Pod template of the StatefulSet created for this replica group.\n\nThese override top-level `podLabels` entries with the same key.\nOperator-managed labels take precedence. Custom labels are not part of StatefulSet selectors.";
          type = (types.nullOr (types.attrsOf types.str));
        };
        "primaryNode" = mkOption {
          description = "If true, the first pod of the StatefulSet will be considered as the primary node.\nThe rest of the nodes are considered as secondary nodes.\nThis means that if database issues occur the content of the primary will take precedence\nover the rest of the nodes.\nThis is only valid for the WriteReplica role and can only be set to true for one\nreplica group or external replication node.\nDefaults to false.";
          type = (types.nullOr types.bool);
        };
        "priorityClassName" = mkOption {
          description = "Name of the Kubernetes PriorityClass for pods in this replica group.\nOverrides the cluster-wide priorityClassName when set.";
          type = (types.nullOr types.str);
        };
        "replicas" = mkOption {
          description = "Number of replicas to deploy for a Kanidm replica group.";
          type = types.int;
        };
        "resources" = mkOption {
          description = "Defines the resources requests and limits of the kanidm' container.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsResources"));
        };
        "role" = mkOption {
          description = "The Kanidm role of each node in the replica group.";
          type = (
            types.nullOr (
              types.enum [
                "write_replica"
                "write_replica_no_ui"
                "read_only_replica"
              ]
            )
          );
        };
        "services" = mkOption {
          description = "Service configuration for the replica group.\n- If not specified, pods use the default StatefulSet DNS for internal communication.\n- If specified, a Kubernetes Service of type LoadBalancer is created to expose replica\n  group pods externally.\n  This enables cross-cluster or multi-region access to replicas.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsServices"));
        };
        "statefulSetAnnotations" = mkOption {
          description = "Annotations to add to the StatefulSet created for this replica group.\n\nEach replica group gets its own StatefulSet; these annotations are applied only to the\nStatefulSet for this group.\nMore info: https://kubernetes.io/docs/concepts/overview/working-with-objects/annotations";
          type = (types.nullOr (types.attrsOf types.str));
        };
        "statefulSetLabels" = mkOption {
          description = "Labels to add to the StatefulSet created for this replica group.\n\nThese override top-level `statefulSetLabels` entries with the same key.\nOperator-managed labels take precedence.";
          type = (types.nullOr (types.attrsOf types.str));
        };
        "tolerations" = mkOption {
          description = "Defines the Pods' tolerations if specified.";
          type = (
            types.nullOr (types.listOf (submoduleOf "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsTolerations"))
          );
        };
        "topologySpreadConstraints" = mkOption {
          description = "Defines the pod's topology spread constraints if specified.";
          type = (
            types.nullOr (
              types.listOf (submoduleOf "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsTopologySpreadConstraints")
            )
          );
        };
      };

      config = {
        "affinity" = mkOverride 1002 null;
        "nodeSelector" = mkOverride 1002 null;
        "podAnnotations" = mkOverride 1002 null;
        "podLabels" = mkOverride 1002 null;
        "primaryNode" = mkOverride 1002 null;
        "priorityClassName" = mkOverride 1002 null;
        "resources" = mkOverride 1002 null;
        "role" = mkOverride 1002 null;
        "services" = mkOverride 1002 null;
        "statefulSetAnnotations" = mkOverride 1002 null;
        "statefulSetLabels" = mkOverride 1002 null;
        "tolerations" = mkOverride 1002 null;
        "topologySpreadConstraints" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsAffinity" = {

      options = {
        "nodeAffinity" = mkOption {
          description = "Describes node affinity scheduling rules for the pod.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsAffinityNodeAffinity"));
        };
        "podAffinity" = mkOption {
          description = "Describes pod affinity scheduling rules (e.g. co-locate this pod in the same node, zone, etc. as some other pod(s)).";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsAffinityPodAffinity"));
        };
        "podAntiAffinity" = mkOption {
          description = "Describes pod anti-affinity scheduling rules (e.g. avoid putting this pod in the same node, zone, etc. as some other pod(s)).";
          type = (
            types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsAffinityPodAntiAffinity")
          );
        };
      };

      config = {
        "nodeAffinity" = mkOverride 1002 null;
        "podAffinity" = mkOverride 1002 null;
        "podAntiAffinity" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsAffinityNodeAffinity" = {

      options = {
        "preferredDuringSchedulingIgnoredDuringExecution" = mkOption {
          description = "The scheduler will prefer to schedule pods to nodes that satisfy the affinity expressions specified by this field, but it may choose a node that violates one or more of the expressions. The node that is most preferred is the one with the greatest sum of weights, i.e. for each node that meets all of the scheduling requirements (resource request, requiredDuringScheduling affinity expressions, etc.), compute a sum by iterating through the elements of this field and adding \"weight\" to the sum if the node matches the corresponding matchExpressions; the node(s) with the highest sum are the most preferred.";
          type = (
            types.nullOr (
              types.listOf (
                submoduleOf "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsAffinityNodeAffinityPreferredDuringSchedulingIgnoredDuringExecution"
              )
            )
          );
        };
        "requiredDuringSchedulingIgnoredDuringExecution" = mkOption {
          description = "If the affinity requirements specified by this field are not met at scheduling time, the pod will not be scheduled onto the node. If the affinity requirements specified by this field cease to be met at some point during pod execution (e.g. due to an update), the system may or may not try to eventually evict the pod from its node.";
          type = (
            types.nullOr (
              submoduleOf "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsAffinityNodeAffinityRequiredDuringSchedulingIgnoredDuringExecution"
            )
          );
        };
      };

      config = {
        "preferredDuringSchedulingIgnoredDuringExecution" = mkOverride 1002 null;
        "requiredDuringSchedulingIgnoredDuringExecution" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsAffinityNodeAffinityPreferredDuringSchedulingIgnoredDuringExecution" =
      {

        options = {
          "preference" = mkOption {
            description = "A node selector term, associated with the corresponding weight.";
            type = (
              submoduleOf "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsAffinityNodeAffinityPreferredDuringSchedulingIgnoredDuringExecutionPreference"
            );
          };
          "weight" = mkOption {
            description = "Weight associated with matching the corresponding nodeSelectorTerm, in the range 1-100.";
            type = types.int;
          };
        };

        config = { };

      };
    "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsAffinityNodeAffinityPreferredDuringSchedulingIgnoredDuringExecutionPreference" =
      {

        options = {
          "matchExpressions" = mkOption {
            description = "A list of node selector requirements by node's labels.";
            type = (
              types.nullOr (
                types.listOf (
                  submoduleOf "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsAffinityNodeAffinityPreferredDuringSchedulingIgnoredDuringExecutionPreferenceMatchExpressions"
                )
              )
            );
          };
          "matchFields" = mkOption {
            description = "A list of node selector requirements by node's fields.";
            type = (
              types.nullOr (
                types.listOf (
                  submoduleOf "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsAffinityNodeAffinityPreferredDuringSchedulingIgnoredDuringExecutionPreferenceMatchFields"
                )
              )
            );
          };
        };

        config = {
          "matchExpressions" = mkOverride 1002 null;
          "matchFields" = mkOverride 1002 null;
        };

      };
    "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsAffinityNodeAffinityPreferredDuringSchedulingIgnoredDuringExecutionPreferenceMatchExpressions" =
      {

        options = {
          "key" = mkOption {
            description = "The label key that the selector applies to.";
            type = types.str;
          };
          "operator" = mkOption {
            description = "Represents a key's relationship to a set of values. Valid operators are In, NotIn, Exists, DoesNotExist. Gt, and Lt.";
            type = types.str;
          };
          "values" = mkOption {
            description = "An array of string values. If the operator is In or NotIn, the values array must be non-empty. If the operator is Exists or DoesNotExist, the values array must be empty. If the operator is Gt or Lt, the values array must have a single element, which will be interpreted as an integer. This array is replaced during a strategic merge patch.";
            type = (types.nullOr (types.listOf types.str));
          };
        };

        config = {
          "values" = mkOverride 1002 null;
        };

      };
    "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsAffinityNodeAffinityPreferredDuringSchedulingIgnoredDuringExecutionPreferenceMatchFields" =
      {

        options = {
          "key" = mkOption {
            description = "The label key that the selector applies to.";
            type = types.str;
          };
          "operator" = mkOption {
            description = "Represents a key's relationship to a set of values. Valid operators are In, NotIn, Exists, DoesNotExist. Gt, and Lt.";
            type = types.str;
          };
          "values" = mkOption {
            description = "An array of string values. If the operator is In or NotIn, the values array must be non-empty. If the operator is Exists or DoesNotExist, the values array must be empty. If the operator is Gt or Lt, the values array must have a single element, which will be interpreted as an integer. This array is replaced during a strategic merge patch.";
            type = (types.nullOr (types.listOf types.str));
          };
        };

        config = {
          "values" = mkOverride 1002 null;
        };

      };
    "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsAffinityNodeAffinityRequiredDuringSchedulingIgnoredDuringExecution" =
      {

        options = {
          "nodeSelectorTerms" = mkOption {
            description = "Required. A list of node selector terms. The terms are ORed.";
            type = (
              types.listOf (
                submoduleOf "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsAffinityNodeAffinityRequiredDuringSchedulingIgnoredDuringExecutionNodeSelectorTerms"
              )
            );
          };
        };

        config = { };

      };
    "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsAffinityNodeAffinityRequiredDuringSchedulingIgnoredDuringExecutionNodeSelectorTerms" =
      {

        options = {
          "matchExpressions" = mkOption {
            description = "A list of node selector requirements by node's labels.";
            type = (
              types.nullOr (
                types.listOf (
                  submoduleOf "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsAffinityNodeAffinityRequiredDuringSchedulingIgnoredDuringExecutionNodeSelectorTermsMatchExpressions"
                )
              )
            );
          };
          "matchFields" = mkOption {
            description = "A list of node selector requirements by node's fields.";
            type = (
              types.nullOr (
                types.listOf (
                  submoduleOf "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsAffinityNodeAffinityRequiredDuringSchedulingIgnoredDuringExecutionNodeSelectorTermsMatchFields"
                )
              )
            );
          };
        };

        config = {
          "matchExpressions" = mkOverride 1002 null;
          "matchFields" = mkOverride 1002 null;
        };

      };
    "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsAffinityNodeAffinityRequiredDuringSchedulingIgnoredDuringExecutionNodeSelectorTermsMatchExpressions" =
      {

        options = {
          "key" = mkOption {
            description = "The label key that the selector applies to.";
            type = types.str;
          };
          "operator" = mkOption {
            description = "Represents a key's relationship to a set of values. Valid operators are In, NotIn, Exists, DoesNotExist. Gt, and Lt.";
            type = types.str;
          };
          "values" = mkOption {
            description = "An array of string values. If the operator is In or NotIn, the values array must be non-empty. If the operator is Exists or DoesNotExist, the values array must be empty. If the operator is Gt or Lt, the values array must have a single element, which will be interpreted as an integer. This array is replaced during a strategic merge patch.";
            type = (types.nullOr (types.listOf types.str));
          };
        };

        config = {
          "values" = mkOverride 1002 null;
        };

      };
    "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsAffinityNodeAffinityRequiredDuringSchedulingIgnoredDuringExecutionNodeSelectorTermsMatchFields" =
      {

        options = {
          "key" = mkOption {
            description = "The label key that the selector applies to.";
            type = types.str;
          };
          "operator" = mkOption {
            description = "Represents a key's relationship to a set of values. Valid operators are In, NotIn, Exists, DoesNotExist. Gt, and Lt.";
            type = types.str;
          };
          "values" = mkOption {
            description = "An array of string values. If the operator is In or NotIn, the values array must be non-empty. If the operator is Exists or DoesNotExist, the values array must be empty. If the operator is Gt or Lt, the values array must have a single element, which will be interpreted as an integer. This array is replaced during a strategic merge patch.";
            type = (types.nullOr (types.listOf types.str));
          };
        };

        config = {
          "values" = mkOverride 1002 null;
        };

      };
    "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsAffinityPodAffinity" = {

      options = {
        "preferredDuringSchedulingIgnoredDuringExecution" = mkOption {
          description = "The scheduler will prefer to schedule pods to nodes that satisfy the affinity expressions specified by this field, but it may choose a node that violates one or more of the expressions. The node that is most preferred is the one with the greatest sum of weights, i.e. for each node that meets all of the scheduling requirements (resource request, requiredDuringScheduling affinity expressions, etc.), compute a sum by iterating through the elements of this field and adding \"weight\" to the sum if the node has pods which matches the corresponding podAffinityTerm; the node(s) with the highest sum are the most preferred.";
          type = (
            types.nullOr (
              types.listOf (
                submoduleOf "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsAffinityPodAffinityPreferredDuringSchedulingIgnoredDuringExecution"
              )
            )
          );
        };
        "requiredDuringSchedulingIgnoredDuringExecution" = mkOption {
          description = "If the affinity requirements specified by this field are not met at scheduling time, the pod will not be scheduled onto the node. If the affinity requirements specified by this field cease to be met at some point during pod execution (e.g. due to a pod label update), the system may or may not try to eventually evict the pod from its node. When there are multiple elements, the lists of nodes corresponding to each podAffinityTerm are intersected, i.e. all terms must be satisfied.";
          type = (
            types.nullOr (
              types.listOf (
                submoduleOf "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsAffinityPodAffinityRequiredDuringSchedulingIgnoredDuringExecution"
              )
            )
          );
        };
      };

      config = {
        "preferredDuringSchedulingIgnoredDuringExecution" = mkOverride 1002 null;
        "requiredDuringSchedulingIgnoredDuringExecution" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsAffinityPodAffinityPreferredDuringSchedulingIgnoredDuringExecution" =
      {

        options = {
          "podAffinityTerm" = mkOption {
            description = "Required. A pod affinity term, associated with the corresponding weight.";
            type = (
              submoduleOf "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsAffinityPodAffinityPreferredDuringSchedulingIgnoredDuringExecutionPodAffinityTerm"
            );
          };
          "weight" = mkOption {
            description = "weight associated with matching the corresponding podAffinityTerm, in the range 1-100.";
            type = types.int;
          };
        };

        config = { };

      };
    "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsAffinityPodAffinityPreferredDuringSchedulingIgnoredDuringExecutionPodAffinityTerm" =
      {

        options = {
          "labelSelector" = mkOption {
            description = "A label query over a set of resources, in this case pods. If it's null, this PodAffinityTerm matches with no Pods.";
            type = (
              types.nullOr (
                submoduleOf "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsAffinityPodAffinityPreferredDuringSchedulingIgnoredDuringExecutionPodAffinityTermLabelSelector"
              )
            );
          };
          "matchLabelKeys" = mkOption {
            description = "MatchLabelKeys is a set of pod label keys to select which pods will be taken into consideration. The keys are used to lookup values from the incoming pod labels, those key-value labels are merged with `labelSelector` as `key in (value)` to select the group of existing pods which pods will be taken into consideration for the incoming pod's pod (anti) affinity. Keys that don't exist in the incoming pod labels will be ignored. The default value is empty. The same key is forbidden to exist in both matchLabelKeys and labelSelector. Also, matchLabelKeys cannot be set when labelSelector isn't set. This is a beta field and requires enabling MatchLabelKeysInPodAffinity feature gate (enabled by default).";
            type = (types.nullOr (types.listOf types.str));
          };
          "mismatchLabelKeys" = mkOption {
            description = "MismatchLabelKeys is a set of pod label keys to select which pods will be taken into consideration. The keys are used to lookup values from the incoming pod labels, those key-value labels are merged with `labelSelector` as `key notin (value)` to select the group of existing pods which pods will be taken into consideration for the incoming pod's pod (anti) affinity. Keys that don't exist in the incoming pod labels will be ignored. The default value is empty. The same key is forbidden to exist in both mismatchLabelKeys and labelSelector. Also, mismatchLabelKeys cannot be set when labelSelector isn't set. This is a beta field and requires enabling MatchLabelKeysInPodAffinity feature gate (enabled by default).";
            type = (types.nullOr (types.listOf types.str));
          };
          "namespaceSelector" = mkOption {
            description = "A label query over the set of namespaces that the term applies to. The term is applied to the union of the namespaces selected by this field and the ones listed in the namespaces field. null selector and null or empty namespaces list means \"this pod's namespace\". An empty selector ({}) matches all namespaces.";
            type = (
              types.nullOr (
                submoduleOf "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsAffinityPodAffinityPreferredDuringSchedulingIgnoredDuringExecutionPodAffinityTermNamespaceSelector"
              )
            );
          };
          "namespaces" = mkOption {
            description = "namespaces specifies a static list of namespace names that the term applies to. The term is applied to the union of the namespaces listed in this field and the ones selected by namespaceSelector. null or empty namespaces list and null namespaceSelector means \"this pod's namespace\".";
            type = (types.nullOr (types.listOf types.str));
          };
          "topologyKey" = mkOption {
            description = "This pod should be co-located (affinity) or not co-located (anti-affinity) with the pods matching the labelSelector in the specified namespaces, where co-located is defined as running on a node whose value of the label with key topologyKey matches that of any node on which any of the selected pods is running. Empty topologyKey is not allowed.";
            type = types.str;
          };
        };

        config = {
          "labelSelector" = mkOverride 1002 null;
          "matchLabelKeys" = mkOverride 1002 null;
          "mismatchLabelKeys" = mkOverride 1002 null;
          "namespaceSelector" = mkOverride 1002 null;
          "namespaces" = mkOverride 1002 null;
        };

      };
    "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsAffinityPodAffinityPreferredDuringSchedulingIgnoredDuringExecutionPodAffinityTermLabelSelector" =
      {

        options = {
          "matchExpressions" = mkOption {
            description = "matchExpressions is a list of label selector requirements. The requirements are ANDed.";
            type = (
              types.nullOr (
                types.listOf (
                  submoduleOf "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsAffinityPodAffinityPreferredDuringSchedulingIgnoredDuringExecutionPodAffinityTermLabelSelectorMatchExpressions"
                )
              )
            );
          };
          "matchLabels" = mkOption {
            description = "matchLabels is a map of {key,value} pairs. A single {key,value} in the matchLabels map is equivalent to an element of matchExpressions, whose key field is \"key\", the operator is \"In\", and the values array contains only \"value\". The requirements are ANDed.";
            type = (types.nullOr (types.attrsOf types.str));
          };
        };

        config = {
          "matchExpressions" = mkOverride 1002 null;
          "matchLabels" = mkOverride 1002 null;
        };

      };
    "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsAffinityPodAffinityPreferredDuringSchedulingIgnoredDuringExecutionPodAffinityTermLabelSelectorMatchExpressions" =
      {

        options = {
          "key" = mkOption {
            description = "key is the label key that the selector applies to.";
            type = types.str;
          };
          "operator" = mkOption {
            description = "operator represents a key's relationship to a set of values. Valid operators are In, NotIn, Exists and DoesNotExist.";
            type = types.str;
          };
          "values" = mkOption {
            description = "values is an array of string values. If the operator is In or NotIn, the values array must be non-empty. If the operator is Exists or DoesNotExist, the values array must be empty. This array is replaced during a strategic merge patch.";
            type = (types.nullOr (types.listOf types.str));
          };
        };

        config = {
          "values" = mkOverride 1002 null;
        };

      };
    "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsAffinityPodAffinityPreferredDuringSchedulingIgnoredDuringExecutionPodAffinityTermNamespaceSelector" =
      {

        options = {
          "matchExpressions" = mkOption {
            description = "matchExpressions is a list of label selector requirements. The requirements are ANDed.";
            type = (
              types.nullOr (
                types.listOf (
                  submoduleOf "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsAffinityPodAffinityPreferredDuringSchedulingIgnoredDuringExecutionPodAffinityTermNamespaceSelectorMatchExpressions"
                )
              )
            );
          };
          "matchLabels" = mkOption {
            description = "matchLabels is a map of {key,value} pairs. A single {key,value} in the matchLabels map is equivalent to an element of matchExpressions, whose key field is \"key\", the operator is \"In\", and the values array contains only \"value\". The requirements are ANDed.";
            type = (types.nullOr (types.attrsOf types.str));
          };
        };

        config = {
          "matchExpressions" = mkOverride 1002 null;
          "matchLabels" = mkOverride 1002 null;
        };

      };
    "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsAffinityPodAffinityPreferredDuringSchedulingIgnoredDuringExecutionPodAffinityTermNamespaceSelectorMatchExpressions" =
      {

        options = {
          "key" = mkOption {
            description = "key is the label key that the selector applies to.";
            type = types.str;
          };
          "operator" = mkOption {
            description = "operator represents a key's relationship to a set of values. Valid operators are In, NotIn, Exists and DoesNotExist.";
            type = types.str;
          };
          "values" = mkOption {
            description = "values is an array of string values. If the operator is In or NotIn, the values array must be non-empty. If the operator is Exists or DoesNotExist, the values array must be empty. This array is replaced during a strategic merge patch.";
            type = (types.nullOr (types.listOf types.str));
          };
        };

        config = {
          "values" = mkOverride 1002 null;
        };

      };
    "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsAffinityPodAffinityRequiredDuringSchedulingIgnoredDuringExecution" =
      {

        options = {
          "labelSelector" = mkOption {
            description = "A label query over a set of resources, in this case pods. If it's null, this PodAffinityTerm matches with no Pods.";
            type = (
              types.nullOr (
                submoduleOf "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsAffinityPodAffinityRequiredDuringSchedulingIgnoredDuringExecutionLabelSelector"
              )
            );
          };
          "matchLabelKeys" = mkOption {
            description = "MatchLabelKeys is a set of pod label keys to select which pods will be taken into consideration. The keys are used to lookup values from the incoming pod labels, those key-value labels are merged with `labelSelector` as `key in (value)` to select the group of existing pods which pods will be taken into consideration for the incoming pod's pod (anti) affinity. Keys that don't exist in the incoming pod labels will be ignored. The default value is empty. The same key is forbidden to exist in both matchLabelKeys and labelSelector. Also, matchLabelKeys cannot be set when labelSelector isn't set. This is a beta field and requires enabling MatchLabelKeysInPodAffinity feature gate (enabled by default).";
            type = (types.nullOr (types.listOf types.str));
          };
          "mismatchLabelKeys" = mkOption {
            description = "MismatchLabelKeys is a set of pod label keys to select which pods will be taken into consideration. The keys are used to lookup values from the incoming pod labels, those key-value labels are merged with `labelSelector` as `key notin (value)` to select the group of existing pods which pods will be taken into consideration for the incoming pod's pod (anti) affinity. Keys that don't exist in the incoming pod labels will be ignored. The default value is empty. The same key is forbidden to exist in both mismatchLabelKeys and labelSelector. Also, mismatchLabelKeys cannot be set when labelSelector isn't set. This is a beta field and requires enabling MatchLabelKeysInPodAffinity feature gate (enabled by default).";
            type = (types.nullOr (types.listOf types.str));
          };
          "namespaceSelector" = mkOption {
            description = "A label query over the set of namespaces that the term applies to. The term is applied to the union of the namespaces selected by this field and the ones listed in the namespaces field. null selector and null or empty namespaces list means \"this pod's namespace\". An empty selector ({}) matches all namespaces.";
            type = (
              types.nullOr (
                submoduleOf "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsAffinityPodAffinityRequiredDuringSchedulingIgnoredDuringExecutionNamespaceSelector"
              )
            );
          };
          "namespaces" = mkOption {
            description = "namespaces specifies a static list of namespace names that the term applies to. The term is applied to the union of the namespaces listed in this field and the ones selected by namespaceSelector. null or empty namespaces list and null namespaceSelector means \"this pod's namespace\".";
            type = (types.nullOr (types.listOf types.str));
          };
          "topologyKey" = mkOption {
            description = "This pod should be co-located (affinity) or not co-located (anti-affinity) with the pods matching the labelSelector in the specified namespaces, where co-located is defined as running on a node whose value of the label with key topologyKey matches that of any node on which any of the selected pods is running. Empty topologyKey is not allowed.";
            type = types.str;
          };
        };

        config = {
          "labelSelector" = mkOverride 1002 null;
          "matchLabelKeys" = mkOverride 1002 null;
          "mismatchLabelKeys" = mkOverride 1002 null;
          "namespaceSelector" = mkOverride 1002 null;
          "namespaces" = mkOverride 1002 null;
        };

      };
    "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsAffinityPodAffinityRequiredDuringSchedulingIgnoredDuringExecutionLabelSelector" =
      {

        options = {
          "matchExpressions" = mkOption {
            description = "matchExpressions is a list of label selector requirements. The requirements are ANDed.";
            type = (
              types.nullOr (
                types.listOf (
                  submoduleOf "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsAffinityPodAffinityRequiredDuringSchedulingIgnoredDuringExecutionLabelSelectorMatchExpressions"
                )
              )
            );
          };
          "matchLabels" = mkOption {
            description = "matchLabels is a map of {key,value} pairs. A single {key,value} in the matchLabels map is equivalent to an element of matchExpressions, whose key field is \"key\", the operator is \"In\", and the values array contains only \"value\". The requirements are ANDed.";
            type = (types.nullOr (types.attrsOf types.str));
          };
        };

        config = {
          "matchExpressions" = mkOverride 1002 null;
          "matchLabels" = mkOverride 1002 null;
        };

      };
    "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsAffinityPodAffinityRequiredDuringSchedulingIgnoredDuringExecutionLabelSelectorMatchExpressions" =
      {

        options = {
          "key" = mkOption {
            description = "key is the label key that the selector applies to.";
            type = types.str;
          };
          "operator" = mkOption {
            description = "operator represents a key's relationship to a set of values. Valid operators are In, NotIn, Exists and DoesNotExist.";
            type = types.str;
          };
          "values" = mkOption {
            description = "values is an array of string values. If the operator is In or NotIn, the values array must be non-empty. If the operator is Exists or DoesNotExist, the values array must be empty. This array is replaced during a strategic merge patch.";
            type = (types.nullOr (types.listOf types.str));
          };
        };

        config = {
          "values" = mkOverride 1002 null;
        };

      };
    "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsAffinityPodAffinityRequiredDuringSchedulingIgnoredDuringExecutionNamespaceSelector" =
      {

        options = {
          "matchExpressions" = mkOption {
            description = "matchExpressions is a list of label selector requirements. The requirements are ANDed.";
            type = (
              types.nullOr (
                types.listOf (
                  submoduleOf "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsAffinityPodAffinityRequiredDuringSchedulingIgnoredDuringExecutionNamespaceSelectorMatchExpressions"
                )
              )
            );
          };
          "matchLabels" = mkOption {
            description = "matchLabels is a map of {key,value} pairs. A single {key,value} in the matchLabels map is equivalent to an element of matchExpressions, whose key field is \"key\", the operator is \"In\", and the values array contains only \"value\". The requirements are ANDed.";
            type = (types.nullOr (types.attrsOf types.str));
          };
        };

        config = {
          "matchExpressions" = mkOverride 1002 null;
          "matchLabels" = mkOverride 1002 null;
        };

      };
    "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsAffinityPodAffinityRequiredDuringSchedulingIgnoredDuringExecutionNamespaceSelectorMatchExpressions" =
      {

        options = {
          "key" = mkOption {
            description = "key is the label key that the selector applies to.";
            type = types.str;
          };
          "operator" = mkOption {
            description = "operator represents a key's relationship to a set of values. Valid operators are In, NotIn, Exists and DoesNotExist.";
            type = types.str;
          };
          "values" = mkOption {
            description = "values is an array of string values. If the operator is In or NotIn, the values array must be non-empty. If the operator is Exists or DoesNotExist, the values array must be empty. This array is replaced during a strategic merge patch.";
            type = (types.nullOr (types.listOf types.str));
          };
        };

        config = {
          "values" = mkOverride 1002 null;
        };

      };
    "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsAffinityPodAntiAffinity" = {

      options = {
        "preferredDuringSchedulingIgnoredDuringExecution" = mkOption {
          description = "The scheduler will prefer to schedule pods to nodes that satisfy the anti-affinity expressions specified by this field, but it may choose a node that violates one or more of the expressions. The node that is most preferred is the one with the greatest sum of weights, i.e. for each node that meets all of the scheduling requirements (resource request, requiredDuringScheduling anti-affinity expressions, etc.), compute a sum by iterating through the elements of this field and adding \"weight\" to the sum if the node has pods which matches the corresponding podAffinityTerm; the node(s) with the highest sum are the most preferred.";
          type = (
            types.nullOr (
              types.listOf (
                submoduleOf "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsAffinityPodAntiAffinityPreferredDuringSchedulingIgnoredDuringExecution"
              )
            )
          );
        };
        "requiredDuringSchedulingIgnoredDuringExecution" = mkOption {
          description = "If the anti-affinity requirements specified by this field are not met at scheduling time, the pod will not be scheduled onto the node. If the anti-affinity requirements specified by this field cease to be met at some point during pod execution (e.g. due to a pod label update), the system may or may not try to eventually evict the pod from its node. When there are multiple elements, the lists of nodes corresponding to each podAffinityTerm are intersected, i.e. all terms must be satisfied.";
          type = (
            types.nullOr (
              types.listOf (
                submoduleOf "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsAffinityPodAntiAffinityRequiredDuringSchedulingIgnoredDuringExecution"
              )
            )
          );
        };
      };

      config = {
        "preferredDuringSchedulingIgnoredDuringExecution" = mkOverride 1002 null;
        "requiredDuringSchedulingIgnoredDuringExecution" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsAffinityPodAntiAffinityPreferredDuringSchedulingIgnoredDuringExecution" =
      {

        options = {
          "podAffinityTerm" = mkOption {
            description = "Required. A pod affinity term, associated with the corresponding weight.";
            type = (
              submoduleOf "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsAffinityPodAntiAffinityPreferredDuringSchedulingIgnoredDuringExecutionPodAffinityTerm"
            );
          };
          "weight" = mkOption {
            description = "weight associated with matching the corresponding podAffinityTerm, in the range 1-100.";
            type = types.int;
          };
        };

        config = { };

      };
    "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsAffinityPodAntiAffinityPreferredDuringSchedulingIgnoredDuringExecutionPodAffinityTerm" =
      {

        options = {
          "labelSelector" = mkOption {
            description = "A label query over a set of resources, in this case pods. If it's null, this PodAffinityTerm matches with no Pods.";
            type = (
              types.nullOr (
                submoduleOf "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsAffinityPodAntiAffinityPreferredDuringSchedulingIgnoredDuringExecutionPodAffinityTermLabelSelector"
              )
            );
          };
          "matchLabelKeys" = mkOption {
            description = "MatchLabelKeys is a set of pod label keys to select which pods will be taken into consideration. The keys are used to lookup values from the incoming pod labels, those key-value labels are merged with `labelSelector` as `key in (value)` to select the group of existing pods which pods will be taken into consideration for the incoming pod's pod (anti) affinity. Keys that don't exist in the incoming pod labels will be ignored. The default value is empty. The same key is forbidden to exist in both matchLabelKeys and labelSelector. Also, matchLabelKeys cannot be set when labelSelector isn't set. This is a beta field and requires enabling MatchLabelKeysInPodAffinity feature gate (enabled by default).";
            type = (types.nullOr (types.listOf types.str));
          };
          "mismatchLabelKeys" = mkOption {
            description = "MismatchLabelKeys is a set of pod label keys to select which pods will be taken into consideration. The keys are used to lookup values from the incoming pod labels, those key-value labels are merged with `labelSelector` as `key notin (value)` to select the group of existing pods which pods will be taken into consideration for the incoming pod's pod (anti) affinity. Keys that don't exist in the incoming pod labels will be ignored. The default value is empty. The same key is forbidden to exist in both mismatchLabelKeys and labelSelector. Also, mismatchLabelKeys cannot be set when labelSelector isn't set. This is a beta field and requires enabling MatchLabelKeysInPodAffinity feature gate (enabled by default).";
            type = (types.nullOr (types.listOf types.str));
          };
          "namespaceSelector" = mkOption {
            description = "A label query over the set of namespaces that the term applies to. The term is applied to the union of the namespaces selected by this field and the ones listed in the namespaces field. null selector and null or empty namespaces list means \"this pod's namespace\". An empty selector ({}) matches all namespaces.";
            type = (
              types.nullOr (
                submoduleOf "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsAffinityPodAntiAffinityPreferredDuringSchedulingIgnoredDuringExecutionPodAffinityTermNamespaceSelector"
              )
            );
          };
          "namespaces" = mkOption {
            description = "namespaces specifies a static list of namespace names that the term applies to. The term is applied to the union of the namespaces listed in this field and the ones selected by namespaceSelector. null or empty namespaces list and null namespaceSelector means \"this pod's namespace\".";
            type = (types.nullOr (types.listOf types.str));
          };
          "topologyKey" = mkOption {
            description = "This pod should be co-located (affinity) or not co-located (anti-affinity) with the pods matching the labelSelector in the specified namespaces, where co-located is defined as running on a node whose value of the label with key topologyKey matches that of any node on which any of the selected pods is running. Empty topologyKey is not allowed.";
            type = types.str;
          };
        };

        config = {
          "labelSelector" = mkOverride 1002 null;
          "matchLabelKeys" = mkOverride 1002 null;
          "mismatchLabelKeys" = mkOverride 1002 null;
          "namespaceSelector" = mkOverride 1002 null;
          "namespaces" = mkOverride 1002 null;
        };

      };
    "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsAffinityPodAntiAffinityPreferredDuringSchedulingIgnoredDuringExecutionPodAffinityTermLabelSelector" =
      {

        options = {
          "matchExpressions" = mkOption {
            description = "matchExpressions is a list of label selector requirements. The requirements are ANDed.";
            type = (
              types.nullOr (
                types.listOf (
                  submoduleOf "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsAffinityPodAntiAffinityPreferredDuringSchedulingIgnoredDuringExecutionPodAffinityTermLabelSelectorMatchExpressions"
                )
              )
            );
          };
          "matchLabels" = mkOption {
            description = "matchLabels is a map of {key,value} pairs. A single {key,value} in the matchLabels map is equivalent to an element of matchExpressions, whose key field is \"key\", the operator is \"In\", and the values array contains only \"value\". The requirements are ANDed.";
            type = (types.nullOr (types.attrsOf types.str));
          };
        };

        config = {
          "matchExpressions" = mkOverride 1002 null;
          "matchLabels" = mkOverride 1002 null;
        };

      };
    "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsAffinityPodAntiAffinityPreferredDuringSchedulingIgnoredDuringExecutionPodAffinityTermLabelSelectorMatchExpressions" =
      {

        options = {
          "key" = mkOption {
            description = "key is the label key that the selector applies to.";
            type = types.str;
          };
          "operator" = mkOption {
            description = "operator represents a key's relationship to a set of values. Valid operators are In, NotIn, Exists and DoesNotExist.";
            type = types.str;
          };
          "values" = mkOption {
            description = "values is an array of string values. If the operator is In or NotIn, the values array must be non-empty. If the operator is Exists or DoesNotExist, the values array must be empty. This array is replaced during a strategic merge patch.";
            type = (types.nullOr (types.listOf types.str));
          };
        };

        config = {
          "values" = mkOverride 1002 null;
        };

      };
    "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsAffinityPodAntiAffinityPreferredDuringSchedulingIgnoredDuringExecutionPodAffinityTermNamespaceSelector" =
      {

        options = {
          "matchExpressions" = mkOption {
            description = "matchExpressions is a list of label selector requirements. The requirements are ANDed.";
            type = (
              types.nullOr (
                types.listOf (
                  submoduleOf "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsAffinityPodAntiAffinityPreferredDuringSchedulingIgnoredDuringExecutionPodAffinityTermNamespaceSelectorMatchExpressions"
                )
              )
            );
          };
          "matchLabels" = mkOption {
            description = "matchLabels is a map of {key,value} pairs. A single {key,value} in the matchLabels map is equivalent to an element of matchExpressions, whose key field is \"key\", the operator is \"In\", and the values array contains only \"value\". The requirements are ANDed.";
            type = (types.nullOr (types.attrsOf types.str));
          };
        };

        config = {
          "matchExpressions" = mkOverride 1002 null;
          "matchLabels" = mkOverride 1002 null;
        };

      };
    "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsAffinityPodAntiAffinityPreferredDuringSchedulingIgnoredDuringExecutionPodAffinityTermNamespaceSelectorMatchExpressions" =
      {

        options = {
          "key" = mkOption {
            description = "key is the label key that the selector applies to.";
            type = types.str;
          };
          "operator" = mkOption {
            description = "operator represents a key's relationship to a set of values. Valid operators are In, NotIn, Exists and DoesNotExist.";
            type = types.str;
          };
          "values" = mkOption {
            description = "values is an array of string values. If the operator is In or NotIn, the values array must be non-empty. If the operator is Exists or DoesNotExist, the values array must be empty. This array is replaced during a strategic merge patch.";
            type = (types.nullOr (types.listOf types.str));
          };
        };

        config = {
          "values" = mkOverride 1002 null;
        };

      };
    "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsAffinityPodAntiAffinityRequiredDuringSchedulingIgnoredDuringExecution" =
      {

        options = {
          "labelSelector" = mkOption {
            description = "A label query over a set of resources, in this case pods. If it's null, this PodAffinityTerm matches with no Pods.";
            type = (
              types.nullOr (
                submoduleOf "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsAffinityPodAntiAffinityRequiredDuringSchedulingIgnoredDuringExecutionLabelSelector"
              )
            );
          };
          "matchLabelKeys" = mkOption {
            description = "MatchLabelKeys is a set of pod label keys to select which pods will be taken into consideration. The keys are used to lookup values from the incoming pod labels, those key-value labels are merged with `labelSelector` as `key in (value)` to select the group of existing pods which pods will be taken into consideration for the incoming pod's pod (anti) affinity. Keys that don't exist in the incoming pod labels will be ignored. The default value is empty. The same key is forbidden to exist in both matchLabelKeys and labelSelector. Also, matchLabelKeys cannot be set when labelSelector isn't set. This is a beta field and requires enabling MatchLabelKeysInPodAffinity feature gate (enabled by default).";
            type = (types.nullOr (types.listOf types.str));
          };
          "mismatchLabelKeys" = mkOption {
            description = "MismatchLabelKeys is a set of pod label keys to select which pods will be taken into consideration. The keys are used to lookup values from the incoming pod labels, those key-value labels are merged with `labelSelector` as `key notin (value)` to select the group of existing pods which pods will be taken into consideration for the incoming pod's pod (anti) affinity. Keys that don't exist in the incoming pod labels will be ignored. The default value is empty. The same key is forbidden to exist in both mismatchLabelKeys and labelSelector. Also, mismatchLabelKeys cannot be set when labelSelector isn't set. This is a beta field and requires enabling MatchLabelKeysInPodAffinity feature gate (enabled by default).";
            type = (types.nullOr (types.listOf types.str));
          };
          "namespaceSelector" = mkOption {
            description = "A label query over the set of namespaces that the term applies to. The term is applied to the union of the namespaces selected by this field and the ones listed in the namespaces field. null selector and null or empty namespaces list means \"this pod's namespace\". An empty selector ({}) matches all namespaces.";
            type = (
              types.nullOr (
                submoduleOf "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsAffinityPodAntiAffinityRequiredDuringSchedulingIgnoredDuringExecutionNamespaceSelector"
              )
            );
          };
          "namespaces" = mkOption {
            description = "namespaces specifies a static list of namespace names that the term applies to. The term is applied to the union of the namespaces listed in this field and the ones selected by namespaceSelector. null or empty namespaces list and null namespaceSelector means \"this pod's namespace\".";
            type = (types.nullOr (types.listOf types.str));
          };
          "topologyKey" = mkOption {
            description = "This pod should be co-located (affinity) or not co-located (anti-affinity) with the pods matching the labelSelector in the specified namespaces, where co-located is defined as running on a node whose value of the label with key topologyKey matches that of any node on which any of the selected pods is running. Empty topologyKey is not allowed.";
            type = types.str;
          };
        };

        config = {
          "labelSelector" = mkOverride 1002 null;
          "matchLabelKeys" = mkOverride 1002 null;
          "mismatchLabelKeys" = mkOverride 1002 null;
          "namespaceSelector" = mkOverride 1002 null;
          "namespaces" = mkOverride 1002 null;
        };

      };
    "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsAffinityPodAntiAffinityRequiredDuringSchedulingIgnoredDuringExecutionLabelSelector" =
      {

        options = {
          "matchExpressions" = mkOption {
            description = "matchExpressions is a list of label selector requirements. The requirements are ANDed.";
            type = (
              types.nullOr (
                types.listOf (
                  submoduleOf "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsAffinityPodAntiAffinityRequiredDuringSchedulingIgnoredDuringExecutionLabelSelectorMatchExpressions"
                )
              )
            );
          };
          "matchLabels" = mkOption {
            description = "matchLabels is a map of {key,value} pairs. A single {key,value} in the matchLabels map is equivalent to an element of matchExpressions, whose key field is \"key\", the operator is \"In\", and the values array contains only \"value\". The requirements are ANDed.";
            type = (types.nullOr (types.attrsOf types.str));
          };
        };

        config = {
          "matchExpressions" = mkOverride 1002 null;
          "matchLabels" = mkOverride 1002 null;
        };

      };
    "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsAffinityPodAntiAffinityRequiredDuringSchedulingIgnoredDuringExecutionLabelSelectorMatchExpressions" =
      {

        options = {
          "key" = mkOption {
            description = "key is the label key that the selector applies to.";
            type = types.str;
          };
          "operator" = mkOption {
            description = "operator represents a key's relationship to a set of values. Valid operators are In, NotIn, Exists and DoesNotExist.";
            type = types.str;
          };
          "values" = mkOption {
            description = "values is an array of string values. If the operator is In or NotIn, the values array must be non-empty. If the operator is Exists or DoesNotExist, the values array must be empty. This array is replaced during a strategic merge patch.";
            type = (types.nullOr (types.listOf types.str));
          };
        };

        config = {
          "values" = mkOverride 1002 null;
        };

      };
    "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsAffinityPodAntiAffinityRequiredDuringSchedulingIgnoredDuringExecutionNamespaceSelector" =
      {

        options = {
          "matchExpressions" = mkOption {
            description = "matchExpressions is a list of label selector requirements. The requirements are ANDed.";
            type = (
              types.nullOr (
                types.listOf (
                  submoduleOf "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsAffinityPodAntiAffinityRequiredDuringSchedulingIgnoredDuringExecutionNamespaceSelectorMatchExpressions"
                )
              )
            );
          };
          "matchLabels" = mkOption {
            description = "matchLabels is a map of {key,value} pairs. A single {key,value} in the matchLabels map is equivalent to an element of matchExpressions, whose key field is \"key\", the operator is \"In\", and the values array contains only \"value\". The requirements are ANDed.";
            type = (types.nullOr (types.attrsOf types.str));
          };
        };

        config = {
          "matchExpressions" = mkOverride 1002 null;
          "matchLabels" = mkOverride 1002 null;
        };

      };
    "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsAffinityPodAntiAffinityRequiredDuringSchedulingIgnoredDuringExecutionNamespaceSelectorMatchExpressions" =
      {

        options = {
          "key" = mkOption {
            description = "key is the label key that the selector applies to.";
            type = types.str;
          };
          "operator" = mkOption {
            description = "operator represents a key's relationship to a set of values. Valid operators are In, NotIn, Exists and DoesNotExist.";
            type = types.str;
          };
          "values" = mkOption {
            description = "values is an array of string values. If the operator is In or NotIn, the values array must be non-empty. If the operator is Exists or DoesNotExist, the values array must be empty. This array is replaced during a strategic merge patch.";
            type = (types.nullOr (types.listOf types.str));
          };
        };

        config = {
          "values" = mkOverride 1002 null;
        };

      };
    "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsResources" = {

      options = {
        "claims" = mkOption {
          description = "Claims lists the names of resources, defined in spec.resourceClaims, that are used by this container.\n\nThis is an alpha field and requires enabling the DynamicResourceAllocation feature gate.\n\nThis field is immutable. It can only be set for containers.";
          type = (
            types.nullOr (
              coerceAttrsOfSubmodulesToListByKey "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsResourcesClaims" "name"
                [ ]
            )
          );
          apply = attrsToList;
        };
        "limits" = mkOption {
          description = "Limits describes the maximum amount of compute resources allowed. More info: https://kubernetes.io/docs/concepts/configuration/manage-resources-containers/";
          type = (types.nullOr (types.attrsOf (types.either types.int types.str)));
        };
        "requests" = mkOption {
          description = "Requests describes the minimum amount of compute resources required. If Requests is omitted for a container, it defaults to Limits if that is explicitly specified, otherwise to an implementation-defined value. Requests cannot exceed Limits. More info: https://kubernetes.io/docs/concepts/configuration/manage-resources-containers/";
          type = (types.nullOr (types.attrsOf (types.either types.int types.str)));
        };
      };

      config = {
        "claims" = mkOverride 1002 null;
        "limits" = mkOverride 1002 null;
        "requests" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsResourcesClaims" = {

      options = {
        "name" = mkOption {
          description = "Name must match the name of one entry in pod.spec.resourceClaims of the Pod where this field is used. It makes that resource available inside a container.";
          type = types.str;
        };
        "request" = mkOption {
          description = "Request is the name chosen for a request in the referenced claim. If empty, everything from the claim is made available, otherwise only the result of this request.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "request" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsServices" = {

      options = {
        "additionalLabels" = mkOption {
          description = "Map of string keys and values that can be used to organize and categorize (scope and\nselect) objects. May match selectors of replication controllers and services.\nMore info: https://kubernetes.io/docs/concepts/overview/working-with-objects/labels";
          type = (types.nullOr (types.attrsOf types.str));
        };
        "annotationsTemplate" = mkOption {
          description = "Annotations to apply to each Service for replica group pods.\n\nAvailable template variables:\n- `{replica_index}`: Index of the pod in the replica group\n- `{pod_name}`: Name of the pod\n- `{domain}`: Domain name";
          type = (types.nullOr (types.attrsOf types.str));
        };
        "replicationHostnameTemplate" = mkOption {
          description = "Hostname template for each Service created for replica group pods.\n\nAvailable template variables:\n- `{replica_index}`: Index of the pod in the replica group\n- `{pod_name}`: Name of the pod\n- `{domain}`: Domain name\n\nIf not set, the replication hostname defaults to the Service's external IP.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "additionalLabels" = mkOverride 1002 null;
        "annotationsTemplate" = mkOverride 1002 null;
        "replicationHostnameTemplate" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsTolerations" = {

      options = {
        "effect" = mkOption {
          description = "Effect indicates the taint effect to match. Empty means match all taint effects. When specified, allowed values are NoSchedule, PreferNoSchedule and NoExecute.";
          type = (types.nullOr types.str);
        };
        "key" = mkOption {
          description = "Key is the taint key that the toleration applies to. Empty means match all taint keys. If the key is empty, operator must be Exists; this combination means to match all values and all keys.";
          type = (types.nullOr types.str);
        };
        "operator" = mkOption {
          description = "Operator represents a key's relationship to the value. Valid operators are Exists and Equal. Defaults to Equal. Exists is equivalent to wildcard for value, so that a pod can tolerate all taints of a particular category.";
          type = (types.nullOr types.str);
        };
        "tolerationSeconds" = mkOption {
          description = "TolerationSeconds represents the period of time the toleration (which must be of effect NoExecute, otherwise this field is ignored) tolerates the taint. By default, it is not set, which means tolerate the taint forever (do not evict). Zero and negative values will be treated as 0 (evict immediately) by the system.";
          type = (types.nullOr types.int);
        };
        "value" = mkOption {
          description = "Value is the taint value the toleration matches to. If the operator is Exists, the value should be empty, otherwise just a regular string.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "effect" = mkOverride 1002 null;
        "key" = mkOverride 1002 null;
        "operator" = mkOverride 1002 null;
        "tolerationSeconds" = mkOverride 1002 null;
        "value" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsTopologySpreadConstraints" = {

      options = {
        "labelSelector" = mkOption {
          description = "LabelSelector is used to find matching pods. Pods that match this label selector are counted to determine the number of pods in their corresponding topology domain.";
          type = (
            types.nullOr (
              submoduleOf "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsTopologySpreadConstraintsLabelSelector"
            )
          );
        };
        "matchLabelKeys" = mkOption {
          description = "MatchLabelKeys is a set of pod label keys to select the pods over which spreading will be calculated. The keys are used to lookup values from the incoming pod labels, those key-value labels are ANDed with labelSelector to select the group of existing pods over which spreading will be calculated for the incoming pod. The same key is forbidden to exist in both MatchLabelKeys and LabelSelector. MatchLabelKeys cannot be set when LabelSelector isn't set. Keys that don't exist in the incoming pod labels will be ignored. A null or empty list means only match against labelSelector.\n\nThis is a beta field and requires the MatchLabelKeysInPodTopologySpread feature gate to be enabled (enabled by default).";
          type = (types.nullOr (types.listOf types.str));
        };
        "maxSkew" = mkOption {
          description = "MaxSkew describes the degree to which pods may be unevenly distributed. When `whenUnsatisfiable=DoNotSchedule`, it is the maximum permitted difference between the number of matching pods in the target topology and the global minimum. The global minimum is the minimum number of matching pods in an eligible domain or zero if the number of eligible domains is less than MinDomains. For example, in a 3-zone cluster, MaxSkew is set to 1, and pods with the same labelSelector spread as 2/2/1: In this case, the global minimum is 1. | zone1 | zone2 | zone3 | |  P P  |  P P  |   P   | - if MaxSkew is 1, incoming pod can only be scheduled to zone3 to become 2/2/2; scheduling it onto zone1(zone2) would make the ActualSkew(3-1) on zone1(zone2) violate MaxSkew(1). - if MaxSkew is 2, incoming pod can be scheduled onto any zone. When `whenUnsatisfiable=ScheduleAnyway`, it is used to give higher precedence to topologies that satisfy it. It's a required field. Default value is 1 and 0 is not allowed.";
          type = types.int;
        };
        "minDomains" = mkOption {
          description = "MinDomains indicates a minimum number of eligible domains. When the number of eligible domains with matching topology keys is less than minDomains, Pod Topology Spread treats \"global minimum\" as 0, and then the calculation of Skew is performed. And when the number of eligible domains with matching topology keys equals or greater than minDomains, this value has no effect on scheduling. As a result, when the number of eligible domains is less than minDomains, scheduler won't schedule more than maxSkew Pods to those domains. If value is nil, the constraint behaves as if MinDomains is equal to 1. Valid values are integers greater than 0. When value is not nil, WhenUnsatisfiable must be DoNotSchedule.\n\nFor example, in a 3-zone cluster, MaxSkew is set to 2, MinDomains is set to 5 and pods with the same labelSelector spread as 2/2/2: | zone1 | zone2 | zone3 | |  P P  |  P P  |  P P  | The number of domains is less than 5(MinDomains), so \"global minimum\" is treated as 0. In this situation, new pod with the same labelSelector cannot be scheduled, because computed skew will be 3(3 - 0) if new Pod is scheduled to any of the three zones, it will violate MaxSkew.";
          type = (types.nullOr types.int);
        };
        "nodeAffinityPolicy" = mkOption {
          description = "NodeAffinityPolicy indicates how we will treat Pod's nodeAffinity/nodeSelector when calculating pod topology spread skew. Options are: - Honor: only nodes matching nodeAffinity/nodeSelector are included in the calculations. - Ignore: nodeAffinity/nodeSelector are ignored. All nodes are included in the calculations.\n\nIf this value is nil, the behavior is equivalent to the Honor policy. This is a beta-level feature default enabled by the NodeInclusionPolicyInPodTopologySpread feature flag.";
          type = (types.nullOr types.str);
        };
        "nodeTaintsPolicy" = mkOption {
          description = "NodeTaintsPolicy indicates how we will treat node taints when calculating pod topology spread skew. Options are: - Honor: nodes without taints, along with tainted nodes for which the incoming pod has a toleration, are included. - Ignore: node taints are ignored. All nodes are included.\n\nIf this value is nil, the behavior is equivalent to the Ignore policy. This is a beta-level feature default enabled by the NodeInclusionPolicyInPodTopologySpread feature flag.";
          type = (types.nullOr types.str);
        };
        "topologyKey" = mkOption {
          description = "TopologyKey is the key of node labels. Nodes that have a label with this key and identical values are considered to be in the same topology. We consider each <key, value> as a \"bucket\", and try to put balanced number of pods into each bucket. We define a domain as a particular instance of a topology. Also, we define an eligible domain as a domain whose nodes meet the requirements of nodeAffinityPolicy and nodeTaintsPolicy. e.g. If TopologyKey is \"kubernetes.io/hostname\", each Node is a domain of that topology. And, if TopologyKey is \"topology.kubernetes.io/zone\", each zone is a domain of that topology. It's a required field.";
          type = types.str;
        };
        "whenUnsatisfiable" = mkOption {
          description = "WhenUnsatisfiable indicates how to deal with a pod if it doesn't satisfy the spread constraint. - DoNotSchedule (default) tells the scheduler not to schedule it. - ScheduleAnyway tells the scheduler to schedule the pod in any location,\n  but giving higher precedence to topologies that would help reduce the\n  skew.\nA constraint is considered \"Unsatisfiable\" for an incoming pod if and only if every possible node assignment for that pod would violate \"MaxSkew\" on some topology. For example, in a 3-zone cluster, MaxSkew is set to 1, and pods with the same labelSelector spread as 3/1/1: | zone1 | zone2 | zone3 | | P P P |   P   |   P   | If WhenUnsatisfiable is set to DoNotSchedule, incoming pod can only be scheduled to zone2(zone3) to become 3/2/1(3/1/2) as ActualSkew(2-1) on zone2(zone3) satisfies MaxSkew(1). In other words, the cluster can still be imbalanced, but scheduler won't make it *more* imbalanced. It's a required field.";
          type = types.str;
        };
      };

      config = {
        "labelSelector" = mkOverride 1002 null;
        "matchLabelKeys" = mkOverride 1002 null;
        "minDomains" = mkOverride 1002 null;
        "nodeAffinityPolicy" = mkOverride 1002 null;
        "nodeTaintsPolicy" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsTopologySpreadConstraintsLabelSelector" = {

      options = {
        "matchExpressions" = mkOption {
          description = "matchExpressions is a list of label selector requirements. The requirements are ANDed.";
          type = (
            types.nullOr (
              types.listOf (
                submoduleOf "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsTopologySpreadConstraintsLabelSelectorMatchExpressions"
              )
            )
          );
        };
        "matchLabels" = mkOption {
          description = "matchLabels is a map of {key,value} pairs. A single {key,value} in the matchLabels map is equivalent to an element of matchExpressions, whose key field is \"key\", the operator is \"In\", and the values array contains only \"value\". The requirements are ANDed.";
          type = (types.nullOr (types.attrsOf types.str));
        };
      };

      config = {
        "matchExpressions" = mkOverride 1002 null;
        "matchLabels" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecReplicaGroupsTopologySpreadConstraintsLabelSelectorMatchExpressions" =
      {

        options = {
          "key" = mkOption {
            description = "key is the label key that the selector applies to.";
            type = types.str;
          };
          "operator" = mkOption {
            description = "operator represents a key's relationship to a set of values. Valid operators are In, NotIn, Exists and DoesNotExist.";
            type = types.str;
          };
          "values" = mkOption {
            description = "values is an array of string values. If the operator is In or NotIn, the values array must be non-empty. If the operator is Exists or DoesNotExist, the values array must be empty. This array is replaced during a strategic merge patch.";
            type = (types.nullOr (types.listOf types.str));
          };
        };

        config = {
          "values" = mkOverride 1002 null;
        };

      };
    "kaniop.rs.v1beta1.KanidmSpecSecurityContext" = {

      options = {
        "appArmorProfile" = mkOption {
          description = "appArmorProfile is the AppArmor options to use by the containers in this pod. Note that this field cannot be set when spec.os.name is windows.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecSecurityContextAppArmorProfile"));
        };
        "fsGroup" = mkOption {
          description = "A special supplemental group that applies to all containers in a pod. Some volume types allow the Kubelet to change the ownership of that volume to be owned by the pod:\n\n1. The owning GID will be the FSGroup 2. The setgid bit is set (new files created in the volume will be owned by FSGroup) 3. The permission bits are OR'd with rw-rw----\n\nIf unset, the Kubelet will not modify the ownership and permissions of any volume. Note that this field cannot be set when spec.os.name is windows.";
          type = (types.nullOr types.int);
        };
        "fsGroupChangePolicy" = mkOption {
          description = "fsGroupChangePolicy defines behavior of changing ownership and permission of the volume before being exposed inside Pod. This field will only apply to volume types which support fsGroup based ownership(and permissions). It will have no effect on ephemeral volume types such as: secret, configmaps and emptydir. Valid values are \"OnRootMismatch\" and \"Always\". If not specified, \"Always\" is used. Note that this field cannot be set when spec.os.name is windows.";
          type = (types.nullOr types.str);
        };
        "runAsGroup" = mkOption {
          description = "The GID to run the entrypoint of the container process. Uses runtime default if unset. May also be set in SecurityContext.  If set in both SecurityContext and PodSecurityContext, the value specified in SecurityContext takes precedence for that container. Note that this field cannot be set when spec.os.name is windows.";
          type = (types.nullOr types.int);
        };
        "runAsNonRoot" = mkOption {
          description = "Indicates that the container must run as a non-root user. If true, the Kubelet will validate the image at runtime to ensure that it does not run as UID 0 (root) and fail to start the container if it does. If unset or false, no such validation will be performed. May also be set in SecurityContext.  If set in both SecurityContext and PodSecurityContext, the value specified in SecurityContext takes precedence.";
          type = (types.nullOr types.bool);
        };
        "runAsUser" = mkOption {
          description = "The UID to run the entrypoint of the container process. Defaults to user specified in image metadata if unspecified. May also be set in SecurityContext.  If set in both SecurityContext and PodSecurityContext, the value specified in SecurityContext takes precedence for that container. Note that this field cannot be set when spec.os.name is windows.";
          type = (types.nullOr types.int);
        };
        "seLinuxChangePolicy" = mkOption {
          description = "seLinuxChangePolicy defines how the container's SELinux label is applied to all volumes used by the Pod. It has no effect on nodes that do not support SELinux or to volumes does not support SELinux. Valid values are \"MountOption\" and \"Recursive\".\n\n\"Recursive\" means relabeling of all files on all Pod volumes by the container runtime. This may be slow for large volumes, but allows mixing privileged and unprivileged Pods sharing the same volume on the same node.\n\n\"MountOption\" mounts all eligible Pod volumes with `-o context` mount option. This requires all Pods that share the same volume to use the same SELinux label. It is not possible to share the same volume among privileged and unprivileged Pods. Eligible volumes are in-tree FibreChannel and iSCSI volumes, and all CSI volumes whose CSI driver announces SELinux support by setting spec.seLinuxMount: true in their CSIDriver instance. Other volumes are always re-labelled recursively. \"MountOption\" value is allowed only when SELinuxMount feature gate is enabled.\n\nIf not specified and SELinuxMount feature gate is enabled, \"MountOption\" is used. If not specified and SELinuxMount feature gate is disabled, \"MountOption\" is used for ReadWriteOncePod volumes and \"Recursive\" for all other volumes.\n\nThis field affects only Pods that have SELinux label set, either in PodSecurityContext or in SecurityContext of all containers.\n\nAll Pods that use the same volume should use the same seLinuxChangePolicy, otherwise some pods can get stuck in ContainerCreating state. Note that this field cannot be set when spec.os.name is windows.";
          type = (types.nullOr types.str);
        };
        "seLinuxOptions" = mkOption {
          description = "The SELinux context to be applied to all containers. If unspecified, the container runtime will allocate a random SELinux context for each container.  May also be set in SecurityContext.  If set in both SecurityContext and PodSecurityContext, the value specified in SecurityContext takes precedence for that container. Note that this field cannot be set when spec.os.name is windows.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecSecurityContextSeLinuxOptions"));
        };
        "seccompProfile" = mkOption {
          description = "The seccomp options to use by the containers in this pod. Note that this field cannot be set when spec.os.name is windows.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecSecurityContextSeccompProfile"));
        };
        "supplementalGroups" = mkOption {
          description = "A list of groups applied to the first process run in each container, in addition to the container's primary GID and fsGroup (if specified).  If the SupplementalGroupsPolicy feature is enabled, the supplementalGroupsPolicy field determines whether these are in addition to or instead of any group memberships defined in the container image. If unspecified, no additional groups are added, though group memberships defined in the container image may still be used, depending on the supplementalGroupsPolicy field. Note that this field cannot be set when spec.os.name is windows.";
          type = (types.nullOr (types.listOf types.int));
        };
        "supplementalGroupsPolicy" = mkOption {
          description = "Defines how supplemental groups of the first container processes are calculated. Valid values are \"Merge\" and \"Strict\". If not specified, \"Merge\" is used. (Alpha) Using the field requires the SupplementalGroupsPolicy feature gate to be enabled and the container runtime must implement support for this feature. Note that this field cannot be set when spec.os.name is windows.";
          type = (types.nullOr types.str);
        };
        "sysctls" = mkOption {
          description = "Sysctls hold a list of namespaced sysctls used for the pod. Pods with unsupported sysctls (by the container runtime) might fail to launch. Note that this field cannot be set when spec.os.name is windows.";
          type = (
            types.nullOr (
              coerceAttrsOfSubmodulesToListByKey "kaniop.rs.v1beta1.KanidmSpecSecurityContextSysctls" "name" [ ]
            )
          );
          apply = attrsToList;
        };
        "windowsOptions" = mkOption {
          description = "The Windows specific settings applied to all containers. If unspecified, the options within a container's SecurityContext will be used. If set in both SecurityContext and PodSecurityContext, the value specified in SecurityContext takes precedence. Note that this field cannot be set when spec.os.name is linux.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecSecurityContextWindowsOptions"));
        };
      };

      config = {
        "appArmorProfile" = mkOverride 1002 null;
        "fsGroup" = mkOverride 1002 null;
        "fsGroupChangePolicy" = mkOverride 1002 null;
        "runAsGroup" = mkOverride 1002 null;
        "runAsNonRoot" = mkOverride 1002 null;
        "runAsUser" = mkOverride 1002 null;
        "seLinuxChangePolicy" = mkOverride 1002 null;
        "seLinuxOptions" = mkOverride 1002 null;
        "seccompProfile" = mkOverride 1002 null;
        "supplementalGroups" = mkOverride 1002 null;
        "supplementalGroupsPolicy" = mkOverride 1002 null;
        "sysctls" = mkOverride 1002 null;
        "windowsOptions" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecSecurityContextAppArmorProfile" = {

      options = {
        "localhostProfile" = mkOption {
          description = "localhostProfile indicates a profile loaded on the node that should be used. The profile must be preconfigured on the node to work. Must match the loaded name of the profile. Must be set if and only if type is \"Localhost\".";
          type = (types.nullOr types.str);
        };
        "type" = mkOption {
          description = "type indicates which kind of AppArmor profile will be applied. Valid options are:\n  Localhost - a profile pre-loaded on the node.\n  RuntimeDefault - the container runtime's default profile.\n  Unconfined - no AppArmor enforcement.";
          type = types.str;
        };
      };

      config = {
        "localhostProfile" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecSecurityContextSeLinuxOptions" = {

      options = {
        "level" = mkOption {
          description = "Level is SELinux level label that applies to the container.";
          type = (types.nullOr types.str);
        };
        "role" = mkOption {
          description = "Role is a SELinux role label that applies to the container.";
          type = (types.nullOr types.str);
        };
        "type" = mkOption {
          description = "Type is a SELinux type label that applies to the container.";
          type = (types.nullOr types.str);
        };
        "user" = mkOption {
          description = "User is a SELinux user label that applies to the container.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "level" = mkOverride 1002 null;
        "role" = mkOverride 1002 null;
        "type" = mkOverride 1002 null;
        "user" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecSecurityContextSeccompProfile" = {

      options = {
        "localhostProfile" = mkOption {
          description = "localhostProfile indicates a profile defined in a file on the node should be used. The profile must be preconfigured on the node to work. Must be a descending path, relative to the kubelet's configured seccomp profile location. Must be set if type is \"Localhost\". Must NOT be set for any other type.";
          type = (types.nullOr types.str);
        };
        "type" = mkOption {
          description = "type indicates which kind of seccomp profile will be applied. Valid options are:\n\nLocalhost - a profile defined in a file on the node should be used. RuntimeDefault - the container runtime default profile should be used. Unconfined - no profile should be applied.";
          type = types.str;
        };
      };

      config = {
        "localhostProfile" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecSecurityContextSysctls" = {

      options = {
        "name" = mkOption {
          description = "Name of a property to set";
          type = types.str;
        };
        "value" = mkOption {
          description = "Value of a property to set";
          type = types.str;
        };
      };

      config = { };

    };
    "kaniop.rs.v1beta1.KanidmSpecSecurityContextWindowsOptions" = {

      options = {
        "gmsaCredentialSpec" = mkOption {
          description = "GMSACredentialSpec is where the GMSA admission webhook (https://github.com/kubernetes-sigs/windows-gmsa) inlines the contents of the GMSA credential spec named by the GMSACredentialSpecName field.";
          type = (types.nullOr types.str);
        };
        "gmsaCredentialSpecName" = mkOption {
          description = "GMSACredentialSpecName is the name of the GMSA credential spec to use.";
          type = (types.nullOr types.str);
        };
        "hostProcess" = mkOption {
          description = "HostProcess determines if a container should be run as a 'Host Process' container. All of a Pod's containers must have the same effective HostProcess value (it is not allowed to have a mix of HostProcess containers and non-HostProcess containers). In addition, if HostProcess is true then HostNetwork must also be set to true.";
          type = (types.nullOr types.bool);
        };
        "runAsUserName" = mkOption {
          description = "The UserName in Windows to run the entrypoint of the container process. Defaults to the user specified in image metadata if unspecified. May also be set in PodSecurityContext. If set in both SecurityContext and PodSecurityContext, the value specified in SecurityContext takes precedence.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "gmsaCredentialSpec" = mkOverride 1002 null;
        "gmsaCredentialSpecName" = mkOverride 1002 null;
        "hostProcess" = mkOverride 1002 null;
        "runAsUserName" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecService" = {

      options = {
        "additionalLabels" = mkOption {
          description = "Map of string keys and values that can be used to organize and categorize (scope and\nselect) objects. May match selectors of replication controllers and services.\nMore info: https://kubernetes.io/docs/concepts/overview/working-with-objects/labels";
          type = (types.nullOr (types.attrsOf types.str));
        };
        "annotations" = mkOption {
          description = "Annotations is an unstructured key value map stored with a resource that may be set by\nexternal tools to store and retrieve arbitrary metadata. They are not queryable and should\nbe preserved when modifying objects.\nMore info: https://kubernetes.io/docs/concepts/overview/working-with-objects/annotations";
          type = (types.nullOr (types.attrsOf types.str));
        };
        "type" = mkOption {
          description = "Specify the Service's type where the Kanidm Service is exposed\nPlease note that some Ingress controllers like https://github.com/kubernetes/ingress-gce\nforces you to expose your Service on a NodePort\nDefaults to ClusterIP. Valid options are ExternalName, ClusterIP, NodePort, and\nLoadBalancer. \"ClusterIP\" allocates a cluster-internal IP address for load-balancing to\nendpoints. Endpoints are determined by the selector or if that is not specified, by manual\nconstruction of an Endpoints object or EndpointSlice objects. If clusterIP is \"None\",\nno virtual IP is allocated and the endpoints are published as a set of endpoints rather\nthan a virtual IP. \"NodePort\" builds on ClusterIP and allocates a port on every node which\nroutes to the same endpoints as the clusterIP. \"LoadBalancer\" builds on NodePort and creates\nan external load-balancer (if supported in the current cloud) which routes to the same\nendpoints as the clusterIP. \"ExternalName\" aliases this service to the specified\nexternalName. Several other fields do not apply to ExternalName services.\nMore info: https://kubernetes.io/docs/concepts/services-networking/service/#publishing-services-service-types";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "additionalLabels" = mkOverride 1002 null;
        "annotations" = mkOverride 1002 null;
        "type" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecServiceAccountNamespaceSelector" = {

      options = {
        "matchExpressions" = mkOption {
          description = "matchExpressions is a list of label selector requirements. The requirements are ANDed.";
          type = (
            types.nullOr (
              types.listOf (
                submoduleOf "kaniop.rs.v1beta1.KanidmSpecServiceAccountNamespaceSelectorMatchExpressions"
              )
            )
          );
        };
        "matchLabels" = mkOption {
          description = "matchLabels is a map of {key,value} pairs. A single {key,value} in the matchLabels map is equivalent to an element of matchExpressions, whose key field is \"key\", the operator is \"In\", and the values array contains only \"value\". The requirements are ANDed.";
          type = (types.nullOr (types.attrsOf types.str));
        };
      };

      config = {
        "matchExpressions" = mkOverride 1002 null;
        "matchLabels" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecServiceAccountNamespaceSelectorMatchExpressions" = {

      options = {
        "key" = mkOption {
          description = "key is the label key that the selector applies to.";
          type = types.str;
        };
        "operator" = mkOption {
          description = "operator represents a key's relationship to a set of values. Valid operators are In, NotIn, Exists and DoesNotExist.";
          type = types.str;
        };
        "values" = mkOption {
          description = "values is an array of string values. If the operator is In or NotIn, the values array must be non-empty. If the operator is Exists or DoesNotExist, the values array must be empty. This array is replaced during a strategic merge patch.";
          type = (types.nullOr (types.listOf types.str));
        };
      };

      config = {
        "values" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecStorage" = {

      options = {
        "emptyDir" = mkOption {
          description = "EmptyDirVolumeSource to be used by the StatefulSet. If specified, it takes precedence over\n`ephemeral` and `volumeClaimTemplate`.\nMore info: https://kubernetes.io/docs/concepts/storage/volumes/#emptydir";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecStorageEmptyDir"));
        };
        "ephemeral" = mkOption {
          description = "EphemeralVolumeSource to be used by the StatefulSet.\nMore info: https://kubernetes.io/docs/concepts/storage/ephemeral-volumes/#generic-ephemeral-volumes";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecStorageEphemeral"));
        };
        "volumeClaimTemplate" = mkOption {
          description = "Defines the PVC spec to be used by the Kanidm StatefulSets. The easiest way to use a volume\nthat cannot be automatically provisioned is to use a label selector alongside manually\ncreated PersistentVolumes.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecStorageVolumeClaimTemplate"));
        };
      };

      config = {
        "emptyDir" = mkOverride 1002 null;
        "ephemeral" = mkOverride 1002 null;
        "volumeClaimTemplate" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecStorageEmptyDir" = {

      options = {
        "medium" = mkOption {
          description = "medium represents what type of storage medium should back this directory. The default is \"\" which means to use the node's default medium. Must be an empty string (default) or Memory. More info: https://kubernetes.io/docs/concepts/storage/volumes#emptydir";
          type = (types.nullOr types.str);
        };
        "sizeLimit" = mkOption {
          description = "sizeLimit is the total amount of local storage required for this EmptyDir volume. The size limit is also applicable for memory medium. The maximum usage on memory medium EmptyDir would be the minimum value between the SizeLimit specified here and the sum of memory limits of all containers in a pod. The default is nil which means that the limit is undefined. More info: https://kubernetes.io/docs/concepts/storage/volumes#emptydir";
          type = (types.nullOr (types.either types.int types.str));
        };
      };

      config = {
        "medium" = mkOverride 1002 null;
        "sizeLimit" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecStorageEphemeral" = {

      options = {
        "volumeClaimTemplate" = mkOption {
          description = "Will be used to create a stand-alone PVC to provision the volume. The pod in which this EphemeralVolumeSource is embedded will be the owner of the PVC, i.e. the PVC will be deleted together with the pod.  The name of the PVC will be `<pod name>-<volume name>` where `<volume name>` is the name from the `PodSpec.Volumes` array entry. Pod validation will reject the pod if the concatenated name is not valid for a PVC (for example, too long).\n\nAn existing PVC with that name that is not owned by the pod will *not* be used for the pod to avoid using an unrelated volume by mistake. Starting the pod is then blocked until the unrelated PVC is removed. If such a pre-created PVC is meant to be used by the pod, the PVC has to updated with an owner reference to the pod once the pod exists. Normally this should not be necessary, but it may be useful when manually reconstructing a broken cluster.\n\nThis field is read-only and no changes will be made by Kubernetes to the PVC after it has been created.\n\nRequired, must not be nil.";
          type = (
            types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecStorageEphemeralVolumeClaimTemplate")
          );
        };
      };

      config = {
        "volumeClaimTemplate" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecStorageEphemeralVolumeClaimTemplate" = {

      options = {
        "metadata" = mkOption {
          description = "May contain labels and annotations that will be copied into the PVC when creating it. No other fields are allowed and will be rejected during validation.";
          type = (
            types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecStorageEphemeralVolumeClaimTemplateMetadata")
          );
        };
        "spec" = mkOption {
          description = "The specification for the PersistentVolumeClaim. The entire content is copied unchanged into the PVC that gets created from this template. The same fields as in a PersistentVolumeClaim are also valid here.";
          type = (submoduleOf "kaniop.rs.v1beta1.KanidmSpecStorageEphemeralVolumeClaimTemplateSpec");
        };
      };

      config = {
        "metadata" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecStorageEphemeralVolumeClaimTemplateMetadata" = {

      options = {
        "annotations" = mkOption {
          description = "Annotations is an unstructured key value map stored with a resource that may be set by external tools to store and retrieve arbitrary metadata. They are not queryable and should be preserved when modifying objects. More info: https://kubernetes.io/docs/concepts/overview/working-with-objects/annotations";
          type = (types.nullOr (types.attrsOf types.str));
        };
        "creationTimestamp" = mkOption {
          description = "CreationTimestamp is a timestamp representing the server time when this object was created. It is not guaranteed to be set in happens-before order across separate operations. Clients may not set this value. It is represented in RFC3339 form and is in UTC.\n\nPopulated by the system. Read-only. Null for lists. More info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#metadata";
          type = (types.nullOr types.str);
        };
        "deletionGracePeriodSeconds" = mkOption {
          description = "Number of seconds allowed for this object to gracefully terminate before it will be removed from the system. Only set when deletionTimestamp is also set. May only be shortened. Read-only.";
          type = (types.nullOr types.int);
        };
        "deletionTimestamp" = mkOption {
          description = "DeletionTimestamp is RFC 3339 date and time at which this resource will be deleted. This field is set by the server when a graceful deletion is requested by the user, and is not directly settable by a client. The resource is expected to be deleted (no longer visible from resource lists, and not reachable by name) after the time in this field, once the finalizers list is empty. As long as the finalizers list contains items, deletion is blocked. Once the deletionTimestamp is set, this value may not be unset or be set further into the future, although it may be shortened or the resource may be deleted prior to this time. For example, a user may request that a pod is deleted in 30 seconds. The Kubelet will react by sending a graceful termination signal to the containers in the pod. After that 30 seconds, the Kubelet will send a hard termination signal (SIGKILL) to the container and after cleanup, remove the pod from the API. In the presence of network partitions, this object may still exist after this timestamp, until an administrator or automated process can determine the resource is fully terminated. If not set, graceful deletion of the object has not been requested.\n\nPopulated by the system when a graceful deletion is requested. Read-only. More info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#metadata";
          type = (types.nullOr types.str);
        };
        "finalizers" = mkOption {
          description = "Must be empty before the object is deleted from the registry. Each entry is an identifier for the responsible component that will remove the entry from the list. If the deletionTimestamp of the object is non-nil, entries in this list can only be removed. Finalizers may be processed and removed in any order.  Order is NOT enforced because it introduces significant risk of stuck finalizers. finalizers is a shared field, any actor with permission can reorder it. If the finalizer list is processed in order, then this can lead to a situation in which the component responsible for the first finalizer in the list is waiting for a signal (field value, external system, or other) produced by a component responsible for a finalizer later in the list, resulting in a deadlock. Without enforced ordering finalizers are free to order amongst themselves and are not vulnerable to ordering changes in the list.";
          type = (types.nullOr (types.listOf types.str));
        };
        "generateName" = mkOption {
          description = "GenerateName is an optional prefix, used by the server, to generate a unique name ONLY IF the Name field has not been provided. If this field is used, the name returned to the client will be different than the name passed. This value will also be combined with a unique suffix. The provided value has the same validation rules as the Name field, and may be truncated by the length of the suffix required to make the value unique on the server.\n\nIf this field is specified and the generated name exists, the server will return a 409.\n\nApplied only if Name is not specified. More info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#idempotency";
          type = (types.nullOr types.str);
        };
        "generation" = mkOption {
          description = "A sequence number representing a specific generation of the desired state. Populated by the system. Read-only.";
          type = (types.nullOr types.int);
        };
        "labels" = mkOption {
          description = "Map of string keys and values that can be used to organize and categorize (scope and select) objects. May match selectors of replication controllers and services. More info: https://kubernetes.io/docs/concepts/overview/working-with-objects/labels";
          type = (types.nullOr (types.attrsOf types.str));
        };
        "managedFields" = mkOption {
          description = "ManagedFields maps workflow-id and version to the set of fields that are managed by that workflow. This is mostly for internal housekeeping, and users typically shouldn't need to set or understand this field. A workflow can be the user's name, a controller's name, or the name of a specific apply path like \"ci-cd\". The set of fields is always in the version that the workflow used when modifying the object.";
          type = (
            types.nullOr (
              types.listOf (
                submoduleOf "kaniop.rs.v1beta1.KanidmSpecStorageEphemeralVolumeClaimTemplateMetadataManagedFields"
              )
            )
          );
        };
        "name" = mkOption {
          description = "Name must be unique within a namespace. Is required when creating resources, although some resources may allow a client to request the generation of an appropriate name automatically. Name is primarily intended for creation idempotence and configuration definition. Cannot be updated. More info: https://kubernetes.io/docs/concepts/overview/working-with-objects/names#names";
          type = (types.nullOr types.str);
        };
        "namespace" = mkOption {
          description = "Namespace defines the space within which each name must be unique. An empty namespace is equivalent to the \"default\" namespace, but \"default\" is the canonical representation. Not all objects are required to be scoped to a namespace - the value of this field for those objects will be empty.\n\nMust be a DNS_LABEL. Cannot be updated. More info: https://kubernetes.io/docs/concepts/overview/working-with-objects/namespaces";
          type = (types.nullOr types.str);
        };
        "ownerReferences" = mkOption {
          description = "List of objects depended by this object. If ALL objects in the list have been deleted, this object will be garbage collected. If this object is managed by a controller, then an entry in this list will point to this controller, with the controller field set to true. There cannot be more than one managing controller.";
          type = (
            types.nullOr (
              coerceAttrsOfSubmodulesToListByKey
                "kaniop.rs.v1beta1.KanidmSpecStorageEphemeralVolumeClaimTemplateMetadataOwnerReferences"
                "name"
                [ ]
            )
          );
          apply = attrsToList;
        };
        "resourceVersion" = mkOption {
          description = "An opaque value that represents the internal version of this object that can be used by clients to determine when objects have changed. May be used for optimistic concurrency, change detection, and the watch operation on a resource or set of resources. Clients must treat these values as opaque and passed unmodified back to the server. They may only be valid for a particular resource or set of resources.\n\nPopulated by the system. Read-only. Value must be treated as opaque by clients and . More info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#concurrency-control-and-consistency";
          type = (types.nullOr types.str);
        };
        "selfLink" = mkOption {
          description = "Deprecated: selfLink is a legacy read-only field that is no longer populated by the system.";
          type = (types.nullOr types.str);
        };
        "uid" = mkOption {
          description = "UID is the unique in time and space value for this object. It is typically generated by the server on successful creation of a resource and is not allowed to change on PUT operations.\n\nPopulated by the system. Read-only. More info: https://kubernetes.io/docs/concepts/overview/working-with-objects/names#uids";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "annotations" = mkOverride 1002 null;
        "creationTimestamp" = mkOverride 1002 null;
        "deletionGracePeriodSeconds" = mkOverride 1002 null;
        "deletionTimestamp" = mkOverride 1002 null;
        "finalizers" = mkOverride 1002 null;
        "generateName" = mkOverride 1002 null;
        "generation" = mkOverride 1002 null;
        "labels" = mkOverride 1002 null;
        "managedFields" = mkOverride 1002 null;
        "name" = mkOverride 1002 null;
        "namespace" = mkOverride 1002 null;
        "ownerReferences" = mkOverride 1002 null;
        "resourceVersion" = mkOverride 1002 null;
        "selfLink" = mkOverride 1002 null;
        "uid" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecStorageEphemeralVolumeClaimTemplateMetadataManagedFields" = {

      options = {
        "apiVersion" = mkOption {
          description = "APIVersion defines the version of this resource that this field set applies to. The format is \"group/version\" just like the top-level APIVersion field. It is necessary to track the version of a field set because it cannot be automatically converted.";
          type = (types.nullOr types.str);
        };
        "fieldsType" = mkOption {
          description = "FieldsType is the discriminator for the different fields format and version. There is currently only one possible value: \"FieldsV1\"";
          type = (types.nullOr types.str);
        };
        "fieldsV1" = mkOption {
          description = "FieldsV1 holds the first JSON version format as described in the \"FieldsV1\" type.";
          type = (types.nullOr types.attrs);
        };
        "manager" = mkOption {
          description = "Manager is an identifier of the workflow managing these fields.";
          type = (types.nullOr types.str);
        };
        "operation" = mkOption {
          description = "Operation is the type of operation which lead to this ManagedFieldsEntry being created. The only valid values for this field are 'Apply' and 'Update'.";
          type = (types.nullOr types.str);
        };
        "subresource" = mkOption {
          description = "Subresource is the name of the subresource used to update that object, or empty string if the object was updated through the main resource. The value of this field is used to distinguish between managers, even if they share the same name. For example, a status update will be distinct from a regular update using the same manager name. Note that the APIVersion field is not related to the Subresource field and it always corresponds to the version of the main resource.";
          type = (types.nullOr types.str);
        };
        "time" = mkOption {
          description = "Time is the timestamp of when the ManagedFields entry was added. The timestamp will also be updated if a field is added, the manager changes any of the owned fields value or removes a field. The timestamp does not update when a field is removed from the entry because another manager took it over.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "apiVersion" = mkOverride 1002 null;
        "fieldsType" = mkOverride 1002 null;
        "fieldsV1" = mkOverride 1002 null;
        "manager" = mkOverride 1002 null;
        "operation" = mkOverride 1002 null;
        "subresource" = mkOverride 1002 null;
        "time" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecStorageEphemeralVolumeClaimTemplateMetadataOwnerReferences" = {

      options = {
        "apiVersion" = mkOption {
          description = "API version of the referent.";
          type = types.str;
        };
        "blockOwnerDeletion" = mkOption {
          description = "If true, AND if the owner has the \"foregroundDeletion\" finalizer, then the owner cannot be deleted from the key-value store until this reference is removed. See https://kubernetes.io/docs/concepts/architecture/garbage-collection/#foreground-deletion for how the garbage collector interacts with this field and enforces the foreground deletion. Defaults to false. To set this field, a user needs \"delete\" permission of the owner, otherwise 422 (Unprocessable Entity) will be returned.";
          type = (types.nullOr types.bool);
        };
        "controller" = mkOption {
          description = "If true, this reference points to the managing controller.";
          type = (types.nullOr types.bool);
        };
        "kind" = mkOption {
          description = "Kind of the referent. More info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#types-kinds";
          type = types.str;
        };
        "name" = mkOption {
          description = "Name of the referent. More info: https://kubernetes.io/docs/concepts/overview/working-with-objects/names#names";
          type = types.str;
        };
        "uid" = mkOption {
          description = "UID of the referent. More info: https://kubernetes.io/docs/concepts/overview/working-with-objects/names#uids";
          type = types.str;
        };
      };

      config = {
        "blockOwnerDeletion" = mkOverride 1002 null;
        "controller" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecStorageEphemeralVolumeClaimTemplateSpec" = {

      options = {
        "accessModes" = mkOption {
          description = "accessModes contains the desired access modes the volume should have. More info: https://kubernetes.io/docs/concepts/storage/persistent-volumes#access-modes-1";
          type = (types.nullOr (types.listOf types.str));
        };
        "dataSource" = mkOption {
          description = "dataSource field can be used to specify either: * An existing VolumeSnapshot object (snapshot.storage.k8s.io/VolumeSnapshot) * An existing PVC (PersistentVolumeClaim) If the provisioner or an external controller can support the specified data source, it will create a new volume based on the contents of the specified data source. When the AnyVolumeDataSource feature gate is enabled, dataSource contents will be copied to dataSourceRef, and dataSourceRef contents will be copied to dataSource when dataSourceRef.namespace is not specified. If the namespace is specified, then dataSourceRef will not be copied to dataSource.";
          type = (
            types.nullOr (
              submoduleOf "kaniop.rs.v1beta1.KanidmSpecStorageEphemeralVolumeClaimTemplateSpecDataSource"
            )
          );
        };
        "dataSourceRef" = mkOption {
          description = "dataSourceRef specifies the object from which to populate the volume with data, if a non-empty volume is desired. This may be any object from a non-empty API group (non core object) or a PersistentVolumeClaim object. When this field is specified, volume binding will only succeed if the type of the specified object matches some installed volume populator or dynamic provisioner. This field will replace the functionality of the dataSource field and as such if both fields are non-empty, they must have the same value. For backwards compatibility, when namespace isn't specified in dataSourceRef, both fields (dataSource and dataSourceRef) will be set to the same value automatically if one of them is empty and the other is non-empty. When namespace is specified in dataSourceRef, dataSource isn't set to the same value and must be empty. There are three important differences between dataSource and dataSourceRef: * While dataSource only allows two specific types of objects, dataSourceRef\n  allows any non-core object, as well as PersistentVolumeClaim objects.\n* While dataSource ignores disallowed values (dropping them), dataSourceRef\n  preserves all values, and generates an error if a disallowed value is\n  specified.\n* While dataSource only allows local objects, dataSourceRef allows objects\n  in any namespaces.\n(Beta) Using this field requires the AnyVolumeDataSource feature gate to be enabled. (Alpha) Using the namespace field of dataSourceRef requires the CrossNamespaceVolumeDataSource feature gate to be enabled.";
          type = (
            types.nullOr (
              submoduleOf "kaniop.rs.v1beta1.KanidmSpecStorageEphemeralVolumeClaimTemplateSpecDataSourceRef"
            )
          );
        };
        "resources" = mkOption {
          description = "resources represents the minimum resources the volume should have. If RecoverVolumeExpansionFailure feature is enabled users are allowed to specify resource requirements that are lower than previous value but must still be higher than capacity recorded in the status field of the claim. More info: https://kubernetes.io/docs/concepts/storage/persistent-volumes#resources";
          type = (
            types.nullOr (
              submoduleOf "kaniop.rs.v1beta1.KanidmSpecStorageEphemeralVolumeClaimTemplateSpecResources"
            )
          );
        };
        "selector" = mkOption {
          description = "selector is a label query over volumes to consider for binding.";
          type = (
            types.nullOr (
              submoduleOf "kaniop.rs.v1beta1.KanidmSpecStorageEphemeralVolumeClaimTemplateSpecSelector"
            )
          );
        };
        "storageClassName" = mkOption {
          description = "storageClassName is the name of the StorageClass required by the claim. More info: https://kubernetes.io/docs/concepts/storage/persistent-volumes#class-1";
          type = (types.nullOr types.str);
        };
        "volumeAttributesClassName" = mkOption {
          description = "volumeAttributesClassName may be used to set the VolumeAttributesClass used by this claim. If specified, the CSI driver will create or update the volume with the attributes defined in the corresponding VolumeAttributesClass. This has a different purpose than storageClassName, it can be changed after the claim is created. An empty string value means that no VolumeAttributesClass will be applied to the claim but it's not allowed to reset this field to empty string once it is set. If unspecified and the PersistentVolumeClaim is unbound, the default VolumeAttributesClass will be set by the persistentvolume controller if it exists. If the resource referred to by volumeAttributesClass does not exist, this PersistentVolumeClaim will be set to a Pending state, as reflected by the modifyVolumeStatus field, until such as a resource exists. More info: https://kubernetes.io/docs/concepts/storage/volume-attributes-classes/ (Beta) Using this field requires the VolumeAttributesClass feature gate to be enabled (off by default).";
          type = (types.nullOr types.str);
        };
        "volumeMode" = mkOption {
          description = "volumeMode defines what type of volume is required by the claim. Value of Filesystem is implied when not included in claim spec.";
          type = (types.nullOr types.str);
        };
        "volumeName" = mkOption {
          description = "volumeName is the binding reference to the PersistentVolume backing this claim.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "accessModes" = mkOverride 1002 null;
        "dataSource" = mkOverride 1002 null;
        "dataSourceRef" = mkOverride 1002 null;
        "resources" = mkOverride 1002 null;
        "selector" = mkOverride 1002 null;
        "storageClassName" = mkOverride 1002 null;
        "volumeAttributesClassName" = mkOverride 1002 null;
        "volumeMode" = mkOverride 1002 null;
        "volumeName" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecStorageEphemeralVolumeClaimTemplateSpecDataSource" = {

      options = {
        "apiGroup" = mkOption {
          description = "APIGroup is the group for the resource being referenced. If APIGroup is not specified, the specified Kind must be in the core API group. For any other third-party types, APIGroup is required.";
          type = (types.nullOr types.str);
        };
        "kind" = mkOption {
          description = "Kind is the type of resource being referenced";
          type = types.str;
        };
        "name" = mkOption {
          description = "Name is the name of resource being referenced";
          type = types.str;
        };
      };

      config = {
        "apiGroup" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecStorageEphemeralVolumeClaimTemplateSpecDataSourceRef" = {

      options = {
        "apiGroup" = mkOption {
          description = "APIGroup is the group for the resource being referenced. If APIGroup is not specified, the specified Kind must be in the core API group. For any other third-party types, APIGroup is required.";
          type = (types.nullOr types.str);
        };
        "kind" = mkOption {
          description = "Kind is the type of resource being referenced";
          type = types.str;
        };
        "name" = mkOption {
          description = "Name is the name of resource being referenced";
          type = types.str;
        };
        "namespace" = mkOption {
          description = "Namespace is the namespace of resource being referenced Note that when a namespace is specified, a gateway.networking.k8s.io/ReferenceGrant object is required in the referent namespace to allow that namespace's owner to accept the reference. See the ReferenceGrant documentation for details. (Alpha) This field requires the CrossNamespaceVolumeDataSource feature gate to be enabled.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "apiGroup" = mkOverride 1002 null;
        "namespace" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecStorageEphemeralVolumeClaimTemplateSpecResources" = {

      options = {
        "limits" = mkOption {
          description = "Limits describes the maximum amount of compute resources allowed. More info: https://kubernetes.io/docs/concepts/configuration/manage-resources-containers/";
          type = (types.nullOr (types.attrsOf (types.either types.int types.str)));
        };
        "requests" = mkOption {
          description = "Requests describes the minimum amount of compute resources required. If Requests is omitted for a container, it defaults to Limits if that is explicitly specified, otherwise to an implementation-defined value. Requests cannot exceed Limits. More info: https://kubernetes.io/docs/concepts/configuration/manage-resources-containers/";
          type = (types.nullOr (types.attrsOf (types.either types.int types.str)));
        };
      };

      config = {
        "limits" = mkOverride 1002 null;
        "requests" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecStorageEphemeralVolumeClaimTemplateSpecSelector" = {

      options = {
        "matchExpressions" = mkOption {
          description = "matchExpressions is a list of label selector requirements. The requirements are ANDed.";
          type = (
            types.nullOr (
              types.listOf (
                submoduleOf "kaniop.rs.v1beta1.KanidmSpecStorageEphemeralVolumeClaimTemplateSpecSelectorMatchExpressions"
              )
            )
          );
        };
        "matchLabels" = mkOption {
          description = "matchLabels is a map of {key,value} pairs. A single {key,value} in the matchLabels map is equivalent to an element of matchExpressions, whose key field is \"key\", the operator is \"In\", and the values array contains only \"value\". The requirements are ANDed.";
          type = (types.nullOr (types.attrsOf types.str));
        };
      };

      config = {
        "matchExpressions" = mkOverride 1002 null;
        "matchLabels" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecStorageEphemeralVolumeClaimTemplateSpecSelectorMatchExpressions" = {

      options = {
        "key" = mkOption {
          description = "key is the label key that the selector applies to.";
          type = types.str;
        };
        "operator" = mkOption {
          description = "operator represents a key's relationship to a set of values. Valid operators are In, NotIn, Exists and DoesNotExist.";
          type = types.str;
        };
        "values" = mkOption {
          description = "values is an array of string values. If the operator is In or NotIn, the values array must be non-empty. If the operator is Exists or DoesNotExist, the values array must be empty. This array is replaced during a strategic merge patch.";
          type = (types.nullOr (types.listOf types.str));
        };
      };

      config = {
        "values" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecStorageVolumeClaimTemplate" = {

      options = {
        "metadata" = mkOption {
          description = "Standard object's metadata. More info:\nhttps://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#metadata";
          type = (
            types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecStorageVolumeClaimTemplateMetadata")
          );
        };
        "spec" = mkOption {
          description = "spec defines the desired characteristics of a volume requested by a pod author. More info:\nhttps://kubernetes.io/docs/concepts/storage/persistent-volumes#persistentvolumeclaims";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecStorageVolumeClaimTemplateSpec"));
        };
      };

      config = {
        "metadata" = mkOverride 1002 null;
        "spec" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecStorageVolumeClaimTemplateMetadata" = {

      options = {
        "annotations" = mkOption {
          description = "Annotations is an unstructured key value map stored with a resource that may be set by external tools to store and retrieve arbitrary metadata. They are not queryable and should be preserved when modifying objects. More info: https://kubernetes.io/docs/concepts/overview/working-with-objects/annotations";
          type = (types.nullOr (types.attrsOf types.str));
        };
        "creationTimestamp" = mkOption {
          description = "CreationTimestamp is a timestamp representing the server time when this object was created. It is not guaranteed to be set in happens-before order across separate operations. Clients may not set this value. It is represented in RFC3339 form and is in UTC.\n\nPopulated by the system. Read-only. Null for lists. More info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#metadata";
          type = (types.nullOr types.str);
        };
        "deletionGracePeriodSeconds" = mkOption {
          description = "Number of seconds allowed for this object to gracefully terminate before it will be removed from the system. Only set when deletionTimestamp is also set. May only be shortened. Read-only.";
          type = (types.nullOr types.int);
        };
        "deletionTimestamp" = mkOption {
          description = "DeletionTimestamp is RFC 3339 date and time at which this resource will be deleted. This field is set by the server when a graceful deletion is requested by the user, and is not directly settable by a client. The resource is expected to be deleted (no longer visible from resource lists, and not reachable by name) after the time in this field, once the finalizers list is empty. As long as the finalizers list contains items, deletion is blocked. Once the deletionTimestamp is set, this value may not be unset or be set further into the future, although it may be shortened or the resource may be deleted prior to this time. For example, a user may request that a pod is deleted in 30 seconds. The Kubelet will react by sending a graceful termination signal to the containers in the pod. After that 30 seconds, the Kubelet will send a hard termination signal (SIGKILL) to the container and after cleanup, remove the pod from the API. In the presence of network partitions, this object may still exist after this timestamp, until an administrator or automated process can determine the resource is fully terminated. If not set, graceful deletion of the object has not been requested.\n\nPopulated by the system when a graceful deletion is requested. Read-only. More info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#metadata";
          type = (types.nullOr types.str);
        };
        "finalizers" = mkOption {
          description = "Must be empty before the object is deleted from the registry. Each entry is an identifier for the responsible component that will remove the entry from the list. If the deletionTimestamp of the object is non-nil, entries in this list can only be removed. Finalizers may be processed and removed in any order.  Order is NOT enforced because it introduces significant risk of stuck finalizers. finalizers is a shared field, any actor with permission can reorder it. If the finalizer list is processed in order, then this can lead to a situation in which the component responsible for the first finalizer in the list is waiting for a signal (field value, external system, or other) produced by a component responsible for a finalizer later in the list, resulting in a deadlock. Without enforced ordering finalizers are free to order amongst themselves and are not vulnerable to ordering changes in the list.";
          type = (types.nullOr (types.listOf types.str));
        };
        "generateName" = mkOption {
          description = "GenerateName is an optional prefix, used by the server, to generate a unique name ONLY IF the Name field has not been provided. If this field is used, the name returned to the client will be different than the name passed. This value will also be combined with a unique suffix. The provided value has the same validation rules as the Name field, and may be truncated by the length of the suffix required to make the value unique on the server.\n\nIf this field is specified and the generated name exists, the server will return a 409.\n\nApplied only if Name is not specified. More info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#idempotency";
          type = (types.nullOr types.str);
        };
        "generation" = mkOption {
          description = "A sequence number representing a specific generation of the desired state. Populated by the system. Read-only.";
          type = (types.nullOr types.int);
        };
        "labels" = mkOption {
          description = "Map of string keys and values that can be used to organize and categorize (scope and select) objects. May match selectors of replication controllers and services. More info: https://kubernetes.io/docs/concepts/overview/working-with-objects/labels";
          type = (types.nullOr (types.attrsOf types.str));
        };
        "managedFields" = mkOption {
          description = "ManagedFields maps workflow-id and version to the set of fields that are managed by that workflow. This is mostly for internal housekeeping, and users typically shouldn't need to set or understand this field. A workflow can be the user's name, a controller's name, or the name of a specific apply path like \"ci-cd\". The set of fields is always in the version that the workflow used when modifying the object.";
          type = (
            types.nullOr (
              types.listOf (
                submoduleOf "kaniop.rs.v1beta1.KanidmSpecStorageVolumeClaimTemplateMetadataManagedFields"
              )
            )
          );
        };
        "name" = mkOption {
          description = "Name must be unique within a namespace. Is required when creating resources, although some resources may allow a client to request the generation of an appropriate name automatically. Name is primarily intended for creation idempotence and configuration definition. Cannot be updated. More info: https://kubernetes.io/docs/concepts/overview/working-with-objects/names#names";
          type = (types.nullOr types.str);
        };
        "namespace" = mkOption {
          description = "Namespace defines the space within which each name must be unique. An empty namespace is equivalent to the \"default\" namespace, but \"default\" is the canonical representation. Not all objects are required to be scoped to a namespace - the value of this field for those objects will be empty.\n\nMust be a DNS_LABEL. Cannot be updated. More info: https://kubernetes.io/docs/concepts/overview/working-with-objects/namespaces";
          type = (types.nullOr types.str);
        };
        "ownerReferences" = mkOption {
          description = "List of objects depended by this object. If ALL objects in the list have been deleted, this object will be garbage collected. If this object is managed by a controller, then an entry in this list will point to this controller, with the controller field set to true. There cannot be more than one managing controller.";
          type = (
            types.nullOr (
              coerceAttrsOfSubmodulesToListByKey
                "kaniop.rs.v1beta1.KanidmSpecStorageVolumeClaimTemplateMetadataOwnerReferences"
                "name"
                [ ]
            )
          );
          apply = attrsToList;
        };
        "resourceVersion" = mkOption {
          description = "An opaque value that represents the internal version of this object that can be used by clients to determine when objects have changed. May be used for optimistic concurrency, change detection, and the watch operation on a resource or set of resources. Clients must treat these values as opaque and passed unmodified back to the server. They may only be valid for a particular resource or set of resources.\n\nPopulated by the system. Read-only. Value must be treated as opaque by clients and . More info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#concurrency-control-and-consistency";
          type = (types.nullOr types.str);
        };
        "selfLink" = mkOption {
          description = "Deprecated: selfLink is a legacy read-only field that is no longer populated by the system.";
          type = (types.nullOr types.str);
        };
        "uid" = mkOption {
          description = "UID is the unique in time and space value for this object. It is typically generated by the server on successful creation of a resource and is not allowed to change on PUT operations.\n\nPopulated by the system. Read-only. More info: https://kubernetes.io/docs/concepts/overview/working-with-objects/names#uids";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "annotations" = mkOverride 1002 null;
        "creationTimestamp" = mkOverride 1002 null;
        "deletionGracePeriodSeconds" = mkOverride 1002 null;
        "deletionTimestamp" = mkOverride 1002 null;
        "finalizers" = mkOverride 1002 null;
        "generateName" = mkOverride 1002 null;
        "generation" = mkOverride 1002 null;
        "labels" = mkOverride 1002 null;
        "managedFields" = mkOverride 1002 null;
        "name" = mkOverride 1002 null;
        "namespace" = mkOverride 1002 null;
        "ownerReferences" = mkOverride 1002 null;
        "resourceVersion" = mkOverride 1002 null;
        "selfLink" = mkOverride 1002 null;
        "uid" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecStorageVolumeClaimTemplateMetadataManagedFields" = {

      options = {
        "apiVersion" = mkOption {
          description = "APIVersion defines the version of this resource that this field set applies to. The format is \"group/version\" just like the top-level APIVersion field. It is necessary to track the version of a field set because it cannot be automatically converted.";
          type = (types.nullOr types.str);
        };
        "fieldsType" = mkOption {
          description = "FieldsType is the discriminator for the different fields format and version. There is currently only one possible value: \"FieldsV1\"";
          type = (types.nullOr types.str);
        };
        "fieldsV1" = mkOption {
          description = "FieldsV1 holds the first JSON version format as described in the \"FieldsV1\" type.";
          type = (types.nullOr types.attrs);
        };
        "manager" = mkOption {
          description = "Manager is an identifier of the workflow managing these fields.";
          type = (types.nullOr types.str);
        };
        "operation" = mkOption {
          description = "Operation is the type of operation which lead to this ManagedFieldsEntry being created. The only valid values for this field are 'Apply' and 'Update'.";
          type = (types.nullOr types.str);
        };
        "subresource" = mkOption {
          description = "Subresource is the name of the subresource used to update that object, or empty string if the object was updated through the main resource. The value of this field is used to distinguish between managers, even if they share the same name. For example, a status update will be distinct from a regular update using the same manager name. Note that the APIVersion field is not related to the Subresource field and it always corresponds to the version of the main resource.";
          type = (types.nullOr types.str);
        };
        "time" = mkOption {
          description = "Time is the timestamp of when the ManagedFields entry was added. The timestamp will also be updated if a field is added, the manager changes any of the owned fields value or removes a field. The timestamp does not update when a field is removed from the entry because another manager took it over.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "apiVersion" = mkOverride 1002 null;
        "fieldsType" = mkOverride 1002 null;
        "fieldsV1" = mkOverride 1002 null;
        "manager" = mkOverride 1002 null;
        "operation" = mkOverride 1002 null;
        "subresource" = mkOverride 1002 null;
        "time" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecStorageVolumeClaimTemplateMetadataOwnerReferences" = {

      options = {
        "apiVersion" = mkOption {
          description = "API version of the referent.";
          type = types.str;
        };
        "blockOwnerDeletion" = mkOption {
          description = "If true, AND if the owner has the \"foregroundDeletion\" finalizer, then the owner cannot be deleted from the key-value store until this reference is removed. See https://kubernetes.io/docs/concepts/architecture/garbage-collection/#foreground-deletion for how the garbage collector interacts with this field and enforces the foreground deletion. Defaults to false. To set this field, a user needs \"delete\" permission of the owner, otherwise 422 (Unprocessable Entity) will be returned.";
          type = (types.nullOr types.bool);
        };
        "controller" = mkOption {
          description = "If true, this reference points to the managing controller.";
          type = (types.nullOr types.bool);
        };
        "kind" = mkOption {
          description = "Kind of the referent. More info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#types-kinds";
          type = types.str;
        };
        "name" = mkOption {
          description = "Name of the referent. More info: https://kubernetes.io/docs/concepts/overview/working-with-objects/names#names";
          type = types.str;
        };
        "uid" = mkOption {
          description = "UID of the referent. More info: https://kubernetes.io/docs/concepts/overview/working-with-objects/names#uids";
          type = types.str;
        };
      };

      config = {
        "blockOwnerDeletion" = mkOverride 1002 null;
        "controller" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecStorageVolumeClaimTemplateSpec" = {

      options = {
        "accessModes" = mkOption {
          description = "accessModes contains the desired access modes the volume should have. More info: https://kubernetes.io/docs/concepts/storage/persistent-volumes#access-modes-1";
          type = (types.nullOr (types.listOf types.str));
        };
        "dataSource" = mkOption {
          description = "dataSource field can be used to specify either: * An existing VolumeSnapshot object (snapshot.storage.k8s.io/VolumeSnapshot) * An existing PVC (PersistentVolumeClaim) If the provisioner or an external controller can support the specified data source, it will create a new volume based on the contents of the specified data source. When the AnyVolumeDataSource feature gate is enabled, dataSource contents will be copied to dataSourceRef, and dataSourceRef contents will be copied to dataSource when dataSourceRef.namespace is not specified. If the namespace is specified, then dataSourceRef will not be copied to dataSource.";
          type = (
            types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecStorageVolumeClaimTemplateSpecDataSource")
          );
        };
        "dataSourceRef" = mkOption {
          description = "dataSourceRef specifies the object from which to populate the volume with data, if a non-empty volume is desired. This may be any object from a non-empty API group (non core object) or a PersistentVolumeClaim object. When this field is specified, volume binding will only succeed if the type of the specified object matches some installed volume populator or dynamic provisioner. This field will replace the functionality of the dataSource field and as such if both fields are non-empty, they must have the same value. For backwards compatibility, when namespace isn't specified in dataSourceRef, both fields (dataSource and dataSourceRef) will be set to the same value automatically if one of them is empty and the other is non-empty. When namespace is specified in dataSourceRef, dataSource isn't set to the same value and must be empty. There are three important differences between dataSource and dataSourceRef: * While dataSource only allows two specific types of objects, dataSourceRef\n  allows any non-core object, as well as PersistentVolumeClaim objects.\n* While dataSource ignores disallowed values (dropping them), dataSourceRef\n  preserves all values, and generates an error if a disallowed value is\n  specified.\n* While dataSource only allows local objects, dataSourceRef allows objects\n  in any namespaces.\n(Beta) Using this field requires the AnyVolumeDataSource feature gate to be enabled. (Alpha) Using the namespace field of dataSourceRef requires the CrossNamespaceVolumeDataSource feature gate to be enabled.";
          type = (
            types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecStorageVolumeClaimTemplateSpecDataSourceRef")
          );
        };
        "resources" = mkOption {
          description = "resources represents the minimum resources the volume should have. If RecoverVolumeExpansionFailure feature is enabled users are allowed to specify resource requirements that are lower than previous value but must still be higher than capacity recorded in the status field of the claim. More info: https://kubernetes.io/docs/concepts/storage/persistent-volumes#resources";
          type = (
            types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecStorageVolumeClaimTemplateSpecResources")
          );
        };
        "selector" = mkOption {
          description = "selector is a label query over volumes to consider for binding.";
          type = (
            types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecStorageVolumeClaimTemplateSpecSelector")
          );
        };
        "storageClassName" = mkOption {
          description = "storageClassName is the name of the StorageClass required by the claim. More info: https://kubernetes.io/docs/concepts/storage/persistent-volumes#class-1";
          type = (types.nullOr types.str);
        };
        "volumeAttributesClassName" = mkOption {
          description = "volumeAttributesClassName may be used to set the VolumeAttributesClass used by this claim. If specified, the CSI driver will create or update the volume with the attributes defined in the corresponding VolumeAttributesClass. This has a different purpose than storageClassName, it can be changed after the claim is created. An empty string value means that no VolumeAttributesClass will be applied to the claim but it's not allowed to reset this field to empty string once it is set. If unspecified and the PersistentVolumeClaim is unbound, the default VolumeAttributesClass will be set by the persistentvolume controller if it exists. If the resource referred to by volumeAttributesClass does not exist, this PersistentVolumeClaim will be set to a Pending state, as reflected by the modifyVolumeStatus field, until such as a resource exists. More info: https://kubernetes.io/docs/concepts/storage/volume-attributes-classes/ (Beta) Using this field requires the VolumeAttributesClass feature gate to be enabled (off by default).";
          type = (types.nullOr types.str);
        };
        "volumeMode" = mkOption {
          description = "volumeMode defines what type of volume is required by the claim. Value of Filesystem is implied when not included in claim spec.";
          type = (types.nullOr types.str);
        };
        "volumeName" = mkOption {
          description = "volumeName is the binding reference to the PersistentVolume backing this claim.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "accessModes" = mkOverride 1002 null;
        "dataSource" = mkOverride 1002 null;
        "dataSourceRef" = mkOverride 1002 null;
        "resources" = mkOverride 1002 null;
        "selector" = mkOverride 1002 null;
        "storageClassName" = mkOverride 1002 null;
        "volumeAttributesClassName" = mkOverride 1002 null;
        "volumeMode" = mkOverride 1002 null;
        "volumeName" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecStorageVolumeClaimTemplateSpecDataSource" = {

      options = {
        "apiGroup" = mkOption {
          description = "APIGroup is the group for the resource being referenced. If APIGroup is not specified, the specified Kind must be in the core API group. For any other third-party types, APIGroup is required.";
          type = (types.nullOr types.str);
        };
        "kind" = mkOption {
          description = "Kind is the type of resource being referenced";
          type = types.str;
        };
        "name" = mkOption {
          description = "Name is the name of resource being referenced";
          type = types.str;
        };
      };

      config = {
        "apiGroup" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecStorageVolumeClaimTemplateSpecDataSourceRef" = {

      options = {
        "apiGroup" = mkOption {
          description = "APIGroup is the group for the resource being referenced. If APIGroup is not specified, the specified Kind must be in the core API group. For any other third-party types, APIGroup is required.";
          type = (types.nullOr types.str);
        };
        "kind" = mkOption {
          description = "Kind is the type of resource being referenced";
          type = types.str;
        };
        "name" = mkOption {
          description = "Name is the name of resource being referenced";
          type = types.str;
        };
        "namespace" = mkOption {
          description = "Namespace is the namespace of resource being referenced Note that when a namespace is specified, a gateway.networking.k8s.io/ReferenceGrant object is required in the referent namespace to allow that namespace's owner to accept the reference. See the ReferenceGrant documentation for details. (Alpha) This field requires the CrossNamespaceVolumeDataSource feature gate to be enabled.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "apiGroup" = mkOverride 1002 null;
        "namespace" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecStorageVolumeClaimTemplateSpecResources" = {

      options = {
        "limits" = mkOption {
          description = "Limits describes the maximum amount of compute resources allowed. More info: https://kubernetes.io/docs/concepts/configuration/manage-resources-containers/";
          type = (types.nullOr (types.attrsOf (types.either types.int types.str)));
        };
        "requests" = mkOption {
          description = "Requests describes the minimum amount of compute resources required. If Requests is omitted for a container, it defaults to Limits if that is explicitly specified, otherwise to an implementation-defined value. Requests cannot exceed Limits. More info: https://kubernetes.io/docs/concepts/configuration/manage-resources-containers/";
          type = (types.nullOr (types.attrsOf (types.either types.int types.str)));
        };
      };

      config = {
        "limits" = mkOverride 1002 null;
        "requests" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecStorageVolumeClaimTemplateSpecSelector" = {

      options = {
        "matchExpressions" = mkOption {
          description = "matchExpressions is a list of label selector requirements. The requirements are ANDed.";
          type = (
            types.nullOr (
              types.listOf (
                submoduleOf "kaniop.rs.v1beta1.KanidmSpecStorageVolumeClaimTemplateSpecSelectorMatchExpressions"
              )
            )
          );
        };
        "matchLabels" = mkOption {
          description = "matchLabels is a map of {key,value} pairs. A single {key,value} in the matchLabels map is equivalent to an element of matchExpressions, whose key field is \"key\", the operator is \"In\", and the values array contains only \"value\". The requirements are ANDed.";
          type = (types.nullOr (types.attrsOf types.str));
        };
      };

      config = {
        "matchExpressions" = mkOverride 1002 null;
        "matchLabels" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecStorageVolumeClaimTemplateSpecSelectorMatchExpressions" = {

      options = {
        "key" = mkOption {
          description = "key is the label key that the selector applies to.";
          type = types.str;
        };
        "operator" = mkOption {
          description = "operator represents a key's relationship to a set of values. Valid operators are In, NotIn, Exists and DoesNotExist.";
          type = types.str;
        };
        "values" = mkOption {
          description = "values is an array of string values. If the operator is In or NotIn, the values array must be non-empty. If the operator is Exists or DoesNotExist, the values array must be empty. This array is replaced during a strategic merge patch.";
          type = (types.nullOr (types.listOf types.str));
        };
      };

      config = {
        "values" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecVolumeMounts" = {

      options = {
        "mountPath" = mkOption {
          description = "Path within the container at which the volume should be mounted.  Must not contain ':'.";
          type = types.str;
        };
        "mountPropagation" = mkOption {
          description = "mountPropagation determines how mounts are propagated from the host to container and the other way around. When not set, MountPropagationNone is used. This field is beta in 1.10. When RecursiveReadOnly is set to IfPossible or to Enabled, MountPropagation must be None or unspecified (which defaults to None).";
          type = (types.nullOr types.str);
        };
        "name" = mkOption {
          description = "This must match the Name of a Volume.";
          type = types.str;
        };
        "readOnly" = mkOption {
          description = "Mounted read-only if true, read-write otherwise (false or unspecified). Defaults to false.";
          type = (types.nullOr types.bool);
        };
        "recursiveReadOnly" = mkOption {
          description = "RecursiveReadOnly specifies whether read-only mounts should be handled recursively.\n\nIf ReadOnly is false, this field has no meaning and must be unspecified.\n\nIf ReadOnly is true, and this field is set to Disabled, the mount is not made recursively read-only.  If this field is set to IfPossible, the mount is made recursively read-only, if it is supported by the container runtime.  If this field is set to Enabled, the mount is made recursively read-only if it is supported by the container runtime, otherwise the pod will not be started and an error will be generated to indicate the reason.\n\nIf this field is set to IfPossible or Enabled, MountPropagation must be set to None (or be unspecified, which defaults to None).\n\nIf this field is not specified, it is treated as an equivalent of Disabled.";
          type = (types.nullOr types.str);
        };
        "subPath" = mkOption {
          description = "Path within the volume from which the container's volume should be mounted. Defaults to \"\" (volume's root).";
          type = (types.nullOr types.str);
        };
        "subPathExpr" = mkOption {
          description = "Expanded path within the volume from which the container's volume should be mounted. Behaves similarly to SubPath but environment variable references $(VAR_NAME) are expanded using the container's environment. Defaults to \"\" (volume's root). SubPathExpr and SubPath are mutually exclusive.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "mountPropagation" = mkOverride 1002 null;
        "readOnly" = mkOverride 1002 null;
        "recursiveReadOnly" = mkOverride 1002 null;
        "subPath" = mkOverride 1002 null;
        "subPathExpr" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecVolumes" = {

      options = {
        "awsElasticBlockStore" = mkOption {
          description = "awsElasticBlockStore represents an AWS Disk resource that is attached to a kubelet's host machine and then exposed to the pod. Deprecated: AWSElasticBlockStore is deprecated. All operations for the in-tree awsElasticBlockStore type are redirected to the ebs.csi.aws.com CSI driver. More info: https://kubernetes.io/docs/concepts/storage/volumes#awselasticblockstore";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecVolumesAwsElasticBlockStore"));
        };
        "azureDisk" = mkOption {
          description = "azureDisk represents an Azure Data Disk mount on the host and bind mount to the pod. Deprecated: AzureDisk is deprecated. All operations for the in-tree azureDisk type are redirected to the disk.csi.azure.com CSI driver.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecVolumesAzureDisk"));
        };
        "azureFile" = mkOption {
          description = "azureFile represents an Azure File Service mount on the host and bind mount to the pod. Deprecated: AzureFile is deprecated. All operations for the in-tree azureFile type are redirected to the file.csi.azure.com CSI driver.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecVolumesAzureFile"));
        };
        "cephfs" = mkOption {
          description = "cephFS represents a Ceph FS mount on the host that shares a pod's lifetime. Deprecated: CephFS is deprecated and the in-tree cephfs type is no longer supported.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecVolumesCephfs"));
        };
        "cinder" = mkOption {
          description = "cinder represents a cinder volume attached and mounted on kubelets host machine. Deprecated: Cinder is deprecated. All operations for the in-tree cinder type are redirected to the cinder.csi.openstack.org CSI driver. More info: https://examples.k8s.io/mysql-cinder-pd/README.md";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecVolumesCinder"));
        };
        "configMap" = mkOption {
          description = "configMap represents a configMap that should populate this volume";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecVolumesConfigMap"));
        };
        "csi" = mkOption {
          description = "csi (Container Storage Interface) represents ephemeral storage that is handled by certain external CSI drivers.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecVolumesCsi"));
        };
        "downwardAPI" = mkOption {
          description = "downwardAPI represents downward API about the pod that should populate this volume";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecVolumesDownwardAPI"));
        };
        "emptyDir" = mkOption {
          description = "emptyDir represents a temporary directory that shares a pod's lifetime. More info: https://kubernetes.io/docs/concepts/storage/volumes#emptydir";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecVolumesEmptyDir"));
        };
        "ephemeral" = mkOption {
          description = "ephemeral represents a volume that is handled by a cluster storage driver. The volume's lifecycle is tied to the pod that defines it - it will be created before the pod starts, and deleted when the pod is removed.\n\nUse this if: a) the volume is only needed while the pod runs, b) features of normal volumes like restoring from snapshot or capacity\n   tracking are needed,\nc) the storage driver is specified through a storage class, and d) the storage driver supports dynamic volume provisioning through\n   a PersistentVolumeClaim (see EphemeralVolumeSource for more\n   information on the connection between this volume type\n   and PersistentVolumeClaim).\n\nUse PersistentVolumeClaim or one of the vendor-specific APIs for volumes that persist for longer than the lifecycle of an individual pod.\n\nUse CSI for light-weight local ephemeral volumes if the CSI driver is meant to be used that way - see the documentation of the driver for more information.\n\nA pod can use both types of ephemeral volumes and persistent volumes at the same time.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecVolumesEphemeral"));
        };
        "fc" = mkOption {
          description = "fc represents a Fibre Channel resource that is attached to a kubelet's host machine and then exposed to the pod.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecVolumesFc"));
        };
        "flexVolume" = mkOption {
          description = "flexVolume represents a generic volume resource that is provisioned/attached using an exec based plugin. Deprecated: FlexVolume is deprecated. Consider using a CSIDriver instead.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecVolumesFlexVolume"));
        };
        "flocker" = mkOption {
          description = "flocker represents a Flocker volume attached to a kubelet's host machine. This depends on the Flocker control service being running. Deprecated: Flocker is deprecated and the in-tree flocker type is no longer supported.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecVolumesFlocker"));
        };
        "gcePersistentDisk" = mkOption {
          description = "gcePersistentDisk represents a GCE Disk resource that is attached to a kubelet's host machine and then exposed to the pod. Deprecated: GCEPersistentDisk is deprecated. All operations for the in-tree gcePersistentDisk type are redirected to the pd.csi.storage.gke.io CSI driver. More info: https://kubernetes.io/docs/concepts/storage/volumes#gcepersistentdisk";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecVolumesGcePersistentDisk"));
        };
        "gitRepo" = mkOption {
          description = "gitRepo represents a git repository at a particular revision. Deprecated: GitRepo is deprecated. To provision a container with a git repo, mount an EmptyDir into an InitContainer that clones the repo using git, then mount the EmptyDir into the Pod's container.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecVolumesGitRepo"));
        };
        "glusterfs" = mkOption {
          description = "glusterfs represents a Glusterfs mount on the host that shares a pod's lifetime. Deprecated: Glusterfs is deprecated and the in-tree glusterfs type is no longer supported. More info: https://examples.k8s.io/volumes/glusterfs/README.md";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecVolumesGlusterfs"));
        };
        "hostPath" = mkOption {
          description = "hostPath represents a pre-existing file or directory on the host machine that is directly exposed to the container. This is generally used for system agents or other privileged things that are allowed to see the host machine. Most containers will NOT need this. More info: https://kubernetes.io/docs/concepts/storage/volumes#hostpath";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecVolumesHostPath"));
        };
        "image" = mkOption {
          description = "image represents an OCI object (a container image or artifact) pulled and mounted on the kubelet's host machine. The volume is resolved at pod startup depending on which PullPolicy value is provided:\n\n- Always: the kubelet always attempts to pull the reference. Container creation will fail If the pull fails. - Never: the kubelet never pulls the reference and only uses a local image or artifact. Container creation will fail if the reference isn't present. - IfNotPresent: the kubelet pulls if the reference isn't already present on disk. Container creation will fail if the reference isn't present and the pull fails.\n\nThe volume gets re-resolved if the pod gets deleted and recreated, which means that new remote content will become available on pod recreation. A failure to resolve or pull the image during pod startup will block containers from starting and may add significant latency. Failures will be retried using normal volume backoff and will be reported on the pod reason and message. The types of objects that may be mounted by this volume are defined by the container runtime implementation on a host machine and at minimum must include all valid types supported by the container image field. The OCI object gets mounted in a single directory (spec.containers[*].volumeMounts.mountPath) by merging the manifest layers in the same way as for container images. The volume will be mounted read-only (ro) and non-executable files (noexec). Sub path mounts for containers are not supported (spec.containers[*].volumeMounts.subpath). The field spec.securityContext.fsGroupChangePolicy has no effect on this volume type.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecVolumesImage"));
        };
        "iscsi" = mkOption {
          description = "iscsi represents an ISCSI Disk resource that is attached to a kubelet's host machine and then exposed to the pod. More info: https://examples.k8s.io/volumes/iscsi/README.md";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecVolumesIscsi"));
        };
        "name" = mkOption {
          description = "name of the volume. Must be a DNS_LABEL and unique within the pod. More info: https://kubernetes.io/docs/concepts/overview/working-with-objects/names/#names";
          type = types.str;
        };
        "nfs" = mkOption {
          description = "nfs represents an NFS mount on the host that shares a pod's lifetime More info: https://kubernetes.io/docs/concepts/storage/volumes#nfs";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecVolumesNfs"));
        };
        "persistentVolumeClaim" = mkOption {
          description = "persistentVolumeClaimVolumeSource represents a reference to a PersistentVolumeClaim in the same namespace. More info: https://kubernetes.io/docs/concepts/storage/persistent-volumes#persistentvolumeclaims";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecVolumesPersistentVolumeClaim"));
        };
        "photonPersistentDisk" = mkOption {
          description = "photonPersistentDisk represents a PhotonController persistent disk attached and mounted on kubelets host machine. Deprecated: PhotonPersistentDisk is deprecated and the in-tree photonPersistentDisk type is no longer supported.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecVolumesPhotonPersistentDisk"));
        };
        "portworxVolume" = mkOption {
          description = "portworxVolume represents a portworx volume attached and mounted on kubelets host machine. Deprecated: PortworxVolume is deprecated. All operations for the in-tree portworxVolume type are redirected to the pxd.portworx.com CSI driver when the CSIMigrationPortworx feature-gate is on.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecVolumesPortworxVolume"));
        };
        "projected" = mkOption {
          description = "projected items for all in one resources secrets, configmaps, and downward API";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecVolumesProjected"));
        };
        "quobyte" = mkOption {
          description = "quobyte represents a Quobyte mount on the host that shares a pod's lifetime. Deprecated: Quobyte is deprecated and the in-tree quobyte type is no longer supported.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecVolumesQuobyte"));
        };
        "rbd" = mkOption {
          description = "rbd represents a Rados Block Device mount on the host that shares a pod's lifetime. Deprecated: RBD is deprecated and the in-tree rbd type is no longer supported. More info: https://examples.k8s.io/volumes/rbd/README.md";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecVolumesRbd"));
        };
        "scaleIO" = mkOption {
          description = "scaleIO represents a ScaleIO persistent volume attached and mounted on Kubernetes nodes. Deprecated: ScaleIO is deprecated and the in-tree scaleIO type is no longer supported.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecVolumesScaleIO"));
        };
        "secret" = mkOption {
          description = "secret represents a secret that should populate this volume. More info: https://kubernetes.io/docs/concepts/storage/volumes#secret";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecVolumesSecret"));
        };
        "storageos" = mkOption {
          description = "storageOS represents a StorageOS volume attached and mounted on Kubernetes nodes. Deprecated: StorageOS is deprecated and the in-tree storageos type is no longer supported.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecVolumesStorageos"));
        };
        "vsphereVolume" = mkOption {
          description = "vsphereVolume represents a vSphere volume attached and mounted on kubelets host machine. Deprecated: VsphereVolume is deprecated. All operations for the in-tree vsphereVolume type are redirected to the csi.vsphere.vmware.com CSI driver.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecVolumesVsphereVolume"));
        };
      };

      config = {
        "awsElasticBlockStore" = mkOverride 1002 null;
        "azureDisk" = mkOverride 1002 null;
        "azureFile" = mkOverride 1002 null;
        "cephfs" = mkOverride 1002 null;
        "cinder" = mkOverride 1002 null;
        "configMap" = mkOverride 1002 null;
        "csi" = mkOverride 1002 null;
        "downwardAPI" = mkOverride 1002 null;
        "emptyDir" = mkOverride 1002 null;
        "ephemeral" = mkOverride 1002 null;
        "fc" = mkOverride 1002 null;
        "flexVolume" = mkOverride 1002 null;
        "flocker" = mkOverride 1002 null;
        "gcePersistentDisk" = mkOverride 1002 null;
        "gitRepo" = mkOverride 1002 null;
        "glusterfs" = mkOverride 1002 null;
        "hostPath" = mkOverride 1002 null;
        "image" = mkOverride 1002 null;
        "iscsi" = mkOverride 1002 null;
        "nfs" = mkOverride 1002 null;
        "persistentVolumeClaim" = mkOverride 1002 null;
        "photonPersistentDisk" = mkOverride 1002 null;
        "portworxVolume" = mkOverride 1002 null;
        "projected" = mkOverride 1002 null;
        "quobyte" = mkOverride 1002 null;
        "rbd" = mkOverride 1002 null;
        "scaleIO" = mkOverride 1002 null;
        "secret" = mkOverride 1002 null;
        "storageos" = mkOverride 1002 null;
        "vsphereVolume" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecVolumesAwsElasticBlockStore" = {

      options = {
        "fsType" = mkOption {
          description = "fsType is the filesystem type of the volume that you want to mount. Tip: Ensure that the filesystem type is supported by the host operating system. Examples: \"ext4\", \"xfs\", \"ntfs\". Implicitly inferred to be \"ext4\" if unspecified. More info: https://kubernetes.io/docs/concepts/storage/volumes#awselasticblockstore";
          type = (types.nullOr types.str);
        };
        "partition" = mkOption {
          description = "partition is the partition in the volume that you want to mount. If omitted, the default is to mount by volume name. Examples: For volume /dev/sda1, you specify the partition as \"1\". Similarly, the volume partition for /dev/sda is \"0\" (or you can leave the property empty).";
          type = (types.nullOr types.int);
        };
        "readOnly" = mkOption {
          description = "readOnly value true will force the readOnly setting in VolumeMounts. More info: https://kubernetes.io/docs/concepts/storage/volumes#awselasticblockstore";
          type = (types.nullOr types.bool);
        };
        "volumeID" = mkOption {
          description = "volumeID is unique ID of the persistent disk resource in AWS (Amazon EBS volume). More info: https://kubernetes.io/docs/concepts/storage/volumes#awselasticblockstore";
          type = types.str;
        };
      };

      config = {
        "fsType" = mkOverride 1002 null;
        "partition" = mkOverride 1002 null;
        "readOnly" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecVolumesAzureDisk" = {

      options = {
        "cachingMode" = mkOption {
          description = "cachingMode is the Host Caching mode: None, Read Only, Read Write.";
          type = (types.nullOr types.str);
        };
        "diskName" = mkOption {
          description = "diskName is the Name of the data disk in the blob storage";
          type = types.str;
        };
        "diskURI" = mkOption {
          description = "diskURI is the URI of data disk in the blob storage";
          type = types.str;
        };
        "fsType" = mkOption {
          description = "fsType is Filesystem type to mount. Must be a filesystem type supported by the host operating system. Ex. \"ext4\", \"xfs\", \"ntfs\". Implicitly inferred to be \"ext4\" if unspecified.";
          type = (types.nullOr types.str);
        };
        "kind" = mkOption {
          description = "kind expected values are Shared: multiple blob disks per storage account  Dedicated: single blob disk per storage account  Managed: azure managed data disk (only in managed availability set). defaults to shared";
          type = (types.nullOr types.str);
        };
        "readOnly" = mkOption {
          description = "readOnly Defaults to false (read/write). ReadOnly here will force the ReadOnly setting in VolumeMounts.";
          type = (types.nullOr types.bool);
        };
      };

      config = {
        "cachingMode" = mkOverride 1002 null;
        "fsType" = mkOverride 1002 null;
        "kind" = mkOverride 1002 null;
        "readOnly" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecVolumesAzureFile" = {

      options = {
        "readOnly" = mkOption {
          description = "readOnly defaults to false (read/write). ReadOnly here will force the ReadOnly setting in VolumeMounts.";
          type = (types.nullOr types.bool);
        };
        "secretName" = mkOption {
          description = "secretName is the  name of secret that contains Azure Storage Account Name and Key";
          type = types.str;
        };
        "shareName" = mkOption {
          description = "shareName is the azure share Name";
          type = types.str;
        };
      };

      config = {
        "readOnly" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecVolumesCephfs" = {

      options = {
        "monitors" = mkOption {
          description = "monitors is Required: Monitors is a collection of Ceph monitors More info: https://examples.k8s.io/volumes/cephfs/README.md#how-to-use-it";
          type = (types.listOf types.str);
        };
        "path" = mkOption {
          description = "path is Optional: Used as the mounted root, rather than the full Ceph tree, default is /";
          type = (types.nullOr types.str);
        };
        "readOnly" = mkOption {
          description = "readOnly is Optional: Defaults to false (read/write). ReadOnly here will force the ReadOnly setting in VolumeMounts. More info: https://examples.k8s.io/volumes/cephfs/README.md#how-to-use-it";
          type = (types.nullOr types.bool);
        };
        "secretFile" = mkOption {
          description = "secretFile is Optional: SecretFile is the path to key ring for User, default is /etc/ceph/user.secret More info: https://examples.k8s.io/volumes/cephfs/README.md#how-to-use-it";
          type = (types.nullOr types.str);
        };
        "secretRef" = mkOption {
          description = "secretRef is Optional: SecretRef is reference to the authentication secret for User, default is empty. More info: https://examples.k8s.io/volumes/cephfs/README.md#how-to-use-it";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecVolumesCephfsSecretRef"));
        };
        "user" = mkOption {
          description = "user is optional: User is the rados user name, default is admin More info: https://examples.k8s.io/volumes/cephfs/README.md#how-to-use-it";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "path" = mkOverride 1002 null;
        "readOnly" = mkOverride 1002 null;
        "secretFile" = mkOverride 1002 null;
        "secretRef" = mkOverride 1002 null;
        "user" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecVolumesCephfsSecretRef" = {

      options = {
        "name" = mkOption {
          description = "Name of the referent. This field is effectively required, but due to backwards compatibility is allowed to be empty. Instances of this type with an empty value here are almost certainly wrong. More info: https://kubernetes.io/docs/concepts/overview/working-with-objects/names/#names";
          type = types.str;
        };
      };

      config = { };

    };
    "kaniop.rs.v1beta1.KanidmSpecVolumesCinder" = {

      options = {
        "fsType" = mkOption {
          description = "fsType is the filesystem type to mount. Must be a filesystem type supported by the host operating system. Examples: \"ext4\", \"xfs\", \"ntfs\". Implicitly inferred to be \"ext4\" if unspecified. More info: https://examples.k8s.io/mysql-cinder-pd/README.md";
          type = (types.nullOr types.str);
        };
        "readOnly" = mkOption {
          description = "readOnly defaults to false (read/write). ReadOnly here will force the ReadOnly setting in VolumeMounts. More info: https://examples.k8s.io/mysql-cinder-pd/README.md";
          type = (types.nullOr types.bool);
        };
        "secretRef" = mkOption {
          description = "secretRef is optional: points to a secret object containing parameters used to connect to OpenStack.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecVolumesCinderSecretRef"));
        };
        "volumeID" = mkOption {
          description = "volumeID used to identify the volume in cinder. More info: https://examples.k8s.io/mysql-cinder-pd/README.md";
          type = types.str;
        };
      };

      config = {
        "fsType" = mkOverride 1002 null;
        "readOnly" = mkOverride 1002 null;
        "secretRef" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecVolumesCinderSecretRef" = {

      options = {
        "name" = mkOption {
          description = "Name of the referent. This field is effectively required, but due to backwards compatibility is allowed to be empty. Instances of this type with an empty value here are almost certainly wrong. More info: https://kubernetes.io/docs/concepts/overview/working-with-objects/names/#names";
          type = types.str;
        };
      };

      config = { };

    };
    "kaniop.rs.v1beta1.KanidmSpecVolumesConfigMap" = {

      options = {
        "defaultMode" = mkOption {
          description = "defaultMode is optional: mode bits used to set permissions on created files by default. Must be an octal value between 0000 and 0777 or a decimal value between 0 and 511. YAML accepts both octal and decimal values, JSON requires decimal values for mode bits. Defaults to 0644. Directories within the path are not affected by this setting. This might be in conflict with other options that affect the file mode, like fsGroup, and the result can be other mode bits set.";
          type = (types.nullOr types.int);
        };
        "items" = mkOption {
          description = "items if unspecified, each key-value pair in the Data field of the referenced ConfigMap will be projected into the volume as a file whose name is the key and content is the value. If specified, the listed keys will be projected into the specified paths, and unlisted keys will not be present. If a key is specified which is not present in the ConfigMap, the volume setup will error unless it is marked optional. Paths must be relative and may not contain the '..' path or start with '..'.";
          type = (
            types.nullOr (types.listOf (submoduleOf "kaniop.rs.v1beta1.KanidmSpecVolumesConfigMapItems"))
          );
        };
        "name" = mkOption {
          description = "Name of the referent. This field is effectively required, but due to backwards compatibility is allowed to be empty. Instances of this type with an empty value here are almost certainly wrong. More info: https://kubernetes.io/docs/concepts/overview/working-with-objects/names/#names";
          type = types.str;
        };
        "optional" = mkOption {
          description = "optional specify whether the ConfigMap or its keys must be defined";
          type = (types.nullOr types.bool);
        };
      };

      config = {
        "defaultMode" = mkOverride 1002 null;
        "items" = mkOverride 1002 null;
        "optional" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecVolumesConfigMapItems" = {

      options = {
        "key" = mkOption {
          description = "key is the key to project.";
          type = types.str;
        };
        "mode" = mkOption {
          description = "mode is Optional: mode bits used to set permissions on this file. Must be an octal value between 0000 and 0777 or a decimal value between 0 and 511. YAML accepts both octal and decimal values, JSON requires decimal values for mode bits. If not specified, the volume defaultMode will be used. This might be in conflict with other options that affect the file mode, like fsGroup, and the result can be other mode bits set.";
          type = (types.nullOr types.int);
        };
        "path" = mkOption {
          description = "path is the relative path of the file to map the key to. May not be an absolute path. May not contain the path element '..'. May not start with the string '..'.";
          type = types.str;
        };
      };

      config = {
        "mode" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecVolumesCsi" = {

      options = {
        "driver" = mkOption {
          description = "driver is the name of the CSI driver that handles this volume. Consult with your admin for the correct name as registered in the cluster.";
          type = types.str;
        };
        "fsType" = mkOption {
          description = "fsType to mount. Ex. \"ext4\", \"xfs\", \"ntfs\". If not provided, the empty value is passed to the associated CSI driver which will determine the default filesystem to apply.";
          type = (types.nullOr types.str);
        };
        "nodePublishSecretRef" = mkOption {
          description = "nodePublishSecretRef is a reference to the secret object containing sensitive information to pass to the CSI driver to complete the CSI NodePublishVolume and NodeUnpublishVolume calls. This field is optional, and  may be empty if no secret is required. If the secret object contains more than one secret, all secret references are passed.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecVolumesCsiNodePublishSecretRef"));
        };
        "readOnly" = mkOption {
          description = "readOnly specifies a read-only configuration for the volume. Defaults to false (read/write).";
          type = (types.nullOr types.bool);
        };
        "volumeAttributes" = mkOption {
          description = "volumeAttributes stores driver-specific properties that are passed to the CSI driver. Consult your driver's documentation for supported values.";
          type = (types.nullOr (types.attrsOf types.str));
        };
      };

      config = {
        "fsType" = mkOverride 1002 null;
        "nodePublishSecretRef" = mkOverride 1002 null;
        "readOnly" = mkOverride 1002 null;
        "volumeAttributes" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecVolumesCsiNodePublishSecretRef" = {

      options = {
        "name" = mkOption {
          description = "Name of the referent. This field is effectively required, but due to backwards compatibility is allowed to be empty. Instances of this type with an empty value here are almost certainly wrong. More info: https://kubernetes.io/docs/concepts/overview/working-with-objects/names/#names";
          type = types.str;
        };
      };

      config = { };

    };
    "kaniop.rs.v1beta1.KanidmSpecVolumesDownwardAPI" = {

      options = {
        "defaultMode" = mkOption {
          description = "Optional: mode bits to use on created files by default. Must be a Optional: mode bits used to set permissions on created files by default. Must be an octal value between 0000 and 0777 or a decimal value between 0 and 511. YAML accepts both octal and decimal values, JSON requires decimal values for mode bits. Defaults to 0644. Directories within the path are not affected by this setting. This might be in conflict with other options that affect the file mode, like fsGroup, and the result can be other mode bits set.";
          type = (types.nullOr types.int);
        };
        "items" = mkOption {
          description = "Items is a list of downward API volume file";
          type = (
            types.nullOr (types.listOf (submoduleOf "kaniop.rs.v1beta1.KanidmSpecVolumesDownwardAPIItems"))
          );
        };
      };

      config = {
        "defaultMode" = mkOverride 1002 null;
        "items" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecVolumesDownwardAPIItems" = {

      options = {
        "fieldRef" = mkOption {
          description = "Required: Selects a field of the pod: only annotations, labels, name, namespace and uid are supported.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecVolumesDownwardAPIItemsFieldRef"));
        };
        "mode" = mkOption {
          description = "Optional: mode bits used to set permissions on this file, must be an octal value between 0000 and 0777 or a decimal value between 0 and 511. YAML accepts both octal and decimal values, JSON requires decimal values for mode bits. If not specified, the volume defaultMode will be used. This might be in conflict with other options that affect the file mode, like fsGroup, and the result can be other mode bits set.";
          type = (types.nullOr types.int);
        };
        "path" = mkOption {
          description = "Required: Path is  the relative path name of the file to be created. Must not be absolute or contain the '..' path. Must be utf-8 encoded. The first item of the relative path must not start with '..'";
          type = types.str;
        };
        "resourceFieldRef" = mkOption {
          description = "Selects a resource of the container: only resources limits and requests (limits.cpu, limits.memory, requests.cpu and requests.memory) are currently supported.";
          type = (
            types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecVolumesDownwardAPIItemsResourceFieldRef")
          );
        };
      };

      config = {
        "fieldRef" = mkOverride 1002 null;
        "mode" = mkOverride 1002 null;
        "resourceFieldRef" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecVolumesDownwardAPIItemsFieldRef" = {

      options = {
        "apiVersion" = mkOption {
          description = "Version of the schema the FieldPath is written in terms of, defaults to \"v1\".";
          type = (types.nullOr types.str);
        };
        "fieldPath" = mkOption {
          description = "Path of the field to select in the specified API version.";
          type = types.str;
        };
      };

      config = {
        "apiVersion" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecVolumesDownwardAPIItemsResourceFieldRef" = {

      options = {
        "containerName" = mkOption {
          description = "Container name: required for volumes, optional for env vars";
          type = (types.nullOr types.str);
        };
        "divisor" = mkOption {
          description = "Specifies the output format of the exposed resources, defaults to \"1\"";
          type = (types.nullOr (types.either types.int types.str));
        };
        "resource" = mkOption {
          description = "Required: resource to select";
          type = types.str;
        };
      };

      config = {
        "containerName" = mkOverride 1002 null;
        "divisor" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecVolumesEmptyDir" = {

      options = {
        "medium" = mkOption {
          description = "medium represents what type of storage medium should back this directory. The default is \"\" which means to use the node's default medium. Must be an empty string (default) or Memory. More info: https://kubernetes.io/docs/concepts/storage/volumes#emptydir";
          type = (types.nullOr types.str);
        };
        "sizeLimit" = mkOption {
          description = "sizeLimit is the total amount of local storage required for this EmptyDir volume. The size limit is also applicable for memory medium. The maximum usage on memory medium EmptyDir would be the minimum value between the SizeLimit specified here and the sum of memory limits of all containers in a pod. The default is nil which means that the limit is undefined. More info: https://kubernetes.io/docs/concepts/storage/volumes#emptydir";
          type = (types.nullOr (types.either types.int types.str));
        };
      };

      config = {
        "medium" = mkOverride 1002 null;
        "sizeLimit" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecVolumesEphemeral" = {

      options = {
        "volumeClaimTemplate" = mkOption {
          description = "Will be used to create a stand-alone PVC to provision the volume. The pod in which this EphemeralVolumeSource is embedded will be the owner of the PVC, i.e. the PVC will be deleted together with the pod.  The name of the PVC will be `<pod name>-<volume name>` where `<volume name>` is the name from the `PodSpec.Volumes` array entry. Pod validation will reject the pod if the concatenated name is not valid for a PVC (for example, too long).\n\nAn existing PVC with that name that is not owned by the pod will *not* be used for the pod to avoid using an unrelated volume by mistake. Starting the pod is then blocked until the unrelated PVC is removed. If such a pre-created PVC is meant to be used by the pod, the PVC has to updated with an owner reference to the pod once the pod exists. Normally this should not be necessary, but it may be useful when manually reconstructing a broken cluster.\n\nThis field is read-only and no changes will be made by Kubernetes to the PVC after it has been created.\n\nRequired, must not be nil.";
          type = (
            types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecVolumesEphemeralVolumeClaimTemplate")
          );
        };
      };

      config = {
        "volumeClaimTemplate" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecVolumesEphemeralVolumeClaimTemplate" = {

      options = {
        "metadata" = mkOption {
          description = "May contain labels and annotations that will be copied into the PVC when creating it. No other fields are allowed and will be rejected during validation.";
          type = (
            types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecVolumesEphemeralVolumeClaimTemplateMetadata")
          );
        };
        "spec" = mkOption {
          description = "The specification for the PersistentVolumeClaim. The entire content is copied unchanged into the PVC that gets created from this template. The same fields as in a PersistentVolumeClaim are also valid here.";
          type = (submoduleOf "kaniop.rs.v1beta1.KanidmSpecVolumesEphemeralVolumeClaimTemplateSpec");
        };
      };

      config = {
        "metadata" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecVolumesEphemeralVolumeClaimTemplateMetadata" = {

      options = {
        "annotations" = mkOption {
          description = "Annotations is an unstructured key value map stored with a resource that may be set by external tools to store and retrieve arbitrary metadata. They are not queryable and should be preserved when modifying objects. More info: https://kubernetes.io/docs/concepts/overview/working-with-objects/annotations";
          type = (types.nullOr (types.attrsOf types.str));
        };
        "creationTimestamp" = mkOption {
          description = "CreationTimestamp is a timestamp representing the server time when this object was created. It is not guaranteed to be set in happens-before order across separate operations. Clients may not set this value. It is represented in RFC3339 form and is in UTC.\n\nPopulated by the system. Read-only. Null for lists. More info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#metadata";
          type = (types.nullOr types.str);
        };
        "deletionGracePeriodSeconds" = mkOption {
          description = "Number of seconds allowed for this object to gracefully terminate before it will be removed from the system. Only set when deletionTimestamp is also set. May only be shortened. Read-only.";
          type = (types.nullOr types.int);
        };
        "deletionTimestamp" = mkOption {
          description = "DeletionTimestamp is RFC 3339 date and time at which this resource will be deleted. This field is set by the server when a graceful deletion is requested by the user, and is not directly settable by a client. The resource is expected to be deleted (no longer visible from resource lists, and not reachable by name) after the time in this field, once the finalizers list is empty. As long as the finalizers list contains items, deletion is blocked. Once the deletionTimestamp is set, this value may not be unset or be set further into the future, although it may be shortened or the resource may be deleted prior to this time. For example, a user may request that a pod is deleted in 30 seconds. The Kubelet will react by sending a graceful termination signal to the containers in the pod. After that 30 seconds, the Kubelet will send a hard termination signal (SIGKILL) to the container and after cleanup, remove the pod from the API. In the presence of network partitions, this object may still exist after this timestamp, until an administrator or automated process can determine the resource is fully terminated. If not set, graceful deletion of the object has not been requested.\n\nPopulated by the system when a graceful deletion is requested. Read-only. More info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#metadata";
          type = (types.nullOr types.str);
        };
        "finalizers" = mkOption {
          description = "Must be empty before the object is deleted from the registry. Each entry is an identifier for the responsible component that will remove the entry from the list. If the deletionTimestamp of the object is non-nil, entries in this list can only be removed. Finalizers may be processed and removed in any order.  Order is NOT enforced because it introduces significant risk of stuck finalizers. finalizers is a shared field, any actor with permission can reorder it. If the finalizer list is processed in order, then this can lead to a situation in which the component responsible for the first finalizer in the list is waiting for a signal (field value, external system, or other) produced by a component responsible for a finalizer later in the list, resulting in a deadlock. Without enforced ordering finalizers are free to order amongst themselves and are not vulnerable to ordering changes in the list.";
          type = (types.nullOr (types.listOf types.str));
        };
        "generateName" = mkOption {
          description = "GenerateName is an optional prefix, used by the server, to generate a unique name ONLY IF the Name field has not been provided. If this field is used, the name returned to the client will be different than the name passed. This value will also be combined with a unique suffix. The provided value has the same validation rules as the Name field, and may be truncated by the length of the suffix required to make the value unique on the server.\n\nIf this field is specified and the generated name exists, the server will return a 409.\n\nApplied only if Name is not specified. More info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#idempotency";
          type = (types.nullOr types.str);
        };
        "generation" = mkOption {
          description = "A sequence number representing a specific generation of the desired state. Populated by the system. Read-only.";
          type = (types.nullOr types.int);
        };
        "labels" = mkOption {
          description = "Map of string keys and values that can be used to organize and categorize (scope and select) objects. May match selectors of replication controllers and services. More info: https://kubernetes.io/docs/concepts/overview/working-with-objects/labels";
          type = (types.nullOr (types.attrsOf types.str));
        };
        "managedFields" = mkOption {
          description = "ManagedFields maps workflow-id and version to the set of fields that are managed by that workflow. This is mostly for internal housekeeping, and users typically shouldn't need to set or understand this field. A workflow can be the user's name, a controller's name, or the name of a specific apply path like \"ci-cd\". The set of fields is always in the version that the workflow used when modifying the object.";
          type = (
            types.nullOr (
              types.listOf (
                submoduleOf "kaniop.rs.v1beta1.KanidmSpecVolumesEphemeralVolumeClaimTemplateMetadataManagedFields"
              )
            )
          );
        };
        "name" = mkOption {
          description = "Name must be unique within a namespace. Is required when creating resources, although some resources may allow a client to request the generation of an appropriate name automatically. Name is primarily intended for creation idempotence and configuration definition. Cannot be updated. More info: https://kubernetes.io/docs/concepts/overview/working-with-objects/names#names";
          type = (types.nullOr types.str);
        };
        "namespace" = mkOption {
          description = "Namespace defines the space within which each name must be unique. An empty namespace is equivalent to the \"default\" namespace, but \"default\" is the canonical representation. Not all objects are required to be scoped to a namespace - the value of this field for those objects will be empty.\n\nMust be a DNS_LABEL. Cannot be updated. More info: https://kubernetes.io/docs/concepts/overview/working-with-objects/namespaces";
          type = (types.nullOr types.str);
        };
        "ownerReferences" = mkOption {
          description = "List of objects depended by this object. If ALL objects in the list have been deleted, this object will be garbage collected. If this object is managed by a controller, then an entry in this list will point to this controller, with the controller field set to true. There cannot be more than one managing controller.";
          type = (
            types.nullOr (
              coerceAttrsOfSubmodulesToListByKey
                "kaniop.rs.v1beta1.KanidmSpecVolumesEphemeralVolumeClaimTemplateMetadataOwnerReferences"
                "name"
                [ ]
            )
          );
          apply = attrsToList;
        };
        "resourceVersion" = mkOption {
          description = "An opaque value that represents the internal version of this object that can be used by clients to determine when objects have changed. May be used for optimistic concurrency, change detection, and the watch operation on a resource or set of resources. Clients must treat these values as opaque and passed unmodified back to the server. They may only be valid for a particular resource or set of resources.\n\nPopulated by the system. Read-only. Value must be treated as opaque by clients and . More info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#concurrency-control-and-consistency";
          type = (types.nullOr types.str);
        };
        "selfLink" = mkOption {
          description = "Deprecated: selfLink is a legacy read-only field that is no longer populated by the system.";
          type = (types.nullOr types.str);
        };
        "uid" = mkOption {
          description = "UID is the unique in time and space value for this object. It is typically generated by the server on successful creation of a resource and is not allowed to change on PUT operations.\n\nPopulated by the system. Read-only. More info: https://kubernetes.io/docs/concepts/overview/working-with-objects/names#uids";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "annotations" = mkOverride 1002 null;
        "creationTimestamp" = mkOverride 1002 null;
        "deletionGracePeriodSeconds" = mkOverride 1002 null;
        "deletionTimestamp" = mkOverride 1002 null;
        "finalizers" = mkOverride 1002 null;
        "generateName" = mkOverride 1002 null;
        "generation" = mkOverride 1002 null;
        "labels" = mkOverride 1002 null;
        "managedFields" = mkOverride 1002 null;
        "name" = mkOverride 1002 null;
        "namespace" = mkOverride 1002 null;
        "ownerReferences" = mkOverride 1002 null;
        "resourceVersion" = mkOverride 1002 null;
        "selfLink" = mkOverride 1002 null;
        "uid" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecVolumesEphemeralVolumeClaimTemplateMetadataManagedFields" = {

      options = {
        "apiVersion" = mkOption {
          description = "APIVersion defines the version of this resource that this field set applies to. The format is \"group/version\" just like the top-level APIVersion field. It is necessary to track the version of a field set because it cannot be automatically converted.";
          type = (types.nullOr types.str);
        };
        "fieldsType" = mkOption {
          description = "FieldsType is the discriminator for the different fields format and version. There is currently only one possible value: \"FieldsV1\"";
          type = (types.nullOr types.str);
        };
        "fieldsV1" = mkOption {
          description = "FieldsV1 holds the first JSON version format as described in the \"FieldsV1\" type.";
          type = (types.nullOr types.attrs);
        };
        "manager" = mkOption {
          description = "Manager is an identifier of the workflow managing these fields.";
          type = (types.nullOr types.str);
        };
        "operation" = mkOption {
          description = "Operation is the type of operation which lead to this ManagedFieldsEntry being created. The only valid values for this field are 'Apply' and 'Update'.";
          type = (types.nullOr types.str);
        };
        "subresource" = mkOption {
          description = "Subresource is the name of the subresource used to update that object, or empty string if the object was updated through the main resource. The value of this field is used to distinguish between managers, even if they share the same name. For example, a status update will be distinct from a regular update using the same manager name. Note that the APIVersion field is not related to the Subresource field and it always corresponds to the version of the main resource.";
          type = (types.nullOr types.str);
        };
        "time" = mkOption {
          description = "Time is the timestamp of when the ManagedFields entry was added. The timestamp will also be updated if a field is added, the manager changes any of the owned fields value or removes a field. The timestamp does not update when a field is removed from the entry because another manager took it over.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "apiVersion" = mkOverride 1002 null;
        "fieldsType" = mkOverride 1002 null;
        "fieldsV1" = mkOverride 1002 null;
        "manager" = mkOverride 1002 null;
        "operation" = mkOverride 1002 null;
        "subresource" = mkOverride 1002 null;
        "time" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecVolumesEphemeralVolumeClaimTemplateMetadataOwnerReferences" = {

      options = {
        "apiVersion" = mkOption {
          description = "API version of the referent.";
          type = types.str;
        };
        "blockOwnerDeletion" = mkOption {
          description = "If true, AND if the owner has the \"foregroundDeletion\" finalizer, then the owner cannot be deleted from the key-value store until this reference is removed. See https://kubernetes.io/docs/concepts/architecture/garbage-collection/#foreground-deletion for how the garbage collector interacts with this field and enforces the foreground deletion. Defaults to false. To set this field, a user needs \"delete\" permission of the owner, otherwise 422 (Unprocessable Entity) will be returned.";
          type = (types.nullOr types.bool);
        };
        "controller" = mkOption {
          description = "If true, this reference points to the managing controller.";
          type = (types.nullOr types.bool);
        };
        "kind" = mkOption {
          description = "Kind of the referent. More info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#types-kinds";
          type = types.str;
        };
        "name" = mkOption {
          description = "Name of the referent. More info: https://kubernetes.io/docs/concepts/overview/working-with-objects/names#names";
          type = types.str;
        };
        "uid" = mkOption {
          description = "UID of the referent. More info: https://kubernetes.io/docs/concepts/overview/working-with-objects/names#uids";
          type = types.str;
        };
      };

      config = {
        "blockOwnerDeletion" = mkOverride 1002 null;
        "controller" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecVolumesEphemeralVolumeClaimTemplateSpec" = {

      options = {
        "accessModes" = mkOption {
          description = "accessModes contains the desired access modes the volume should have. More info: https://kubernetes.io/docs/concepts/storage/persistent-volumes#access-modes-1";
          type = (types.nullOr (types.listOf types.str));
        };
        "dataSource" = mkOption {
          description = "dataSource field can be used to specify either: * An existing VolumeSnapshot object (snapshot.storage.k8s.io/VolumeSnapshot) * An existing PVC (PersistentVolumeClaim) If the provisioner or an external controller can support the specified data source, it will create a new volume based on the contents of the specified data source. When the AnyVolumeDataSource feature gate is enabled, dataSource contents will be copied to dataSourceRef, and dataSourceRef contents will be copied to dataSource when dataSourceRef.namespace is not specified. If the namespace is specified, then dataSourceRef will not be copied to dataSource.";
          type = (
            types.nullOr (
              submoduleOf "kaniop.rs.v1beta1.KanidmSpecVolumesEphemeralVolumeClaimTemplateSpecDataSource"
            )
          );
        };
        "dataSourceRef" = mkOption {
          description = "dataSourceRef specifies the object from which to populate the volume with data, if a non-empty volume is desired. This may be any object from a non-empty API group (non core object) or a PersistentVolumeClaim object. When this field is specified, volume binding will only succeed if the type of the specified object matches some installed volume populator or dynamic provisioner. This field will replace the functionality of the dataSource field and as such if both fields are non-empty, they must have the same value. For backwards compatibility, when namespace isn't specified in dataSourceRef, both fields (dataSource and dataSourceRef) will be set to the same value automatically if one of them is empty and the other is non-empty. When namespace is specified in dataSourceRef, dataSource isn't set to the same value and must be empty. There are three important differences between dataSource and dataSourceRef: * While dataSource only allows two specific types of objects, dataSourceRef\n  allows any non-core object, as well as PersistentVolumeClaim objects.\n* While dataSource ignores disallowed values (dropping them), dataSourceRef\n  preserves all values, and generates an error if a disallowed value is\n  specified.\n* While dataSource only allows local objects, dataSourceRef allows objects\n  in any namespaces.\n(Beta) Using this field requires the AnyVolumeDataSource feature gate to be enabled. (Alpha) Using the namespace field of dataSourceRef requires the CrossNamespaceVolumeDataSource feature gate to be enabled.";
          type = (
            types.nullOr (
              submoduleOf "kaniop.rs.v1beta1.KanidmSpecVolumesEphemeralVolumeClaimTemplateSpecDataSourceRef"
            )
          );
        };
        "resources" = mkOption {
          description = "resources represents the minimum resources the volume should have. If RecoverVolumeExpansionFailure feature is enabled users are allowed to specify resource requirements that are lower than previous value but must still be higher than capacity recorded in the status field of the claim. More info: https://kubernetes.io/docs/concepts/storage/persistent-volumes#resources";
          type = (
            types.nullOr (
              submoduleOf "kaniop.rs.v1beta1.KanidmSpecVolumesEphemeralVolumeClaimTemplateSpecResources"
            )
          );
        };
        "selector" = mkOption {
          description = "selector is a label query over volumes to consider for binding.";
          type = (
            types.nullOr (
              submoduleOf "kaniop.rs.v1beta1.KanidmSpecVolumesEphemeralVolumeClaimTemplateSpecSelector"
            )
          );
        };
        "storageClassName" = mkOption {
          description = "storageClassName is the name of the StorageClass required by the claim. More info: https://kubernetes.io/docs/concepts/storage/persistent-volumes#class-1";
          type = (types.nullOr types.str);
        };
        "volumeAttributesClassName" = mkOption {
          description = "volumeAttributesClassName may be used to set the VolumeAttributesClass used by this claim. If specified, the CSI driver will create or update the volume with the attributes defined in the corresponding VolumeAttributesClass. This has a different purpose than storageClassName, it can be changed after the claim is created. An empty string value means that no VolumeAttributesClass will be applied to the claim but it's not allowed to reset this field to empty string once it is set. If unspecified and the PersistentVolumeClaim is unbound, the default VolumeAttributesClass will be set by the persistentvolume controller if it exists. If the resource referred to by volumeAttributesClass does not exist, this PersistentVolumeClaim will be set to a Pending state, as reflected by the modifyVolumeStatus field, until such as a resource exists. More info: https://kubernetes.io/docs/concepts/storage/volume-attributes-classes/ (Beta) Using this field requires the VolumeAttributesClass feature gate to be enabled (off by default).";
          type = (types.nullOr types.str);
        };
        "volumeMode" = mkOption {
          description = "volumeMode defines what type of volume is required by the claim. Value of Filesystem is implied when not included in claim spec.";
          type = (types.nullOr types.str);
        };
        "volumeName" = mkOption {
          description = "volumeName is the binding reference to the PersistentVolume backing this claim.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "accessModes" = mkOverride 1002 null;
        "dataSource" = mkOverride 1002 null;
        "dataSourceRef" = mkOverride 1002 null;
        "resources" = mkOverride 1002 null;
        "selector" = mkOverride 1002 null;
        "storageClassName" = mkOverride 1002 null;
        "volumeAttributesClassName" = mkOverride 1002 null;
        "volumeMode" = mkOverride 1002 null;
        "volumeName" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecVolumesEphemeralVolumeClaimTemplateSpecDataSource" = {

      options = {
        "apiGroup" = mkOption {
          description = "APIGroup is the group for the resource being referenced. If APIGroup is not specified, the specified Kind must be in the core API group. For any other third-party types, APIGroup is required.";
          type = (types.nullOr types.str);
        };
        "kind" = mkOption {
          description = "Kind is the type of resource being referenced";
          type = types.str;
        };
        "name" = mkOption {
          description = "Name is the name of resource being referenced";
          type = types.str;
        };
      };

      config = {
        "apiGroup" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecVolumesEphemeralVolumeClaimTemplateSpecDataSourceRef" = {

      options = {
        "apiGroup" = mkOption {
          description = "APIGroup is the group for the resource being referenced. If APIGroup is not specified, the specified Kind must be in the core API group. For any other third-party types, APIGroup is required.";
          type = (types.nullOr types.str);
        };
        "kind" = mkOption {
          description = "Kind is the type of resource being referenced";
          type = types.str;
        };
        "name" = mkOption {
          description = "Name is the name of resource being referenced";
          type = types.str;
        };
        "namespace" = mkOption {
          description = "Namespace is the namespace of resource being referenced Note that when a namespace is specified, a gateway.networking.k8s.io/ReferenceGrant object is required in the referent namespace to allow that namespace's owner to accept the reference. See the ReferenceGrant documentation for details. (Alpha) This field requires the CrossNamespaceVolumeDataSource feature gate to be enabled.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "apiGroup" = mkOverride 1002 null;
        "namespace" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecVolumesEphemeralVolumeClaimTemplateSpecResources" = {

      options = {
        "limits" = mkOption {
          description = "Limits describes the maximum amount of compute resources allowed. More info: https://kubernetes.io/docs/concepts/configuration/manage-resources-containers/";
          type = (types.nullOr (types.attrsOf (types.either types.int types.str)));
        };
        "requests" = mkOption {
          description = "Requests describes the minimum amount of compute resources required. If Requests is omitted for a container, it defaults to Limits if that is explicitly specified, otherwise to an implementation-defined value. Requests cannot exceed Limits. More info: https://kubernetes.io/docs/concepts/configuration/manage-resources-containers/";
          type = (types.nullOr (types.attrsOf (types.either types.int types.str)));
        };
      };

      config = {
        "limits" = mkOverride 1002 null;
        "requests" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecVolumesEphemeralVolumeClaimTemplateSpecSelector" = {

      options = {
        "matchExpressions" = mkOption {
          description = "matchExpressions is a list of label selector requirements. The requirements are ANDed.";
          type = (
            types.nullOr (
              types.listOf (
                submoduleOf "kaniop.rs.v1beta1.KanidmSpecVolumesEphemeralVolumeClaimTemplateSpecSelectorMatchExpressions"
              )
            )
          );
        };
        "matchLabels" = mkOption {
          description = "matchLabels is a map of {key,value} pairs. A single {key,value} in the matchLabels map is equivalent to an element of matchExpressions, whose key field is \"key\", the operator is \"In\", and the values array contains only \"value\". The requirements are ANDed.";
          type = (types.nullOr (types.attrsOf types.str));
        };
      };

      config = {
        "matchExpressions" = mkOverride 1002 null;
        "matchLabels" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecVolumesEphemeralVolumeClaimTemplateSpecSelectorMatchExpressions" = {

      options = {
        "key" = mkOption {
          description = "key is the label key that the selector applies to.";
          type = types.str;
        };
        "operator" = mkOption {
          description = "operator represents a key's relationship to a set of values. Valid operators are In, NotIn, Exists and DoesNotExist.";
          type = types.str;
        };
        "values" = mkOption {
          description = "values is an array of string values. If the operator is In or NotIn, the values array must be non-empty. If the operator is Exists or DoesNotExist, the values array must be empty. This array is replaced during a strategic merge patch.";
          type = (types.nullOr (types.listOf types.str));
        };
      };

      config = {
        "values" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecVolumesFc" = {

      options = {
        "fsType" = mkOption {
          description = "fsType is the filesystem type to mount. Must be a filesystem type supported by the host operating system. Ex. \"ext4\", \"xfs\", \"ntfs\". Implicitly inferred to be \"ext4\" if unspecified.";
          type = (types.nullOr types.str);
        };
        "lun" = mkOption {
          description = "lun is Optional: FC target lun number";
          type = (types.nullOr types.int);
        };
        "readOnly" = mkOption {
          description = "readOnly is Optional: Defaults to false (read/write). ReadOnly here will force the ReadOnly setting in VolumeMounts.";
          type = (types.nullOr types.bool);
        };
        "targetWWNs" = mkOption {
          description = "targetWWNs is Optional: FC target worldwide names (WWNs)";
          type = (types.nullOr (types.listOf types.str));
        };
        "wwids" = mkOption {
          description = "wwids Optional: FC volume world wide identifiers (wwids) Either wwids or combination of targetWWNs and lun must be set, but not both simultaneously.";
          type = (types.nullOr (types.listOf types.str));
        };
      };

      config = {
        "fsType" = mkOverride 1002 null;
        "lun" = mkOverride 1002 null;
        "readOnly" = mkOverride 1002 null;
        "targetWWNs" = mkOverride 1002 null;
        "wwids" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecVolumesFlexVolume" = {

      options = {
        "driver" = mkOption {
          description = "driver is the name of the driver to use for this volume.";
          type = types.str;
        };
        "fsType" = mkOption {
          description = "fsType is the filesystem type to mount. Must be a filesystem type supported by the host operating system. Ex. \"ext4\", \"xfs\", \"ntfs\". The default filesystem depends on FlexVolume script.";
          type = (types.nullOr types.str);
        };
        "options" = mkOption {
          description = "options is Optional: this field holds extra command options if any.";
          type = (types.nullOr (types.attrsOf types.str));
        };
        "readOnly" = mkOption {
          description = "readOnly is Optional: defaults to false (read/write). ReadOnly here will force the ReadOnly setting in VolumeMounts.";
          type = (types.nullOr types.bool);
        };
        "secretRef" = mkOption {
          description = "secretRef is Optional: secretRef is reference to the secret object containing sensitive information to pass to the plugin scripts. This may be empty if no secret object is specified. If the secret object contains more than one secret, all secrets are passed to the plugin scripts.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecVolumesFlexVolumeSecretRef"));
        };
      };

      config = {
        "fsType" = mkOverride 1002 null;
        "options" = mkOverride 1002 null;
        "readOnly" = mkOverride 1002 null;
        "secretRef" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecVolumesFlexVolumeSecretRef" = {

      options = {
        "name" = mkOption {
          description = "Name of the referent. This field is effectively required, but due to backwards compatibility is allowed to be empty. Instances of this type with an empty value here are almost certainly wrong. More info: https://kubernetes.io/docs/concepts/overview/working-with-objects/names/#names";
          type = types.str;
        };
      };

      config = { };

    };
    "kaniop.rs.v1beta1.KanidmSpecVolumesFlocker" = {

      options = {
        "datasetName" = mkOption {
          description = "datasetName is Name of the dataset stored as metadata -> name on the dataset for Flocker should be considered as deprecated";
          type = (types.nullOr types.str);
        };
        "datasetUUID" = mkOption {
          description = "datasetUUID is the UUID of the dataset. This is unique identifier of a Flocker dataset";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "datasetName" = mkOverride 1002 null;
        "datasetUUID" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecVolumesGcePersistentDisk" = {

      options = {
        "fsType" = mkOption {
          description = "fsType is filesystem type of the volume that you want to mount. Tip: Ensure that the filesystem type is supported by the host operating system. Examples: \"ext4\", \"xfs\", \"ntfs\". Implicitly inferred to be \"ext4\" if unspecified. More info: https://kubernetes.io/docs/concepts/storage/volumes#gcepersistentdisk";
          type = (types.nullOr types.str);
        };
        "partition" = mkOption {
          description = "partition is the partition in the volume that you want to mount. If omitted, the default is to mount by volume name. Examples: For volume /dev/sda1, you specify the partition as \"1\". Similarly, the volume partition for /dev/sda is \"0\" (or you can leave the property empty). More info: https://kubernetes.io/docs/concepts/storage/volumes#gcepersistentdisk";
          type = (types.nullOr types.int);
        };
        "pdName" = mkOption {
          description = "pdName is unique name of the PD resource in GCE. Used to identify the disk in GCE. More info: https://kubernetes.io/docs/concepts/storage/volumes#gcepersistentdisk";
          type = types.str;
        };
        "readOnly" = mkOption {
          description = "readOnly here will force the ReadOnly setting in VolumeMounts. Defaults to false. More info: https://kubernetes.io/docs/concepts/storage/volumes#gcepersistentdisk";
          type = (types.nullOr types.bool);
        };
      };

      config = {
        "fsType" = mkOverride 1002 null;
        "partition" = mkOverride 1002 null;
        "readOnly" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecVolumesGitRepo" = {

      options = {
        "directory" = mkOption {
          description = "directory is the target directory name. Must not contain or start with '..'.  If '.' is supplied, the volume directory will be the git repository.  Otherwise, if specified, the volume will contain the git repository in the subdirectory with the given name.";
          type = (types.nullOr types.str);
        };
        "repository" = mkOption {
          description = "repository is the URL";
          type = types.str;
        };
        "revision" = mkOption {
          description = "revision is the commit hash for the specified revision.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "directory" = mkOverride 1002 null;
        "revision" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecVolumesGlusterfs" = {

      options = {
        "endpoints" = mkOption {
          description = "endpoints is the endpoint name that details Glusterfs topology. More info: https://examples.k8s.io/volumes/glusterfs/README.md#create-a-pod";
          type = types.str;
        };
        "path" = mkOption {
          description = "path is the Glusterfs volume path. More info: https://examples.k8s.io/volumes/glusterfs/README.md#create-a-pod";
          type = types.str;
        };
        "readOnly" = mkOption {
          description = "readOnly here will force the Glusterfs volume to be mounted with read-only permissions. Defaults to false. More info: https://examples.k8s.io/volumes/glusterfs/README.md#create-a-pod";
          type = (types.nullOr types.bool);
        };
      };

      config = {
        "readOnly" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecVolumesHostPath" = {

      options = {
        "path" = mkOption {
          description = "path of the directory on the host. If the path is a symlink, it will follow the link to the real path. More info: https://kubernetes.io/docs/concepts/storage/volumes#hostpath";
          type = types.str;
        };
        "type" = mkOption {
          description = "type for HostPath Volume Defaults to \"\" More info: https://kubernetes.io/docs/concepts/storage/volumes#hostpath";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "type" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecVolumesImage" = {

      options = {
        "pullPolicy" = mkOption {
          description = "Policy for pulling OCI objects. Possible values are: Always: the kubelet always attempts to pull the reference. Container creation will fail If the pull fails. Never: the kubelet never pulls the reference and only uses a local image or artifact. Container creation will fail if the reference isn't present. IfNotPresent: the kubelet pulls if the reference isn't already present on disk. Container creation will fail if the reference isn't present and the pull fails. Defaults to Always if :latest tag is specified, or IfNotPresent otherwise.";
          type = (types.nullOr types.str);
        };
        "reference" = mkOption {
          description = "Required: Image or artifact reference to be used. Behaves in the same way as pod.spec.containers[*].image. Pull secrets will be assembled in the same way as for the container image by looking up node credentials, SA image pull secrets, and pod spec image pull secrets. More info: https://kubernetes.io/docs/concepts/containers/images This field is optional to allow higher level config management to default or override container images in workload controllers like Deployments and StatefulSets.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "pullPolicy" = mkOverride 1002 null;
        "reference" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecVolumesIscsi" = {

      options = {
        "chapAuthDiscovery" = mkOption {
          description = "chapAuthDiscovery defines whether support iSCSI Discovery CHAP authentication";
          type = (types.nullOr types.bool);
        };
        "chapAuthSession" = mkOption {
          description = "chapAuthSession defines whether support iSCSI Session CHAP authentication";
          type = (types.nullOr types.bool);
        };
        "fsType" = mkOption {
          description = "fsType is the filesystem type of the volume that you want to mount. Tip: Ensure that the filesystem type is supported by the host operating system. Examples: \"ext4\", \"xfs\", \"ntfs\". Implicitly inferred to be \"ext4\" if unspecified. More info: https://kubernetes.io/docs/concepts/storage/volumes#iscsi";
          type = (types.nullOr types.str);
        };
        "initiatorName" = mkOption {
          description = "initiatorName is the custom iSCSI Initiator Name. If initiatorName is specified with iscsiInterface simultaneously, new iSCSI interface <target portal>:<volume name> will be created for the connection.";
          type = (types.nullOr types.str);
        };
        "iqn" = mkOption {
          description = "iqn is the target iSCSI Qualified Name.";
          type = types.str;
        };
        "iscsiInterface" = mkOption {
          description = "iscsiInterface is the interface Name that uses an iSCSI transport. Defaults to 'default' (tcp).";
          type = (types.nullOr types.str);
        };
        "lun" = mkOption {
          description = "lun represents iSCSI Target Lun number.";
          type = types.int;
        };
        "portals" = mkOption {
          description = "portals is the iSCSI Target Portal List. The portal is either an IP or ip_addr:port if the port is other than default (typically TCP ports 860 and 3260).";
          type = (types.nullOr (types.listOf types.str));
        };
        "readOnly" = mkOption {
          description = "readOnly here will force the ReadOnly setting in VolumeMounts. Defaults to false.";
          type = (types.nullOr types.bool);
        };
        "secretRef" = mkOption {
          description = "secretRef is the CHAP Secret for iSCSI target and initiator authentication";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecVolumesIscsiSecretRef"));
        };
        "targetPortal" = mkOption {
          description = "targetPortal is iSCSI Target Portal. The Portal is either an IP or ip_addr:port if the port is other than default (typically TCP ports 860 and 3260).";
          type = types.str;
        };
      };

      config = {
        "chapAuthDiscovery" = mkOverride 1002 null;
        "chapAuthSession" = mkOverride 1002 null;
        "fsType" = mkOverride 1002 null;
        "initiatorName" = mkOverride 1002 null;
        "iscsiInterface" = mkOverride 1002 null;
        "portals" = mkOverride 1002 null;
        "readOnly" = mkOverride 1002 null;
        "secretRef" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecVolumesIscsiSecretRef" = {

      options = {
        "name" = mkOption {
          description = "Name of the referent. This field is effectively required, but due to backwards compatibility is allowed to be empty. Instances of this type with an empty value here are almost certainly wrong. More info: https://kubernetes.io/docs/concepts/overview/working-with-objects/names/#names";
          type = types.str;
        };
      };

      config = { };

    };
    "kaniop.rs.v1beta1.KanidmSpecVolumesNfs" = {

      options = {
        "path" = mkOption {
          description = "path that is exported by the NFS server. More info: https://kubernetes.io/docs/concepts/storage/volumes#nfs";
          type = types.str;
        };
        "readOnly" = mkOption {
          description = "readOnly here will force the NFS export to be mounted with read-only permissions. Defaults to false. More info: https://kubernetes.io/docs/concepts/storage/volumes#nfs";
          type = (types.nullOr types.bool);
        };
        "server" = mkOption {
          description = "server is the hostname or IP address of the NFS server. More info: https://kubernetes.io/docs/concepts/storage/volumes#nfs";
          type = types.str;
        };
      };

      config = {
        "readOnly" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecVolumesPersistentVolumeClaim" = {

      options = {
        "claimName" = mkOption {
          description = "claimName is the name of a PersistentVolumeClaim in the same namespace as the pod using this volume. More info: https://kubernetes.io/docs/concepts/storage/persistent-volumes#persistentvolumeclaims";
          type = types.str;
        };
        "readOnly" = mkOption {
          description = "readOnly Will force the ReadOnly setting in VolumeMounts. Default false.";
          type = (types.nullOr types.bool);
        };
      };

      config = {
        "readOnly" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecVolumesPhotonPersistentDisk" = {

      options = {
        "fsType" = mkOption {
          description = "fsType is the filesystem type to mount. Must be a filesystem type supported by the host operating system. Ex. \"ext4\", \"xfs\", \"ntfs\". Implicitly inferred to be \"ext4\" if unspecified.";
          type = (types.nullOr types.str);
        };
        "pdID" = mkOption {
          description = "pdID is the ID that identifies Photon Controller persistent disk";
          type = types.str;
        };
      };

      config = {
        "fsType" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecVolumesPortworxVolume" = {

      options = {
        "fsType" = mkOption {
          description = "fSType represents the filesystem type to mount Must be a filesystem type supported by the host operating system. Ex. \"ext4\", \"xfs\". Implicitly inferred to be \"ext4\" if unspecified.";
          type = (types.nullOr types.str);
        };
        "readOnly" = mkOption {
          description = "readOnly defaults to false (read/write). ReadOnly here will force the ReadOnly setting in VolumeMounts.";
          type = (types.nullOr types.bool);
        };
        "volumeID" = mkOption {
          description = "volumeID uniquely identifies a Portworx volume";
          type = types.str;
        };
      };

      config = {
        "fsType" = mkOverride 1002 null;
        "readOnly" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecVolumesProjected" = {

      options = {
        "defaultMode" = mkOption {
          description = "defaultMode are the mode bits used to set permissions on created files by default. Must be an octal value between 0000 and 0777 or a decimal value between 0 and 511. YAML accepts both octal and decimal values, JSON requires decimal values for mode bits. Directories within the path are not affected by this setting. This might be in conflict with other options that affect the file mode, like fsGroup, and the result can be other mode bits set.";
          type = (types.nullOr types.int);
        };
        "sources" = mkOption {
          description = "sources is the list of volume projections. Each entry in this list handles one source.";
          type = (
            types.nullOr (types.listOf (submoduleOf "kaniop.rs.v1beta1.KanidmSpecVolumesProjectedSources"))
          );
        };
      };

      config = {
        "defaultMode" = mkOverride 1002 null;
        "sources" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecVolumesProjectedSources" = {

      options = {
        "clusterTrustBundle" = mkOption {
          description = "ClusterTrustBundle allows a pod to access the `.spec.trustBundle` field of ClusterTrustBundle objects in an auto-updating file.\n\nAlpha, gated by the ClusterTrustBundleProjection feature gate.\n\nClusterTrustBundle objects can either be selected by name, or by the combination of signer name and a label selector.\n\nKubelet performs aggressive normalization of the PEM contents written into the pod filesystem.  Esoteric PEM features such as inter-block comments and block headers are stripped.  Certificates are deduplicated. The ordering of certificates within the file is arbitrary, and Kubelet may change the order over time.";
          type = (
            types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecVolumesProjectedSourcesClusterTrustBundle")
          );
        };
        "configMap" = mkOption {
          description = "configMap information about the configMap data to project";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecVolumesProjectedSourcesConfigMap"));
        };
        "downwardAPI" = mkOption {
          description = "downwardAPI information about the downwardAPI data to project";
          type = (
            types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecVolumesProjectedSourcesDownwardAPI")
          );
        };
        "secret" = mkOption {
          description = "secret information about the secret data to project";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecVolumesProjectedSourcesSecret"));
        };
        "serviceAccountToken" = mkOption {
          description = "serviceAccountToken is information about the serviceAccountToken data to project";
          type = (
            types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecVolumesProjectedSourcesServiceAccountToken")
          );
        };
      };

      config = {
        "clusterTrustBundle" = mkOverride 1002 null;
        "configMap" = mkOverride 1002 null;
        "downwardAPI" = mkOverride 1002 null;
        "secret" = mkOverride 1002 null;
        "serviceAccountToken" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecVolumesProjectedSourcesClusterTrustBundle" = {

      options = {
        "labelSelector" = mkOption {
          description = "Select all ClusterTrustBundles that match this label selector.  Only has effect if signerName is set.  Mutually-exclusive with name.  If unset, interpreted as \"match nothing\".  If set but empty, interpreted as \"match everything\".";
          type = (
            types.nullOr (
              submoduleOf "kaniop.rs.v1beta1.KanidmSpecVolumesProjectedSourcesClusterTrustBundleLabelSelector"
            )
          );
        };
        "name" = mkOption {
          description = "Select a single ClusterTrustBundle by object name.  Mutually-exclusive with signerName and labelSelector.";
          type = (types.nullOr types.str);
        };
        "optional" = mkOption {
          description = "If true, don't block pod startup if the referenced ClusterTrustBundle(s) aren't available.  If using name, then the named ClusterTrustBundle is allowed not to exist.  If using signerName, then the combination of signerName and labelSelector is allowed to match zero ClusterTrustBundles.";
          type = (types.nullOr types.bool);
        };
        "path" = mkOption {
          description = "Relative path from the volume root to write the bundle.";
          type = types.str;
        };
        "signerName" = mkOption {
          description = "Select all ClusterTrustBundles that match this signer name. Mutually-exclusive with name.  The contents of all selected ClusterTrustBundles will be unified and deduplicated.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "labelSelector" = mkOverride 1002 null;
        "name" = mkOverride 1002 null;
        "optional" = mkOverride 1002 null;
        "signerName" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecVolumesProjectedSourcesClusterTrustBundleLabelSelector" = {

      options = {
        "matchExpressions" = mkOption {
          description = "matchExpressions is a list of label selector requirements. The requirements are ANDed.";
          type = (
            types.nullOr (
              types.listOf (
                submoduleOf "kaniop.rs.v1beta1.KanidmSpecVolumesProjectedSourcesClusterTrustBundleLabelSelectorMatchExpressions"
              )
            )
          );
        };
        "matchLabels" = mkOption {
          description = "matchLabels is a map of {key,value} pairs. A single {key,value} in the matchLabels map is equivalent to an element of matchExpressions, whose key field is \"key\", the operator is \"In\", and the values array contains only \"value\". The requirements are ANDed.";
          type = (types.nullOr (types.attrsOf types.str));
        };
      };

      config = {
        "matchExpressions" = mkOverride 1002 null;
        "matchLabels" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecVolumesProjectedSourcesClusterTrustBundleLabelSelectorMatchExpressions" =
      {

        options = {
          "key" = mkOption {
            description = "key is the label key that the selector applies to.";
            type = types.str;
          };
          "operator" = mkOption {
            description = "operator represents a key's relationship to a set of values. Valid operators are In, NotIn, Exists and DoesNotExist.";
            type = types.str;
          };
          "values" = mkOption {
            description = "values is an array of string values. If the operator is In or NotIn, the values array must be non-empty. If the operator is Exists or DoesNotExist, the values array must be empty. This array is replaced during a strategic merge patch.";
            type = (types.nullOr (types.listOf types.str));
          };
        };

        config = {
          "values" = mkOverride 1002 null;
        };

      };
    "kaniop.rs.v1beta1.KanidmSpecVolumesProjectedSourcesConfigMap" = {

      options = {
        "items" = mkOption {
          description = "items if unspecified, each key-value pair in the Data field of the referenced ConfigMap will be projected into the volume as a file whose name is the key and content is the value. If specified, the listed keys will be projected into the specified paths, and unlisted keys will not be present. If a key is specified which is not present in the ConfigMap, the volume setup will error unless it is marked optional. Paths must be relative and may not contain the '..' path or start with '..'.";
          type = (
            types.nullOr (
              types.listOf (submoduleOf "kaniop.rs.v1beta1.KanidmSpecVolumesProjectedSourcesConfigMapItems")
            )
          );
        };
        "name" = mkOption {
          description = "Name of the referent. This field is effectively required, but due to backwards compatibility is allowed to be empty. Instances of this type with an empty value here are almost certainly wrong. More info: https://kubernetes.io/docs/concepts/overview/working-with-objects/names/#names";
          type = types.str;
        };
        "optional" = mkOption {
          description = "optional specify whether the ConfigMap or its keys must be defined";
          type = (types.nullOr types.bool);
        };
      };

      config = {
        "items" = mkOverride 1002 null;
        "optional" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecVolumesProjectedSourcesConfigMapItems" = {

      options = {
        "key" = mkOption {
          description = "key is the key to project.";
          type = types.str;
        };
        "mode" = mkOption {
          description = "mode is Optional: mode bits used to set permissions on this file. Must be an octal value between 0000 and 0777 or a decimal value between 0 and 511. YAML accepts both octal and decimal values, JSON requires decimal values for mode bits. If not specified, the volume defaultMode will be used. This might be in conflict with other options that affect the file mode, like fsGroup, and the result can be other mode bits set.";
          type = (types.nullOr types.int);
        };
        "path" = mkOption {
          description = "path is the relative path of the file to map the key to. May not be an absolute path. May not contain the path element '..'. May not start with the string '..'.";
          type = types.str;
        };
      };

      config = {
        "mode" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecVolumesProjectedSourcesDownwardAPI" = {

      options = {
        "items" = mkOption {
          description = "Items is a list of DownwardAPIVolume file";
          type = (
            types.nullOr (
              types.listOf (submoduleOf "kaniop.rs.v1beta1.KanidmSpecVolumesProjectedSourcesDownwardAPIItems")
            )
          );
        };
      };

      config = {
        "items" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecVolumesProjectedSourcesDownwardAPIItems" = {

      options = {
        "fieldRef" = mkOption {
          description = "Required: Selects a field of the pod: only annotations, labels, name, namespace and uid are supported.";
          type = (
            types.nullOr (
              submoduleOf "kaniop.rs.v1beta1.KanidmSpecVolumesProjectedSourcesDownwardAPIItemsFieldRef"
            )
          );
        };
        "mode" = mkOption {
          description = "Optional: mode bits used to set permissions on this file, must be an octal value between 0000 and 0777 or a decimal value between 0 and 511. YAML accepts both octal and decimal values, JSON requires decimal values for mode bits. If not specified, the volume defaultMode will be used. This might be in conflict with other options that affect the file mode, like fsGroup, and the result can be other mode bits set.";
          type = (types.nullOr types.int);
        };
        "path" = mkOption {
          description = "Required: Path is  the relative path name of the file to be created. Must not be absolute or contain the '..' path. Must be utf-8 encoded. The first item of the relative path must not start with '..'";
          type = types.str;
        };
        "resourceFieldRef" = mkOption {
          description = "Selects a resource of the container: only resources limits and requests (limits.cpu, limits.memory, requests.cpu and requests.memory) are currently supported.";
          type = (
            types.nullOr (
              submoduleOf "kaniop.rs.v1beta1.KanidmSpecVolumesProjectedSourcesDownwardAPIItemsResourceFieldRef"
            )
          );
        };
      };

      config = {
        "fieldRef" = mkOverride 1002 null;
        "mode" = mkOverride 1002 null;
        "resourceFieldRef" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecVolumesProjectedSourcesDownwardAPIItemsFieldRef" = {

      options = {
        "apiVersion" = mkOption {
          description = "Version of the schema the FieldPath is written in terms of, defaults to \"v1\".";
          type = (types.nullOr types.str);
        };
        "fieldPath" = mkOption {
          description = "Path of the field to select in the specified API version.";
          type = types.str;
        };
      };

      config = {
        "apiVersion" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecVolumesProjectedSourcesDownwardAPIItemsResourceFieldRef" = {

      options = {
        "containerName" = mkOption {
          description = "Container name: required for volumes, optional for env vars";
          type = (types.nullOr types.str);
        };
        "divisor" = mkOption {
          description = "Specifies the output format of the exposed resources, defaults to \"1\"";
          type = (types.nullOr (types.either types.int types.str));
        };
        "resource" = mkOption {
          description = "Required: resource to select";
          type = types.str;
        };
      };

      config = {
        "containerName" = mkOverride 1002 null;
        "divisor" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecVolumesProjectedSourcesSecret" = {

      options = {
        "items" = mkOption {
          description = "items if unspecified, each key-value pair in the Data field of the referenced Secret will be projected into the volume as a file whose name is the key and content is the value. If specified, the listed keys will be projected into the specified paths, and unlisted keys will not be present. If a key is specified which is not present in the Secret, the volume setup will error unless it is marked optional. Paths must be relative and may not contain the '..' path or start with '..'.";
          type = (
            types.nullOr (
              types.listOf (submoduleOf "kaniop.rs.v1beta1.KanidmSpecVolumesProjectedSourcesSecretItems")
            )
          );
        };
        "name" = mkOption {
          description = "Name of the referent. This field is effectively required, but due to backwards compatibility is allowed to be empty. Instances of this type with an empty value here are almost certainly wrong. More info: https://kubernetes.io/docs/concepts/overview/working-with-objects/names/#names";
          type = types.str;
        };
        "optional" = mkOption {
          description = "optional field specify whether the Secret or its key must be defined";
          type = (types.nullOr types.bool);
        };
      };

      config = {
        "items" = mkOverride 1002 null;
        "optional" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecVolumesProjectedSourcesSecretItems" = {

      options = {
        "key" = mkOption {
          description = "key is the key to project.";
          type = types.str;
        };
        "mode" = mkOption {
          description = "mode is Optional: mode bits used to set permissions on this file. Must be an octal value between 0000 and 0777 or a decimal value between 0 and 511. YAML accepts both octal and decimal values, JSON requires decimal values for mode bits. If not specified, the volume defaultMode will be used. This might be in conflict with other options that affect the file mode, like fsGroup, and the result can be other mode bits set.";
          type = (types.nullOr types.int);
        };
        "path" = mkOption {
          description = "path is the relative path of the file to map the key to. May not be an absolute path. May not contain the path element '..'. May not start with the string '..'.";
          type = types.str;
        };
      };

      config = {
        "mode" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecVolumesProjectedSourcesServiceAccountToken" = {

      options = {
        "audience" = mkOption {
          description = "audience is the intended audience of the token. A recipient of a token must identify itself with an identifier specified in the audience of the token, and otherwise should reject the token. The audience defaults to the identifier of the apiserver.";
          type = (types.nullOr types.str);
        };
        "expirationSeconds" = mkOption {
          description = "expirationSeconds is the requested duration of validity of the service account token. As the token approaches expiration, the kubelet volume plugin will proactively rotate the service account token. The kubelet will start trying to rotate the token if the token is older than 80 percent of its time to live or if the token is older than 24 hours.Defaults to 1 hour and must be at least 10 minutes.";
          type = (types.nullOr types.int);
        };
        "path" = mkOption {
          description = "path is the path relative to the mount point of the file to project the token into.";
          type = types.str;
        };
      };

      config = {
        "audience" = mkOverride 1002 null;
        "expirationSeconds" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecVolumesQuobyte" = {

      options = {
        "group" = mkOption {
          description = "group to map volume access to Default is no group";
          type = (types.nullOr types.str);
        };
        "readOnly" = mkOption {
          description = "readOnly here will force the Quobyte volume to be mounted with read-only permissions. Defaults to false.";
          type = (types.nullOr types.bool);
        };
        "registry" = mkOption {
          description = "registry represents a single or multiple Quobyte Registry services specified as a string as host:port pair (multiple entries are separated with commas) which acts as the central registry for volumes";
          type = types.str;
        };
        "tenant" = mkOption {
          description = "tenant owning the given Quobyte volume in the Backend Used with dynamically provisioned Quobyte volumes, value is set by the plugin";
          type = (types.nullOr types.str);
        };
        "user" = mkOption {
          description = "user to map volume access to Defaults to serivceaccount user";
          type = (types.nullOr types.str);
        };
        "volume" = mkOption {
          description = "volume is a string that references an already created Quobyte volume by name.";
          type = types.str;
        };
      };

      config = {
        "group" = mkOverride 1002 null;
        "readOnly" = mkOverride 1002 null;
        "tenant" = mkOverride 1002 null;
        "user" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecVolumesRbd" = {

      options = {
        "fsType" = mkOption {
          description = "fsType is the filesystem type of the volume that you want to mount. Tip: Ensure that the filesystem type is supported by the host operating system. Examples: \"ext4\", \"xfs\", \"ntfs\". Implicitly inferred to be \"ext4\" if unspecified. More info: https://kubernetes.io/docs/concepts/storage/volumes#rbd";
          type = (types.nullOr types.str);
        };
        "image" = mkOption {
          description = "image is the rados image name. More info: https://examples.k8s.io/volumes/rbd/README.md#how-to-use-it";
          type = types.str;
        };
        "keyring" = mkOption {
          description = "keyring is the path to key ring for RBDUser. Default is /etc/ceph/keyring. More info: https://examples.k8s.io/volumes/rbd/README.md#how-to-use-it";
          type = (types.nullOr types.str);
        };
        "monitors" = mkOption {
          description = "monitors is a collection of Ceph monitors. More info: https://examples.k8s.io/volumes/rbd/README.md#how-to-use-it";
          type = (types.listOf types.str);
        };
        "pool" = mkOption {
          description = "pool is the rados pool name. Default is rbd. More info: https://examples.k8s.io/volumes/rbd/README.md#how-to-use-it";
          type = (types.nullOr types.str);
        };
        "readOnly" = mkOption {
          description = "readOnly here will force the ReadOnly setting in VolumeMounts. Defaults to false. More info: https://examples.k8s.io/volumes/rbd/README.md#how-to-use-it";
          type = (types.nullOr types.bool);
        };
        "secretRef" = mkOption {
          description = "secretRef is name of the authentication secret for RBDUser. If provided overrides keyring. Default is nil. More info: https://examples.k8s.io/volumes/rbd/README.md#how-to-use-it";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecVolumesRbdSecretRef"));
        };
        "user" = mkOption {
          description = "user is the rados user name. Default is admin. More info: https://examples.k8s.io/volumes/rbd/README.md#how-to-use-it";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "fsType" = mkOverride 1002 null;
        "keyring" = mkOverride 1002 null;
        "pool" = mkOverride 1002 null;
        "readOnly" = mkOverride 1002 null;
        "secretRef" = mkOverride 1002 null;
        "user" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecVolumesRbdSecretRef" = {

      options = {
        "name" = mkOption {
          description = "Name of the referent. This field is effectively required, but due to backwards compatibility is allowed to be empty. Instances of this type with an empty value here are almost certainly wrong. More info: https://kubernetes.io/docs/concepts/overview/working-with-objects/names/#names";
          type = types.str;
        };
      };

      config = { };

    };
    "kaniop.rs.v1beta1.KanidmSpecVolumesScaleIO" = {

      options = {
        "fsType" = mkOption {
          description = "fsType is the filesystem type to mount. Must be a filesystem type supported by the host operating system. Ex. \"ext4\", \"xfs\", \"ntfs\". Default is \"xfs\".";
          type = (types.nullOr types.str);
        };
        "gateway" = mkOption {
          description = "gateway is the host address of the ScaleIO API Gateway.";
          type = types.str;
        };
        "protectionDomain" = mkOption {
          description = "protectionDomain is the name of the ScaleIO Protection Domain for the configured storage.";
          type = (types.nullOr types.str);
        };
        "readOnly" = mkOption {
          description = "readOnly Defaults to false (read/write). ReadOnly here will force the ReadOnly setting in VolumeMounts.";
          type = (types.nullOr types.bool);
        };
        "secretRef" = mkOption {
          description = "secretRef references to the secret for ScaleIO user and other sensitive information. If this is not provided, Login operation will fail.";
          type = (submoduleOf "kaniop.rs.v1beta1.KanidmSpecVolumesScaleIOSecretRef");
        };
        "sslEnabled" = mkOption {
          description = "sslEnabled Flag enable/disable SSL communication with Gateway, default false";
          type = (types.nullOr types.bool);
        };
        "storageMode" = mkOption {
          description = "storageMode indicates whether the storage for a volume should be ThickProvisioned or ThinProvisioned. Default is ThinProvisioned.";
          type = (types.nullOr types.str);
        };
        "storagePool" = mkOption {
          description = "storagePool is the ScaleIO Storage Pool associated with the protection domain.";
          type = (types.nullOr types.str);
        };
        "system" = mkOption {
          description = "system is the name of the storage system as configured in ScaleIO.";
          type = types.str;
        };
        "volumeName" = mkOption {
          description = "volumeName is the name of a volume already created in the ScaleIO system that is associated with this volume source.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "fsType" = mkOverride 1002 null;
        "protectionDomain" = mkOverride 1002 null;
        "readOnly" = mkOverride 1002 null;
        "sslEnabled" = mkOverride 1002 null;
        "storageMode" = mkOverride 1002 null;
        "storagePool" = mkOverride 1002 null;
        "volumeName" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecVolumesScaleIOSecretRef" = {

      options = {
        "name" = mkOption {
          description = "Name of the referent. This field is effectively required, but due to backwards compatibility is allowed to be empty. Instances of this type with an empty value here are almost certainly wrong. More info: https://kubernetes.io/docs/concepts/overview/working-with-objects/names/#names";
          type = types.str;
        };
      };

      config = { };

    };
    "kaniop.rs.v1beta1.KanidmSpecVolumesSecret" = {

      options = {
        "defaultMode" = mkOption {
          description = "defaultMode is Optional: mode bits used to set permissions on created files by default. Must be an octal value between 0000 and 0777 or a decimal value between 0 and 511. YAML accepts both octal and decimal values, JSON requires decimal values for mode bits. Defaults to 0644. Directories within the path are not affected by this setting. This might be in conflict with other options that affect the file mode, like fsGroup, and the result can be other mode bits set.";
          type = (types.nullOr types.int);
        };
        "items" = mkOption {
          description = "items If unspecified, each key-value pair in the Data field of the referenced Secret will be projected into the volume as a file whose name is the key and content is the value. If specified, the listed keys will be projected into the specified paths, and unlisted keys will not be present. If a key is specified which is not present in the Secret, the volume setup will error unless it is marked optional. Paths must be relative and may not contain the '..' path or start with '..'.";
          type = (types.nullOr (types.listOf (submoduleOf "kaniop.rs.v1beta1.KanidmSpecVolumesSecretItems")));
        };
        "optional" = mkOption {
          description = "optional field specify whether the Secret or its keys must be defined";
          type = (types.nullOr types.bool);
        };
        "secretName" = mkOption {
          description = "secretName is the name of the secret in the pod's namespace to use. More info: https://kubernetes.io/docs/concepts/storage/volumes#secret";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "defaultMode" = mkOverride 1002 null;
        "items" = mkOverride 1002 null;
        "optional" = mkOverride 1002 null;
        "secretName" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecVolumesSecretItems" = {

      options = {
        "key" = mkOption {
          description = "key is the key to project.";
          type = types.str;
        };
        "mode" = mkOption {
          description = "mode is Optional: mode bits used to set permissions on this file. Must be an octal value between 0000 and 0777 or a decimal value between 0 and 511. YAML accepts both octal and decimal values, JSON requires decimal values for mode bits. If not specified, the volume defaultMode will be used. This might be in conflict with other options that affect the file mode, like fsGroup, and the result can be other mode bits set.";
          type = (types.nullOr types.int);
        };
        "path" = mkOption {
          description = "path is the relative path of the file to map the key to. May not be an absolute path. May not contain the path element '..'. May not start with the string '..'.";
          type = types.str;
        };
      };

      config = {
        "mode" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecVolumesStorageos" = {

      options = {
        "fsType" = mkOption {
          description = "fsType is the filesystem type to mount. Must be a filesystem type supported by the host operating system. Ex. \"ext4\", \"xfs\", \"ntfs\". Implicitly inferred to be \"ext4\" if unspecified.";
          type = (types.nullOr types.str);
        };
        "readOnly" = mkOption {
          description = "readOnly defaults to false (read/write). ReadOnly here will force the ReadOnly setting in VolumeMounts.";
          type = (types.nullOr types.bool);
        };
        "secretRef" = mkOption {
          description = "secretRef specifies the secret to use for obtaining the StorageOS API credentials.  If not specified, default values will be attempted.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmSpecVolumesStorageosSecretRef"));
        };
        "volumeName" = mkOption {
          description = "volumeName is the human-readable name of the StorageOS volume.  Volume names are only unique within a namespace.";
          type = (types.nullOr types.str);
        };
        "volumeNamespace" = mkOption {
          description = "volumeNamespace specifies the scope of the volume within StorageOS.  If no namespace is specified then the Pod's namespace will be used.  This allows the Kubernetes name scoping to be mirrored within StorageOS for tighter integration. Set VolumeName to any name to override the default behaviour. Set to \"default\" if you are not using namespaces within StorageOS. Namespaces that do not pre-exist within StorageOS will be created.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "fsType" = mkOverride 1002 null;
        "readOnly" = mkOverride 1002 null;
        "secretRef" = mkOverride 1002 null;
        "volumeName" = mkOverride 1002 null;
        "volumeNamespace" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmSpecVolumesStorageosSecretRef" = {

      options = {
        "name" = mkOption {
          description = "Name of the referent. This field is effectively required, but due to backwards compatibility is allowed to be empty. Instances of this type with an empty value here are almost certainly wrong. More info: https://kubernetes.io/docs/concepts/overview/working-with-objects/names/#names";
          type = types.str;
        };
      };

      config = { };

    };
    "kaniop.rs.v1beta1.KanidmSpecVolumesVsphereVolume" = {

      options = {
        "fsType" = mkOption {
          description = "fsType is filesystem type to mount. Must be a filesystem type supported by the host operating system. Ex. \"ext4\", \"xfs\", \"ntfs\". Implicitly inferred to be \"ext4\" if unspecified.";
          type = (types.nullOr types.str);
        };
        "storagePolicyID" = mkOption {
          description = "storagePolicyID is the storage Policy Based Management (SPBM) profile ID associated with the StoragePolicyName.";
          type = (types.nullOr types.str);
        };
        "storagePolicyName" = mkOption {
          description = "storagePolicyName is the storage Policy Based Management (SPBM) profile name.";
          type = (types.nullOr types.str);
        };
        "volumePath" = mkOption {
          description = "volumePath is the path that identifies vSphere volume vmdk";
          type = types.str;
        };
      };

      config = {
        "fsType" = mkOverride 1002 null;
        "storagePolicyID" = mkOverride 1002 null;
        "storagePolicyName" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmStatus" = {

      options = {
        "availableReplicas" = mkOption {
          description = "Total number of available pods (ready for at least minReadySeconds) targeted by this Kanidm\ndeployment.";
          type = types.int;
        };
        "conditions" = mkOption {
          description = "";
          type = (types.nullOr (types.listOf (submoduleOf "kaniop.rs.v1beta1.KanidmStatusConditions")));
        };
        "domainAppearanceImage" = mkOption {
          description = "Status of the domain appearance image.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmStatusDomainAppearanceImage"));
        };
        "mailSender" = mkOption {
          description = "Status of the mail sender deployment.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmStatusMailSender"));
        };
        "replicaColumn" = mkOption {
          description = "Ready vs desired replicas.";
          type = types.str;
        };
        "replicaStatuses" = mkOption {
          description = "Status per replica in the Kanidm cluster.";
          type = (types.listOf (submoduleOf "kaniop.rs.v1beta1.KanidmStatusReplicaStatuses"));
        };
        "replicas" = mkOption {
          description = "Total number of non-terminated pods targeted by this Kanidm cluster.";
          type = types.int;
        };
        "secretName" = mkOption {
          description = "Admin users secret name.";
          type = (types.nullOr types.str);
        };
        "unavailableReplicas" = mkOption {
          description = "Total number of unavailable pods targeted by this Kanidm cluster.";
          type = types.int;
        };
        "updatedReplicas" = mkOption {
          description = "Total number of non-terminated pods targeted by this Kanidm cluster that have the\ndesired version spec.";
          type = types.int;
        };
        "version" = mkOption {
          description = "The current version of the Kanidm server.";
          type = (types.nullOr (submoduleOf "kaniop.rs.v1beta1.KanidmStatusVersion"));
        };
      };

      config = {
        "conditions" = mkOverride 1002 null;
        "domainAppearanceImage" = mkOverride 1002 null;
        "mailSender" = mkOverride 1002 null;
        "secretName" = mkOverride 1002 null;
        "version" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmStatusConditions" = {

      options = {
        "lastTransitionTime" = mkOption {
          description = "lastTransitionTime is the last time the condition transitioned from one status to another. This should be when the underlying condition changed.  If that is not known, then using the time when the API field changed is acceptable.";
          type = types.str;
        };
        "message" = mkOption {
          description = "message is a human readable message indicating details about the transition. This may be an empty string.";
          type = types.str;
        };
        "observedGeneration" = mkOption {
          description = "observedGeneration represents the .metadata.generation that the condition was set based upon. For instance, if .metadata.generation is currently 12, but the .status.conditions[x].observedGeneration is 9, the condition is out of date with respect to the current state of the instance.";
          type = (types.nullOr types.int);
        };
        "reason" = mkOption {
          description = "reason contains a programmatic identifier indicating the reason for the condition's last transition. Producers of specific condition types may define expected values and meanings for this field, and whether the values are considered a guaranteed API. The value should be a CamelCase string. This field may not be empty.";
          type = types.str;
        };
        "status" = mkOption {
          description = "status of the condition, one of True, False, Unknown.";
          type = types.str;
        };
        "type" = mkOption {
          description = "type of condition in CamelCase or in foo.example.com/CamelCase.";
          type = types.str;
        };
      };

      config = {
        "observedGeneration" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmStatusDomainAppearanceImage" = {

      options = {
        "contentHash" = mkOption {
          description = "Hash of the image content (SHA-256, for validation).";
          type = (types.nullOr types.str);
        };
        "contentLength" = mkOption {
          description = "Content-Length from the last fetch.";
          type = (types.nullOr (types.withMinimum 0.000000 types.int));
        };
        "etag" = mkOption {
          description = "ETag header from the last fetch (for change detection).";
          type = (types.nullOr types.str);
        };
        "lastModified" = mkOption {
          description = "Last-Modified header from the last fetch.";
          type = (types.nullOr types.str);
        };
        "url" = mkOption {
          description = "The URL from which the image was last fetched.";
          type = types.str;
        };
      };

      config = {
        "contentHash" = mkOverride 1002 null;
        "contentLength" = mkOverride 1002 null;
        "etag" = mkOverride 1002 null;
        "lastModified" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmStatusMailSender" = {

      options = {
        "configMapName" = mkOption {
          description = "Name of the ConfigMap containing mail sender configuration.\nFormat: `<kanidm-name>-mail-sender-config`";
          type = types.str;
        };
        "deploymentName" = mkOption {
          description = "Name of the Deployment running the mail sender.\nFormat: `<kanidm-name>-mail-sender`";
          type = types.str;
        };
        "message" = mkOption {
          description = "Human-readable diagnostic from the deployment controller, when available.";
          type = (types.nullOr types.str);
        };
        "ready" = mkOption {
          description = "Whether the mail sender deployment is ready.";
          type = types.bool;
        };
        "reason" = mkOption {
          description = "Machine-readable reason for the current deployment readiness state.";
          type = (types.nullOr types.str);
        };
        "serviceAccountName" = mkOption {
          description = "Name of the service account in Kanidm for mail sending.\nFormat: `<kanidm-name>-mail-sender`";
          type = types.str;
        };
        "tokenId" = mkOption {
          description = "The unique identifier for the API token in Kanidm, used for management operations.";
          type = (types.nullOr types.str);
        };
        "tokenSecretName" = mkOption {
          description = "Name of the Kubernetes secret containing the API token.\nFormat: `<kanidm-name>-mail-sender-token`";
          type = types.str;
        };
      };

      config = {
        "message" = mkOverride 1002 null;
        "reason" = mkOverride 1002 null;
        "tokenId" = mkOverride 1002 null;
      };

    };
    "kaniop.rs.v1beta1.KanidmStatusReplicaStatuses" = {

      options = {
        "podName" = mkOption {
          description = "Pod name: replica group StatefulSet name plus the pod index.";
          type = types.str;
        };
        "state" = mkOption {
          description = "The current state of the replica.";
          type = (
            types.enum [
              "ready"
              "pending"
              "certificateExpiring"
              "certificateHostInvalid"
            ]
          );
        };
        "statefulsetName" = mkOption {
          description = "StatefulSet name: Kanidm name plus the replica group name.";
          type = types.str;
        };
      };

      config = { };

    };
    "kaniop.rs.v1beta1.KanidmStatusVersion" = {

      options = {
        "compatibilityResult" = mkOption {
          description = "";
          type = (
            types.nullOr (
              types.enum [
                "compatible"
                "incompatible"
                "not_checked"
              ]
            )
          );
        };
        "imageTag" = mkOption {
          description = "";
          type = types.str;
        };
        "upgradeCheckResult" = mkOption {
          description = "";
          type = (
            types.enum [
              "passed"
              "failed"
              "skipped"
            ]
          );
        };
      };

      config = {
        "compatibilityResult" = mkOverride 1002 null;
      };

    };

  };
in
{
  # all resource versions
  options = {
    resources = {
      "kaniop.rs"."v1alpha1"."KanidmBackup" = mkOption {
        description = "Auto-generated derived type for KanidmBackupSpec via `CustomResource`";
        type = (
          types.attrsOf (
            submoduleForDefinition "kaniop.rs.v1alpha1.KanidmBackup" "kanidmbackups" "KanidmBackup" "kaniop.rs"
              "v1alpha1"
          )
        );
        default = { };
      };
      "kaniop.rs"."v1alpha1"."KanidmBackupRepository" = mkOption {
        description = "Auto-generated derived type for KanidmBackupRepositorySpec via `CustomResource`";
        type = (
          types.attrsOf (
            submoduleForDefinition "kaniop.rs.v1alpha1.KanidmBackupRepository" "kanidmbackuprepositories"
              "KanidmBackupRepository"
              "kaniop.rs"
              "v1alpha1"
          )
        );
        default = { };
      };
      "kaniop.rs"."v1alpha1"."KanidmBackupSchedule" = mkOption {
        description = "Auto-generated derived type for KanidmBackupScheduleSpec via `CustomResource`";
        type = (
          types.attrsOf (
            submoduleForDefinition "kaniop.rs.v1alpha1.KanidmBackupSchedule" "kanidmbackupschedules"
              "KanidmBackupSchedule"
              "kaniop.rs"
              "v1alpha1"
          )
        );
        default = { };
      };
      "kaniop.rs"."v1beta1"."Kanidm" = mkOption {
        description = "The `Kanidm` custom resource definition (CRD) defines a desired [Kanidm](https://kanidm.com)\n    setup to run in a Kubernetes cluster. It allows to specify many options such as the number of replicas,\n    persistent storage, and many more.\n\n    For each `Kanidm` resource, the Operator deploys one or several `StatefulSet` objects in the same namespace. The number of StatefulSets is equal to the number of replicas.";
        type = (
          types.attrsOf (
            submoduleForDefinition "kaniop.rs.v1beta1.Kanidm" "kanidms" "Kanidm" "kaniop.rs" "v1beta1"
          )
        );
        default = { };
      };
      "kaniop.rs"."v1beta1"."KanidmGroup" = mkOption {
        description = "The Kanidm group custom resource definition (CRD) defines a group in Kanidm.";
        type = (
          types.attrsOf (
            submoduleForDefinition "kaniop.rs.v1beta1.KanidmGroup" "kanidmgroups" "KanidmGroup" "kaniop.rs"
              "v1beta1"
          )
        );
        default = { };
      };
      "kaniop.rs"."v1beta1"."KanidmOAuth2Client" = mkOption {
        description = "The Kanidm OAuth2 client custom resource definition (CRD) defines an OAuth2 client\n    integration in Kanidm.";
        type = (
          types.attrsOf (
            submoduleForDefinition "kaniop.rs.v1beta1.KanidmOAuth2Client" "kanidmoauth2clients"
              "KanidmOAuth2Client"
              "kaniop.rs"
              "v1beta1"
          )
        );
        default = { };
      };
      "kaniop.rs"."v1beta1"."KanidmPersonAccount" = mkOption {
        description = "The Kanidm person account custom resource definition (CRD) defines a person account in Kanidm.";
        type = (
          types.attrsOf (
            submoduleForDefinition "kaniop.rs.v1beta1.KanidmPersonAccount" "kanidmpersonaccounts"
              "KanidmPersonAccount"
              "kaniop.rs"
              "v1beta1"
          )
        );
        default = { };
      };
      "kaniop.rs"."v1beta1"."KanidmRadiusServer" = mkOption {
        description = "Auto-generated derived type for KanidmRadiusServerSpec via `CustomResource`";
        type = (
          types.attrsOf (
            submoduleForDefinition "kaniop.rs.v1beta1.KanidmRadiusServer" "kanidmradiusservers"
              "KanidmRadiusServer"
              "kaniop.rs"
              "v1beta1"
          )
        );
        default = { };
      };
      "kaniop.rs"."v1beta1"."KanidmRestore" = mkOption {
        description = "Auto-generated derived type for KanidmRestoreSpec via `CustomResource`";
        type = (
          types.attrsOf (
            submoduleForDefinition "kaniop.rs.v1beta1.KanidmRestore" "kanidmrestores" "KanidmRestore"
              "kaniop.rs"
              "v1beta1"
          )
        );
        default = { };
      };
      "kaniop.rs"."v1beta1"."KanidmServiceAccount" = mkOption {
        description = "The Kanidm service account custom resource definition (CRD) defines a service account in Kanidm.";
        type = (
          types.attrsOf (
            submoduleForDefinition "kaniop.rs.v1beta1.KanidmServiceAccount" "kanidmserviceaccounts"
              "KanidmServiceAccount"
              "kaniop.rs"
              "v1beta1"
          )
        );
        default = { };
      };

    }
    // {
      "kanidms" = mkOption {
        description = "The `Kanidm` custom resource definition (CRD) defines a desired [Kanidm](https://kanidm.com)\n    setup to run in a Kubernetes cluster. It allows to specify many options such as the number of replicas,\n    persistent storage, and many more.\n\n    For each `Kanidm` resource, the Operator deploys one or several `StatefulSet` objects in the same namespace. The number of StatefulSets is equal to the number of replicas.";
        type = (
          types.attrsOf (
            submoduleForDefinition "kaniop.rs.v1beta1.Kanidm" "kanidms" "Kanidm" "kaniop.rs" "v1beta1"
          )
        );
        default = { };
      };
      "kanidmBackups" = mkOption {
        description = "Auto-generated derived type for KanidmBackupSpec via `CustomResource`";
        type = (
          types.attrsOf (
            submoduleForDefinition "kaniop.rs.v1alpha1.KanidmBackup" "kanidmbackups" "KanidmBackup" "kaniop.rs"
              "v1alpha1"
          )
        );
        default = { };
      };
      "kanidmBackupRepositories" = mkOption {
        description = "Auto-generated derived type for KanidmBackupRepositorySpec via `CustomResource`";
        type = (
          types.attrsOf (
            submoduleForDefinition "kaniop.rs.v1alpha1.KanidmBackupRepository" "kanidmbackuprepositories"
              "KanidmBackupRepository"
              "kaniop.rs"
              "v1alpha1"
          )
        );
        default = { };
      };
      "kanidmBackupSchedules" = mkOption {
        description = "Auto-generated derived type for KanidmBackupScheduleSpec via `CustomResource`";
        type = (
          types.attrsOf (
            submoduleForDefinition "kaniop.rs.v1alpha1.KanidmBackupSchedule" "kanidmbackupschedules"
              "KanidmBackupSchedule"
              "kaniop.rs"
              "v1alpha1"
          )
        );
        default = { };
      };
      "kanidmGroups" = mkOption {
        description = "The Kanidm group custom resource definition (CRD) defines a group in Kanidm.";
        type = (
          types.attrsOf (
            submoduleForDefinition "kaniop.rs.v1beta1.KanidmGroup" "kanidmgroups" "KanidmGroup" "kaniop.rs"
              "v1beta1"
          )
        );
        default = { };
      };
      "kanidmOAuth2Clients" = mkOption {
        description = "The Kanidm OAuth2 client custom resource definition (CRD) defines an OAuth2 client\n    integration in Kanidm.";
        type = (
          types.attrsOf (
            submoduleForDefinition "kaniop.rs.v1beta1.KanidmOAuth2Client" "kanidmoauth2clients"
              "KanidmOAuth2Client"
              "kaniop.rs"
              "v1beta1"
          )
        );
        default = { };
      };
      "kanidmPersonAccounts" = mkOption {
        description = "The Kanidm person account custom resource definition (CRD) defines a person account in Kanidm.";
        type = (
          types.attrsOf (
            submoduleForDefinition "kaniop.rs.v1beta1.KanidmPersonAccount" "kanidmpersonaccounts"
              "KanidmPersonAccount"
              "kaniop.rs"
              "v1beta1"
          )
        );
        default = { };
      };
      "kanidmRadiusServers" = mkOption {
        description = "Auto-generated derived type for KanidmRadiusServerSpec via `CustomResource`";
        type = (
          types.attrsOf (
            submoduleForDefinition "kaniop.rs.v1beta1.KanidmRadiusServer" "kanidmradiusservers"
              "KanidmRadiusServer"
              "kaniop.rs"
              "v1beta1"
          )
        );
        default = { };
      };
      "kanidmRestores" = mkOption {
        description = "Auto-generated derived type for KanidmRestoreSpec via `CustomResource`";
        type = (
          types.attrsOf (
            submoduleForDefinition "kaniop.rs.v1beta1.KanidmRestore" "kanidmrestores" "KanidmRestore"
              "kaniop.rs"
              "v1beta1"
          )
        );
        default = { };
      };
      "kanidmServiceAccounts" = mkOption {
        description = "The Kanidm service account custom resource definition (CRD) defines a service account in Kanidm.";
        type = (
          types.attrsOf (
            submoduleForDefinition "kaniop.rs.v1beta1.KanidmServiceAccount" "kanidmserviceaccounts"
              "KanidmServiceAccount"
              "kaniop.rs"
              "v1beta1"
          )
        );
        default = { };
      };

    };
  };

  config = {
    # expose resource definitions
    inherit definitions;

    # register resource types
    types = [
      {
        name = "kanidmbackups";
        group = "kaniop.rs";
        version = "v1alpha1";
        kind = "KanidmBackup";
        attrName = "kanidmBackups";
      }
      {
        name = "kanidmbackuprepositories";
        group = "kaniop.rs";
        version = "v1alpha1";
        kind = "KanidmBackupRepository";
        attrName = "kanidmBackupRepositories";
      }
      {
        name = "kanidmbackupschedules";
        group = "kaniop.rs";
        version = "v1alpha1";
        kind = "KanidmBackupSchedule";
        attrName = "kanidmBackupSchedules";
      }
      {
        name = "kanidms";
        group = "kaniop.rs";
        version = "v1beta1";
        kind = "Kanidm";
        attrName = "kanidms";
      }
      {
        name = "kanidmgroups";
        group = "kaniop.rs";
        version = "v1beta1";
        kind = "KanidmGroup";
        attrName = "kanidmGroups";
      }
      {
        name = "kanidmoauth2clients";
        group = "kaniop.rs";
        version = "v1beta1";
        kind = "KanidmOAuth2Client";
        attrName = "kanidmOAuth2Clients";
      }
      {
        name = "kanidmpersonaccounts";
        group = "kaniop.rs";
        version = "v1beta1";
        kind = "KanidmPersonAccount";
        attrName = "kanidmPersonAccounts";
      }
      {
        name = "kanidmradiusservers";
        group = "kaniop.rs";
        version = "v1beta1";
        kind = "KanidmRadiusServer";
        attrName = "kanidmRadiusServers";
      }
      {
        name = "kanidmrestores";
        group = "kaniop.rs";
        version = "v1beta1";
        kind = "KanidmRestore";
        attrName = "kanidmRestores";
      }
      {
        name = "kanidmserviceaccounts";
        group = "kaniop.rs";
        version = "v1beta1";
        kind = "KanidmServiceAccount";
        attrName = "kanidmServiceAccounts";
      }
    ];

    resources = {
      "kaniop.rs"."v1beta1"."Kanidm" = mkAliasDefinitions options.resources."kanidms";
      "kaniop.rs"."v1alpha1"."KanidmBackup" = mkAliasDefinitions options.resources."kanidmBackups";
      "kaniop.rs"."v1alpha1"."KanidmBackupRepository" =
        mkAliasDefinitions
          options.resources."kanidmBackupRepositories";
      "kaniop.rs"."v1alpha1"."KanidmBackupSchedule" =
        mkAliasDefinitions
          options.resources."kanidmBackupSchedules";
      "kaniop.rs"."v1beta1"."KanidmGroup" = mkAliasDefinitions options.resources."kanidmGroups";
      "kaniop.rs"."v1beta1"."KanidmOAuth2Client" =
        mkAliasDefinitions
          options.resources."kanidmOAuth2Clients";
      "kaniop.rs"."v1beta1"."KanidmPersonAccount" =
        mkAliasDefinitions
          options.resources."kanidmPersonAccounts";
      "kaniop.rs"."v1beta1"."KanidmRadiusServer" =
        mkAliasDefinitions
          options.resources."kanidmRadiusServers";
      "kaniop.rs"."v1beta1"."KanidmRestore" = mkAliasDefinitions options.resources."kanidmRestores";
      "kaniop.rs"."v1beta1"."KanidmServiceAccount" =
        mkAliasDefinitions
          options.resources."kanidmServiceAccounts";

    };

    # make all namespaced resources default to the
    # application's namespace
    defaults = [
      {
        group = "kaniop.rs";
        version = "v1alpha1";
        kind = "KanidmBackup";
        default.metadata.namespace = lib.mkDefault config.namespace;
      }
      {
        group = "kaniop.rs";
        version = "v1alpha1";
        kind = "KanidmBackupRepository";
        default.metadata.namespace = lib.mkDefault config.namespace;
      }
      {
        group = "kaniop.rs";
        version = "v1alpha1";
        kind = "KanidmBackupSchedule";
        default.metadata.namespace = lib.mkDefault config.namespace;
      }
      {
        group = "kaniop.rs";
        version = "v1beta1";
        kind = "Kanidm";
        default.metadata.namespace = lib.mkDefault config.namespace;
      }
      {
        group = "kaniop.rs";
        version = "v1beta1";
        kind = "KanidmGroup";
        default.metadata.namespace = lib.mkDefault config.namespace;
      }
      {
        group = "kaniop.rs";
        version = "v1beta1";
        kind = "KanidmOAuth2Client";
        default.metadata.namespace = lib.mkDefault config.namespace;
      }
      {
        group = "kaniop.rs";
        version = "v1beta1";
        kind = "KanidmPersonAccount";
        default.metadata.namespace = lib.mkDefault config.namespace;
      }
      {
        group = "kaniop.rs";
        version = "v1beta1";
        kind = "KanidmRadiusServer";
        default.metadata.namespace = lib.mkDefault config.namespace;
      }
      {
        group = "kaniop.rs";
        version = "v1beta1";
        kind = "KanidmRestore";
        default.metadata.namespace = lib.mkDefault config.namespace;
      }
      {
        group = "kaniop.rs";
        version = "v1beta1";
        kind = "KanidmServiceAccount";
        default.metadata.namespace = lib.mkDefault config.namespace;
      }
    ];
  };
}
