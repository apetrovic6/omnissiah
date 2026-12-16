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
    "longhorn.io.v1beta2.BackingImage" = {

      options = {
        "apiVersion" = mkOption {
          description = "APIVersion defines the versioned schema of this representation of an object.\nServers should convert recognized schemas to the latest internal value, and\nmay reject unrecognized values.\nMore info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#resources";
          type = (types.nullOr types.str);
        };
        "kind" = mkOption {
          description = "Kind is a string value representing the REST resource this object represents.\nServers may infer this from the endpoint the client submits requests to.\nCannot be updated.\nIn CamelCase.\nMore info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#types-kinds";
          type = (types.nullOr types.str);
        };
        "metadata" = mkOption {
          description = "Standard object's metadata. More info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#metadata";
          type = (types.nullOr (globalSubmoduleOf "io.k8s.apimachinery.pkg.apis.meta.v1.ObjectMeta"));
        };
        "spec" = mkOption {
          description = "BackingImageSpec defines the desired state of the Longhorn backing image";
          type = (types.nullOr (submoduleOf "longhorn.io.v1beta2.BackingImageSpec"));
        };
        "status" = mkOption {
          description = "BackingImageStatus defines the observed state of the Longhorn backing image status";
          type = (types.nullOr (submoduleOf "longhorn.io.v1beta2.BackingImageStatus"));
        };
      };

      config = {
        "apiVersion" = mkOverride 1002 null;
        "kind" = mkOverride 1002 null;
        "metadata" = mkOverride 1002 null;
        "spec" = mkOverride 1002 null;
        "status" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.BackingImageDataSource" = {

      options = {
        "apiVersion" = mkOption {
          description = "APIVersion defines the versioned schema of this representation of an object.\nServers should convert recognized schemas to the latest internal value, and\nmay reject unrecognized values.\nMore info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#resources";
          type = (types.nullOr types.str);
        };
        "kind" = mkOption {
          description = "Kind is a string value representing the REST resource this object represents.\nServers may infer this from the endpoint the client submits requests to.\nCannot be updated.\nIn CamelCase.\nMore info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#types-kinds";
          type = (types.nullOr types.str);
        };
        "metadata" = mkOption {
          description = "Standard object's metadata. More info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#metadata";
          type = (types.nullOr (globalSubmoduleOf "io.k8s.apimachinery.pkg.apis.meta.v1.ObjectMeta"));
        };
        "spec" = mkOption {
          description = "BackingImageDataSourceSpec defines the desired state of the Longhorn backing image data source";
          type = (types.nullOr (submoduleOf "longhorn.io.v1beta2.BackingImageDataSourceSpec"));
        };
        "status" = mkOption {
          description = "BackingImageDataSourceStatus defines the observed state of the Longhorn backing image data source";
          type = (types.nullOr (submoduleOf "longhorn.io.v1beta2.BackingImageDataSourceStatus"));
        };
      };

      config = {
        "apiVersion" = mkOverride 1002 null;
        "kind" = mkOverride 1002 null;
        "metadata" = mkOverride 1002 null;
        "spec" = mkOverride 1002 null;
        "status" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.BackingImageDataSourceSpec" = {

      options = {
        "checksum" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "diskPath" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "diskUUID" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "fileTransferred" = mkOption {
          description = "";
          type = (types.nullOr types.bool);
        };
        "nodeID" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "parameters" = mkOption {
          description = "";
          type = (types.nullOr (types.attrsOf types.str));
        };
        "sourceType" = mkOption {
          description = "";
          type = (
            types.nullOr (
              types.enum [
                "download"
                "upload"
                "export-from-volume"
                "restore"
                "clone"
              ]
            )
          );
        };
        "uuid" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "checksum" = mkOverride 1002 null;
        "diskPath" = mkOverride 1002 null;
        "diskUUID" = mkOverride 1002 null;
        "fileTransferred" = mkOverride 1002 null;
        "nodeID" = mkOverride 1002 null;
        "parameters" = mkOverride 1002 null;
        "sourceType" = mkOverride 1002 null;
        "uuid" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.BackingImageDataSourceStatus" = {

      options = {
        "checksum" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "currentState" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "ip" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "message" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "ownerID" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "progress" = mkOption {
          description = "";
          type = (types.nullOr types.int);
        };
        "runningParameters" = mkOption {
          description = "";
          type = (types.nullOr (types.attrsOf types.str));
        };
        "size" = mkOption {
          description = "";
          type = (types.nullOr types.int);
        };
        "storageIP" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "checksum" = mkOverride 1002 null;
        "currentState" = mkOverride 1002 null;
        "ip" = mkOverride 1002 null;
        "message" = mkOverride 1002 null;
        "ownerID" = mkOverride 1002 null;
        "progress" = mkOverride 1002 null;
        "runningParameters" = mkOverride 1002 null;
        "size" = mkOverride 1002 null;
        "storageIP" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.BackingImageManager" = {

      options = {
        "apiVersion" = mkOption {
          description = "APIVersion defines the versioned schema of this representation of an object.\nServers should convert recognized schemas to the latest internal value, and\nmay reject unrecognized values.\nMore info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#resources";
          type = (types.nullOr types.str);
        };
        "kind" = mkOption {
          description = "Kind is a string value representing the REST resource this object represents.\nServers may infer this from the endpoint the client submits requests to.\nCannot be updated.\nIn CamelCase.\nMore info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#types-kinds";
          type = (types.nullOr types.str);
        };
        "metadata" = mkOption {
          description = "Standard object's metadata. More info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#metadata";
          type = (types.nullOr (globalSubmoduleOf "io.k8s.apimachinery.pkg.apis.meta.v1.ObjectMeta"));
        };
        "spec" = mkOption {
          description = "BackingImageManagerSpec defines the desired state of the Longhorn backing image manager";
          type = (types.nullOr (submoduleOf "longhorn.io.v1beta2.BackingImageManagerSpec"));
        };
        "status" = mkOption {
          description = "BackingImageManagerStatus defines the observed state of the Longhorn backing image manager";
          type = (types.nullOr (submoduleOf "longhorn.io.v1beta2.BackingImageManagerStatus"));
        };
      };

      config = {
        "apiVersion" = mkOverride 1002 null;
        "kind" = mkOverride 1002 null;
        "metadata" = mkOverride 1002 null;
        "spec" = mkOverride 1002 null;
        "status" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.BackingImageManagerSpec" = {

      options = {
        "backingImages" = mkOption {
          description = "";
          type = (types.nullOr (types.attrsOf types.str));
        };
        "diskPath" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "diskUUID" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "image" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "nodeID" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "backingImages" = mkOverride 1002 null;
        "diskPath" = mkOverride 1002 null;
        "diskUUID" = mkOverride 1002 null;
        "image" = mkOverride 1002 null;
        "nodeID" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.BackingImageManagerStatus" = {

      options = {
        "apiMinVersion" = mkOption {
          description = "";
          type = (types.nullOr types.int);
        };
        "apiVersion" = mkOption {
          description = "";
          type = (types.nullOr types.int);
        };
        "backingImageFileMap" = mkOption {
          description = "";
          type = (types.nullOr (types.attrsOf types.attrs));
        };
        "currentState" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "ip" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "ownerID" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "storageIP" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "apiMinVersion" = mkOverride 1002 null;
        "apiVersion" = mkOverride 1002 null;
        "backingImageFileMap" = mkOverride 1002 null;
        "currentState" = mkOverride 1002 null;
        "ip" = mkOverride 1002 null;
        "ownerID" = mkOverride 1002 null;
        "storageIP" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.BackingImageSpec" = {

      options = {
        "checksum" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "dataEngine" = mkOption {
          description = "";
          type = (
            types.nullOr (
              types.enum [
                "v1"
                "v2"
              ]
            )
          );
        };
        "diskFileSpecMap" = mkOption {
          description = "";
          type = (types.nullOr (types.attrsOf types.attrs));
        };
        "diskSelector" = mkOption {
          description = "";
          type = (types.nullOr (types.listOf types.str));
        };
        "disks" = mkOption {
          description = "Deprecated. We are now using DiskFileSpecMap to assign different spec to the file on different disks.";
          type = (types.nullOr (types.attrsOf types.str));
        };
        "minNumberOfCopies" = mkOption {
          description = "";
          type = (types.nullOr types.int);
        };
        "nodeSelector" = mkOption {
          description = "";
          type = (types.nullOr (types.listOf types.str));
        };
        "secret" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "secretNamespace" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "sourceParameters" = mkOption {
          description = "";
          type = (types.nullOr (types.attrsOf types.str));
        };
        "sourceType" = mkOption {
          description = "";
          type = (
            types.nullOr (
              types.enum [
                "download"
                "upload"
                "export-from-volume"
                "restore"
                "clone"
              ]
            )
          );
        };
      };

      config = {
        "checksum" = mkOverride 1002 null;
        "dataEngine" = mkOverride 1002 null;
        "diskFileSpecMap" = mkOverride 1002 null;
        "diskSelector" = mkOverride 1002 null;
        "disks" = mkOverride 1002 null;
        "minNumberOfCopies" = mkOverride 1002 null;
        "nodeSelector" = mkOverride 1002 null;
        "secret" = mkOverride 1002 null;
        "secretNamespace" = mkOverride 1002 null;
        "sourceParameters" = mkOverride 1002 null;
        "sourceType" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.BackingImageStatus" = {

      options = {
        "checksum" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "diskFileStatusMap" = mkOption {
          description = "";
          type = (types.nullOr (types.attrsOf types.attrs));
        };
        "diskLastRefAtMap" = mkOption {
          description = "";
          type = (types.nullOr (types.attrsOf types.str));
        };
        "ownerID" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "realSize" = mkOption {
          description = "Real size of image in bytes, which may be smaller than the size when the file is a sparse file. Will be zero until known (e.g. while a backing image is uploading)";
          type = (types.nullOr types.int);
        };
        "size" = mkOption {
          description = "";
          type = (types.nullOr types.int);
        };
        "uuid" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "v2FirstCopyDisk" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "v2FirstCopyStatus" = mkOption {
          description = "It is pending -> in-progress -> ready/failed";
          type = (types.nullOr types.str);
        };
        "virtualSize" = mkOption {
          description = "Virtual size of image in bytes, which may be larger than physical size. Will be zero until known (e.g. while a backing image is uploading)";
          type = (types.nullOr types.int);
        };
      };

      config = {
        "checksum" = mkOverride 1002 null;
        "diskFileStatusMap" = mkOverride 1002 null;
        "diskLastRefAtMap" = mkOverride 1002 null;
        "ownerID" = mkOverride 1002 null;
        "realSize" = mkOverride 1002 null;
        "size" = mkOverride 1002 null;
        "uuid" = mkOverride 1002 null;
        "v2FirstCopyDisk" = mkOverride 1002 null;
        "v2FirstCopyStatus" = mkOverride 1002 null;
        "virtualSize" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.Backup" = {

      options = {
        "apiVersion" = mkOption {
          description = "APIVersion defines the versioned schema of this representation of an object.\nServers should convert recognized schemas to the latest internal value, and\nmay reject unrecognized values.\nMore info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#resources";
          type = (types.nullOr types.str);
        };
        "kind" = mkOption {
          description = "Kind is a string value representing the REST resource this object represents.\nServers may infer this from the endpoint the client submits requests to.\nCannot be updated.\nIn CamelCase.\nMore info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#types-kinds";
          type = (types.nullOr types.str);
        };
        "metadata" = mkOption {
          description = "Standard object's metadata. More info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#metadata";
          type = (types.nullOr (globalSubmoduleOf "io.k8s.apimachinery.pkg.apis.meta.v1.ObjectMeta"));
        };
        "spec" = mkOption {
          description = "BackupSpec defines the desired state of the Longhorn backup";
          type = (types.nullOr (submoduleOf "longhorn.io.v1beta2.BackupSpec"));
        };
        "status" = mkOption {
          description = "BackupStatus defines the observed state of the Longhorn backup";
          type = (types.nullOr (submoduleOf "longhorn.io.v1beta2.BackupStatus"));
        };
      };

      config = {
        "apiVersion" = mkOverride 1002 null;
        "kind" = mkOverride 1002 null;
        "metadata" = mkOverride 1002 null;
        "spec" = mkOverride 1002 null;
        "status" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.BackupBackingImage" = {

      options = {
        "apiVersion" = mkOption {
          description = "APIVersion defines the versioned schema of this representation of an object.\nServers should convert recognized schemas to the latest internal value, and\nmay reject unrecognized values.\nMore info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#resources";
          type = (types.nullOr types.str);
        };
        "kind" = mkOption {
          description = "Kind is a string value representing the REST resource this object represents.\nServers may infer this from the endpoint the client submits requests to.\nCannot be updated.\nIn CamelCase.\nMore info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#types-kinds";
          type = (types.nullOr types.str);
        };
        "metadata" = mkOption {
          description = "Standard object's metadata. More info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#metadata";
          type = (types.nullOr (globalSubmoduleOf "io.k8s.apimachinery.pkg.apis.meta.v1.ObjectMeta"));
        };
        "spec" = mkOption {
          description = "BackupBackingImageSpec defines the desired state of the Longhorn backing image backup";
          type = (types.nullOr (submoduleOf "longhorn.io.v1beta2.BackupBackingImageSpec"));
        };
        "status" = mkOption {
          description = "BackupBackingImageStatus defines the observed state of the Longhorn backing image backup";
          type = (types.nullOr (submoduleOf "longhorn.io.v1beta2.BackupBackingImageStatus"));
        };
      };

      config = {
        "apiVersion" = mkOverride 1002 null;
        "kind" = mkOverride 1002 null;
        "metadata" = mkOverride 1002 null;
        "spec" = mkOverride 1002 null;
        "status" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.BackupBackingImageSpec" = {

      options = {
        "backingImage" = mkOption {
          description = "The backing image name.";
          type = types.str;
        };
        "backupTargetName" = mkOption {
          description = "The backup target name.";
          type = (types.nullOr types.str);
        };
        "labels" = mkOption {
          description = "The labels of backing image backup.";
          type = (types.nullOr (types.attrsOf types.str));
        };
        "syncRequestedAt" = mkOption {
          description = "The time to request run sync the remote backing image backup.";
          type = (types.nullOr types.str);
        };
        "userCreated" = mkOption {
          description = "Is this CR created by user through API or UI.";
          type = types.bool;
        };
      };

      config = {
        "backupTargetName" = mkOverride 1002 null;
        "labels" = mkOverride 1002 null;
        "syncRequestedAt" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.BackupBackingImageStatus" = {

      options = {
        "backingImage" = mkOption {
          description = "The backing image name.";
          type = (types.nullOr types.str);
        };
        "backupCreatedAt" = mkOption {
          description = "The backing image backup upload finished time.";
          type = (types.nullOr types.str);
        };
        "checksum" = mkOption {
          description = "The checksum of the backing image.";
          type = (types.nullOr types.str);
        };
        "compressionMethod" = mkOption {
          description = "Compression method";
          type = (types.nullOr types.str);
        };
        "error" = mkOption {
          description = "The error message when taking the backing image backup.";
          type = (types.nullOr types.str);
        };
        "labels" = mkOption {
          description = "The labels of backing image backup.";
          type = (types.nullOr (types.attrsOf types.str));
        };
        "lastSyncedAt" = mkOption {
          description = "The last time that the backing image backup was synced with the remote backup target.";
          type = (types.nullOr types.str);
        };
        "managerAddress" = mkOption {
          description = "The address of the backing image manager that runs backing image backup.";
          type = (types.nullOr types.str);
        };
        "messages" = mkOption {
          description = "The error messages when listing or inspecting backing image backup.";
          type = (types.nullOr (types.attrsOf types.str));
        };
        "ownerID" = mkOption {
          description = "The node ID on which the controller is responsible to reconcile this CR.";
          type = (types.nullOr types.str);
        };
        "progress" = mkOption {
          description = "The backing image backup progress.";
          type = (types.nullOr types.int);
        };
        "secret" = mkOption {
          description = "Record the secret if this backup backing image is encrypted";
          type = (types.nullOr types.str);
        };
        "secretNamespace" = mkOption {
          description = "Record the secret namespace if this backup backing image is encrypted";
          type = (types.nullOr types.str);
        };
        "size" = mkOption {
          description = "The backing image size.";
          type = (types.nullOr types.int);
        };
        "state" = mkOption {
          description = "The backing image backup creation state.\nCan be \"\", \"InProgress\", \"Completed\", \"Error\", \"Unknown\".";
          type = (types.nullOr types.str);
        };
        "url" = mkOption {
          description = "The backing image backup URL.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "backingImage" = mkOverride 1002 null;
        "backupCreatedAt" = mkOverride 1002 null;
        "checksum" = mkOverride 1002 null;
        "compressionMethod" = mkOverride 1002 null;
        "error" = mkOverride 1002 null;
        "labels" = mkOverride 1002 null;
        "lastSyncedAt" = mkOverride 1002 null;
        "managerAddress" = mkOverride 1002 null;
        "messages" = mkOverride 1002 null;
        "ownerID" = mkOverride 1002 null;
        "progress" = mkOverride 1002 null;
        "secret" = mkOverride 1002 null;
        "secretNamespace" = mkOverride 1002 null;
        "size" = mkOverride 1002 null;
        "state" = mkOverride 1002 null;
        "url" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.BackupSpec" = {

      options = {
        "backupBlockSize" = mkOption {
          description = "The backup block size. 0 means the legacy default size 2MiB, and -1 indicate the block size is invalid.";
          type = (
            types.nullOr (
              types.enum [
                "-1"
                "2097152"
                "16777216"
              ]
            )
          );
        };
        "backupMode" = mkOption {
          description = "The backup mode of this backup.\nCan be \"full\" or \"incremental\"";
          type = (
            types.nullOr (
              types.enum [
                "full"
                "incremental"
              ]
            )
          );
        };
        "labels" = mkOption {
          description = "The labels of snapshot backup.";
          type = (types.nullOr (types.attrsOf types.str));
        };
        "snapshotName" = mkOption {
          description = "The snapshot name.";
          type = (types.nullOr types.str);
        };
        "syncRequestedAt" = mkOption {
          description = "The time to request run sync the remote backup.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "backupBlockSize" = mkOverride 1002 null;
        "backupMode" = mkOverride 1002 null;
        "labels" = mkOverride 1002 null;
        "snapshotName" = mkOverride 1002 null;
        "syncRequestedAt" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.BackupStatus" = {

      options = {
        "backupCreatedAt" = mkOption {
          description = "The snapshot backup upload finished time.";
          type = (types.nullOr types.str);
        };
        "backupTargetName" = mkOption {
          description = "The backup target name.";
          type = (types.nullOr types.str);
        };
        "compressionMethod" = mkOption {
          description = "Compression method";
          type = (types.nullOr types.str);
        };
        "error" = mkOption {
          description = "The error message when taking the snapshot backup.";
          type = (types.nullOr types.str);
        };
        "labels" = mkOption {
          description = "The labels of snapshot backup.";
          type = (types.nullOr (types.attrsOf types.str));
        };
        "lastSyncedAt" = mkOption {
          description = "The last time that the backup was synced with the remote backup target.";
          type = (types.nullOr types.str);
        };
        "messages" = mkOption {
          description = "The error messages when calling longhorn engine on listing or inspecting backups.";
          type = (types.nullOr (types.attrsOf types.str));
        };
        "newlyUploadDataSize" = mkOption {
          description = "Size in bytes of newly uploaded data";
          type = (types.nullOr types.str);
        };
        "ownerID" = mkOption {
          description = "The node ID on which the controller is responsible to reconcile this backup CR.";
          type = (types.nullOr types.str);
        };
        "progress" = mkOption {
          description = "The snapshot backup progress.";
          type = (types.nullOr types.int);
        };
        "reUploadedDataSize" = mkOption {
          description = "Size in bytes of reuploaded data";
          type = (types.nullOr types.str);
        };
        "replicaAddress" = mkOption {
          description = "The address of the replica that runs snapshot backup.";
          type = (types.nullOr types.str);
        };
        "size" = mkOption {
          description = "The snapshot size.";
          type = (types.nullOr types.str);
        };
        "snapshotCreatedAt" = mkOption {
          description = "The snapshot creation time.";
          type = (types.nullOr types.str);
        };
        "snapshotName" = mkOption {
          description = "The snapshot name.";
          type = (types.nullOr types.str);
        };
        "state" = mkOption {
          description = "The backup creation state.\nCan be \"\", \"InProgress\", \"Completed\", \"Error\", \"Unknown\".";
          type = (types.nullOr types.str);
        };
        "url" = mkOption {
          description = "The snapshot backup URL.";
          type = (types.nullOr types.str);
        };
        "volumeBackingImageName" = mkOption {
          description = "The volume's backing image name.";
          type = (types.nullOr types.str);
        };
        "volumeCreated" = mkOption {
          description = "The volume creation time.";
          type = (types.nullOr types.str);
        };
        "volumeName" = mkOption {
          description = "The volume name.";
          type = (types.nullOr types.str);
        };
        "volumeSize" = mkOption {
          description = "The volume size.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "backupCreatedAt" = mkOverride 1002 null;
        "backupTargetName" = mkOverride 1002 null;
        "compressionMethod" = mkOverride 1002 null;
        "error" = mkOverride 1002 null;
        "labels" = mkOverride 1002 null;
        "lastSyncedAt" = mkOverride 1002 null;
        "messages" = mkOverride 1002 null;
        "newlyUploadDataSize" = mkOverride 1002 null;
        "ownerID" = mkOverride 1002 null;
        "progress" = mkOverride 1002 null;
        "reUploadedDataSize" = mkOverride 1002 null;
        "replicaAddress" = mkOverride 1002 null;
        "size" = mkOverride 1002 null;
        "snapshotCreatedAt" = mkOverride 1002 null;
        "snapshotName" = mkOverride 1002 null;
        "state" = mkOverride 1002 null;
        "url" = mkOverride 1002 null;
        "volumeBackingImageName" = mkOverride 1002 null;
        "volumeCreated" = mkOverride 1002 null;
        "volumeName" = mkOverride 1002 null;
        "volumeSize" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.BackupTarget" = {

      options = {
        "apiVersion" = mkOption {
          description = "APIVersion defines the versioned schema of this representation of an object.\nServers should convert recognized schemas to the latest internal value, and\nmay reject unrecognized values.\nMore info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#resources";
          type = (types.nullOr types.str);
        };
        "kind" = mkOption {
          description = "Kind is a string value representing the REST resource this object represents.\nServers may infer this from the endpoint the client submits requests to.\nCannot be updated.\nIn CamelCase.\nMore info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#types-kinds";
          type = (types.nullOr types.str);
        };
        "metadata" = mkOption {
          description = "Standard object's metadata. More info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#metadata";
          type = (types.nullOr (globalSubmoduleOf "io.k8s.apimachinery.pkg.apis.meta.v1.ObjectMeta"));
        };
        "spec" = mkOption {
          description = "BackupTargetSpec defines the desired state of the Longhorn backup target";
          type = (types.nullOr (submoduleOf "longhorn.io.v1beta2.BackupTargetSpec"));
        };
        "status" = mkOption {
          description = "BackupTargetStatus defines the observed state of the Longhorn backup target";
          type = (types.nullOr (submoduleOf "longhorn.io.v1beta2.BackupTargetStatus"));
        };
      };

      config = {
        "apiVersion" = mkOverride 1002 null;
        "kind" = mkOverride 1002 null;
        "metadata" = mkOverride 1002 null;
        "spec" = mkOverride 1002 null;
        "status" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.BackupTargetSpec" = {

      options = {
        "backupTargetURL" = mkOption {
          description = "The backup target URL.";
          type = (types.nullOr types.str);
        };
        "credentialSecret" = mkOption {
          description = "The backup target credential secret.";
          type = (types.nullOr types.str);
        };
        "pollInterval" = mkOption {
          description = "The interval that the cluster needs to run sync with the backup target.";
          type = (types.nullOr types.str);
        };
        "syncRequestedAt" = mkOption {
          description = "The time to request run sync the remote backup target.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "backupTargetURL" = mkOverride 1002 null;
        "credentialSecret" = mkOverride 1002 null;
        "pollInterval" = mkOverride 1002 null;
        "syncRequestedAt" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.BackupTargetStatus" = {

      options = {
        "available" = mkOption {
          description = "Available indicates if the remote backup target is available or not.";
          type = (types.nullOr types.bool);
        };
        "conditions" = mkOption {
          description = "Records the reason on why the backup target is unavailable.";
          type = (
            types.nullOr (types.listOf (submoduleOf "longhorn.io.v1beta2.BackupTargetStatusConditions"))
          );
        };
        "lastSyncedAt" = mkOption {
          description = "The last time that the controller synced with the remote backup target.";
          type = (types.nullOr types.str);
        };
        "ownerID" = mkOption {
          description = "The node ID on which the controller is responsible to reconcile this backup target CR.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "available" = mkOverride 1002 null;
        "conditions" = mkOverride 1002 null;
        "lastSyncedAt" = mkOverride 1002 null;
        "ownerID" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.BackupTargetStatusConditions" = {

      options = {
        "lastProbeTime" = mkOption {
          description = "Last time we probed the condition.";
          type = (types.nullOr types.str);
        };
        "lastTransitionTime" = mkOption {
          description = "Last time the condition transitioned from one status to another.";
          type = (types.nullOr types.str);
        };
        "message" = mkOption {
          description = "Human-readable message indicating details about last transition.";
          type = (types.nullOr types.str);
        };
        "reason" = mkOption {
          description = "Unique, one-word, CamelCase reason for the condition's last transition.";
          type = (types.nullOr types.str);
        };
        "status" = mkOption {
          description = "Status is the status of the condition.\nCan be True, False, Unknown.";
          type = (types.nullOr types.str);
        };
        "type" = mkOption {
          description = "Type is the type of the condition.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "lastProbeTime" = mkOverride 1002 null;
        "lastTransitionTime" = mkOverride 1002 null;
        "message" = mkOverride 1002 null;
        "reason" = mkOverride 1002 null;
        "status" = mkOverride 1002 null;
        "type" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.BackupVolume" = {

      options = {
        "apiVersion" = mkOption {
          description = "APIVersion defines the versioned schema of this representation of an object.\nServers should convert recognized schemas to the latest internal value, and\nmay reject unrecognized values.\nMore info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#resources";
          type = (types.nullOr types.str);
        };
        "kind" = mkOption {
          description = "Kind is a string value representing the REST resource this object represents.\nServers may infer this from the endpoint the client submits requests to.\nCannot be updated.\nIn CamelCase.\nMore info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#types-kinds";
          type = (types.nullOr types.str);
        };
        "metadata" = mkOption {
          description = "Standard object's metadata. More info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#metadata";
          type = (types.nullOr (globalSubmoduleOf "io.k8s.apimachinery.pkg.apis.meta.v1.ObjectMeta"));
        };
        "spec" = mkOption {
          description = "BackupVolumeSpec defines the desired state of the Longhorn backup volume";
          type = (types.nullOr (submoduleOf "longhorn.io.v1beta2.BackupVolumeSpec"));
        };
        "status" = mkOption {
          description = "BackupVolumeStatus defines the observed state of the Longhorn backup volume";
          type = (types.nullOr (submoduleOf "longhorn.io.v1beta2.BackupVolumeStatus"));
        };
      };

      config = {
        "apiVersion" = mkOverride 1002 null;
        "kind" = mkOverride 1002 null;
        "metadata" = mkOverride 1002 null;
        "spec" = mkOverride 1002 null;
        "status" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.BackupVolumeSpec" = {

      options = {
        "backupTargetName" = mkOption {
          description = "The backup target name that the backup volume was synced.";
          type = (types.nullOr types.str);
        };
        "syncRequestedAt" = mkOption {
          description = "The time to request run sync the remote backup volume.";
          type = (types.nullOr types.str);
        };
        "volumeName" = mkOption {
          description = "The volume name that the backup volume was used to backup.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "backupTargetName" = mkOverride 1002 null;
        "syncRequestedAt" = mkOverride 1002 null;
        "volumeName" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.BackupVolumeStatus" = {

      options = {
        "backingImageChecksum" = mkOption {
          description = "the backing image checksum.";
          type = (types.nullOr types.str);
        };
        "backingImageName" = mkOption {
          description = "The backing image name.";
          type = (types.nullOr types.str);
        };
        "createdAt" = mkOption {
          description = "The backup volume creation time.";
          type = (types.nullOr types.str);
        };
        "dataStored" = mkOption {
          description = "The backup volume block count.";
          type = (types.nullOr types.str);
        };
        "labels" = mkOption {
          description = "The backup volume labels.";
          type = (types.nullOr (types.attrsOf types.str));
        };
        "lastBackupAt" = mkOption {
          description = "The latest volume backup time.";
          type = (types.nullOr types.str);
        };
        "lastBackupName" = mkOption {
          description = "The latest volume backup name.";
          type = (types.nullOr types.str);
        };
        "lastModificationTime" = mkOption {
          description = "The backup volume config last modification time.";
          type = (types.nullOr types.str);
        };
        "lastSyncedAt" = mkOption {
          description = "The last time that the backup volume was synced into the cluster.";
          type = (types.nullOr types.str);
        };
        "linkedCloneSourceSnapshot" = mkOption {
          description = "The source snapshot of the backed up volume, set only when it was a linked clone.";
          type = (types.nullOr types.str);
        };
        "linkedCloneSourceVolume" = mkOption {
          description = "The source volume of the backed up volume, set only when it was a linked clone.";
          type = (types.nullOr types.str);
        };
        "messages" = mkOption {
          description = "The error messages when call longhorn engine on list or inspect backup volumes.";
          type = (types.nullOr (types.attrsOf types.str));
        };
        "ownerID" = mkOption {
          description = "The node ID on which the controller is responsible to reconcile this backup volume CR.";
          type = (types.nullOr types.str);
        };
        "size" = mkOption {
          description = "The backup volume size.";
          type = (types.nullOr types.str);
        };
        "storageClassName" = mkOption {
          description = "the storage class name of pv/pvc binding with the volume.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "backingImageChecksum" = mkOverride 1002 null;
        "backingImageName" = mkOverride 1002 null;
        "createdAt" = mkOverride 1002 null;
        "dataStored" = mkOverride 1002 null;
        "labels" = mkOverride 1002 null;
        "lastBackupAt" = mkOverride 1002 null;
        "lastBackupName" = mkOverride 1002 null;
        "lastModificationTime" = mkOverride 1002 null;
        "lastSyncedAt" = mkOverride 1002 null;
        "linkedCloneSourceSnapshot" = mkOverride 1002 null;
        "linkedCloneSourceVolume" = mkOverride 1002 null;
        "messages" = mkOverride 1002 null;
        "ownerID" = mkOverride 1002 null;
        "size" = mkOverride 1002 null;
        "storageClassName" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.Engine" = {

      options = {
        "apiVersion" = mkOption {
          description = "APIVersion defines the versioned schema of this representation of an object.\nServers should convert recognized schemas to the latest internal value, and\nmay reject unrecognized values.\nMore info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#resources";
          type = (types.nullOr types.str);
        };
        "kind" = mkOption {
          description = "Kind is a string value representing the REST resource this object represents.\nServers may infer this from the endpoint the client submits requests to.\nCannot be updated.\nIn CamelCase.\nMore info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#types-kinds";
          type = (types.nullOr types.str);
        };
        "metadata" = mkOption {
          description = "Standard object's metadata. More info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#metadata";
          type = (types.nullOr (globalSubmoduleOf "io.k8s.apimachinery.pkg.apis.meta.v1.ObjectMeta"));
        };
        "spec" = mkOption {
          description = "EngineSpec defines the desired state of the Longhorn engine";
          type = (types.nullOr (submoduleOf "longhorn.io.v1beta2.EngineSpec"));
        };
        "status" = mkOption {
          description = "EngineStatus defines the observed state of the Longhorn engine";
          type = (types.nullOr (submoduleOf "longhorn.io.v1beta2.EngineStatus"));
        };
      };

      config = {
        "apiVersion" = mkOverride 1002 null;
        "kind" = mkOverride 1002 null;
        "metadata" = mkOverride 1002 null;
        "spec" = mkOverride 1002 null;
        "status" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.EngineFrontend" = {

      options = {
        "apiVersion" = mkOption {
          description = "APIVersion defines the versioned schema of this representation of an object.\nServers should convert recognized schemas to the latest internal value, and\nmay reject unrecognized values.\nMore info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#resources";
          type = (types.nullOr types.str);
        };
        "kind" = mkOption {
          description = "Kind is a string value representing the REST resource this object represents.\nServers may infer this from the endpoint the client submits requests to.\nCannot be updated.\nIn CamelCase.\nMore info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#types-kinds";
          type = (types.nullOr types.str);
        };
        "metadata" = mkOption {
          description = "Standard object's metadata. More info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#metadata";
          type = (types.nullOr (globalSubmoduleOf "io.k8s.apimachinery.pkg.apis.meta.v1.ObjectMeta"));
        };
        "spec" = mkOption {
          description = "EngineFrontendSpec defines the desired state of the Longhorn engine frontend (v2 initiator)";
          type = (types.nullOr (submoduleOf "longhorn.io.v1beta2.EngineFrontendSpec"));
        };
        "status" = mkOption {
          description = "EngineFrontendStatus defines the observed state of the Longhorn engine frontend";
          type = (types.nullOr (submoduleOf "longhorn.io.v1beta2.EngineFrontendStatus"));
        };
      };

      config = {
        "apiVersion" = mkOverride 1002 null;
        "kind" = mkOverride 1002 null;
        "metadata" = mkOverride 1002 null;
        "spec" = mkOverride 1002 null;
        "status" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.EngineFrontendSpec" = {

      options = {
        "active" = mkOption {
          description = "";
          type = (types.nullOr types.bool);
        };
        "dataEngine" = mkOption {
          description = "";
          type = (
            types.nullOr (
              types.enum [
                "v1"
                "v2"
              ]
            )
          );
        };
        "desireState" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "disableFrontend" = mkOption {
          description = "";
          type = (types.nullOr types.bool);
        };
        "engineName" = mkOption {
          description = "EngineName is the name of the v2 engine target (required for EngineFrontend instance creation)";
          type = (types.nullOr types.str);
        };
        "frontend" = mkOption {
          description = "";
          type = (
            types.nullOr (
              types.enum [
                "blockdev"
                "iscsi"
                "nvmf"
                "ublk"
                ""
              ]
            )
          );
        };
        "image" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "logRequested" = mkOption {
          description = "";
          type = (types.nullOr types.bool);
        };
        "nodeID" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "nvmeTcpNrIoQueues" = mkOption {
          description = "nvmeTcpNrIoQueues limits the number of I/O queues the kernel initiator\ncreates when connecting the blockdev frontend over NVMe-TCP.\n0 means inheriting the global setting default-nvme-tcp-nr-io-queues.\nTakes effect on (re)attach.";
          type = (types.nullOr types.int);
        };
        "salvageRequested" = mkOption {
          description = "";
          type = (types.nullOr types.bool);
        };
        "size" = mkOption {
          description = "Size is the desired size of the frontend device in bytes, as requested\nby the volume owner. The EngineFrontend controller drives the frontend\ndevice toward this size independently of the engine's target size.";
          type = (types.nullOr types.str);
        };
        "targetIP" = mkOption {
          description = "TargetIP is the IP address of the v2 engine target";
          type = (types.nullOr types.str);
        };
        "targetPort" = mkOption {
          description = "TargetPort is the port of the v2 engine target";
          type = (types.nullOr types.int);
        };
        "ublkNumberOfQueue" = mkOption {
          description = "ublkNumberOfQueue controls the number of queues for ublk frontend.";
          type = (types.nullOr types.int);
        };
        "ublkQueueDepth" = mkOption {
          description = "ublkQueueDepth controls the depth of each queue for ublk frontend.";
          type = (types.nullOr types.int);
        };
        "volumeName" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "volumeSize" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "active" = mkOverride 1002 null;
        "dataEngine" = mkOverride 1002 null;
        "desireState" = mkOverride 1002 null;
        "disableFrontend" = mkOverride 1002 null;
        "engineName" = mkOverride 1002 null;
        "frontend" = mkOverride 1002 null;
        "image" = mkOverride 1002 null;
        "logRequested" = mkOverride 1002 null;
        "nodeID" = mkOverride 1002 null;
        "nvmeTcpNrIoQueues" = mkOverride 1002 null;
        "salvageRequested" = mkOverride 1002 null;
        "size" = mkOverride 1002 null;
        "targetIP" = mkOverride 1002 null;
        "targetPort" = mkOverride 1002 null;
        "ublkNumberOfQueue" = mkOverride 1002 null;
        "ublkQueueDepth" = mkOverride 1002 null;
        "volumeName" = mkOverride 1002 null;
        "volumeSize" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.EngineFrontendStatus" = {

      options = {
        "activePath" = mkOption {
          description = "ActivePath is the currently active frontend path address.";
          type = (types.nullOr types.str);
        };
        "conditions" = mkOption {
          description = "";
          type = (
            types.nullOr (types.listOf (submoduleOf "longhorn.io.v1beta2.EngineFrontendStatusConditions"))
          );
        };
        "currentImage" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "currentSize" = mkOption {
          description = "CurrentSize is the current size of the frontend device in bytes, as\nobserved from the data plane. It is 0 while the engine frontend is not\nrunning.";
          type = (types.nullOr types.str);
        };
        "currentState" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "endpoint" = mkOption {
          description = "Endpoint is the initiator endpoint (e.g., /dev/longhorn/vol-name)";
          type = (types.nullOr types.str);
        };
        "instanceManagerName" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "ip" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "logFetched" = mkOption {
          description = "";
          type = (types.nullOr types.bool);
        };
        "ownerID" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "paths" = mkOption {
          description = "Paths describes the currently known frontend multipath state.";
          type = (types.nullOr (types.listOf (submoduleOf "longhorn.io.v1beta2.EngineFrontendStatusPaths")));
        };
        "port" = mkOption {
          description = "";
          type = (types.nullOr types.int);
        };
        "preferredPath" = mkOption {
          description = "PreferredPath is the preferred frontend path address.";
          type = (types.nullOr types.str);
        };
        "salvageExecuted" = mkOption {
          description = "";
          type = (types.nullOr types.bool);
        };
        "started" = mkOption {
          description = "";
          type = (types.nullOr types.bool);
        };
        "starting" = mkOption {
          description = "";
          type = (types.nullOr types.bool);
        };
        "storageIP" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "switchoverPhase" = mkOption {
          description = "SwitchoverPhase is the last completed switchover phase reported by the data plane.";
          type = (types.nullOr types.str);
        };
        "targetIP" = mkOption {
          description = "TargetIP is the currently connected IP address of the v2 engine target";
          type = (types.nullOr types.str);
        };
        "targetPort" = mkOption {
          description = "TargetPort is the currently connected port of the v2 engine target";
          type = (types.nullOr types.int);
        };
        "ublkID" = mkOption {
          description = "";
          type = (types.nullOr types.int);
        };
        "uuid" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "activePath" = mkOverride 1002 null;
        "conditions" = mkOverride 1002 null;
        "currentImage" = mkOverride 1002 null;
        "currentSize" = mkOverride 1002 null;
        "currentState" = mkOverride 1002 null;
        "endpoint" = mkOverride 1002 null;
        "instanceManagerName" = mkOverride 1002 null;
        "ip" = mkOverride 1002 null;
        "logFetched" = mkOverride 1002 null;
        "ownerID" = mkOverride 1002 null;
        "paths" = mkOverride 1002 null;
        "port" = mkOverride 1002 null;
        "preferredPath" = mkOverride 1002 null;
        "salvageExecuted" = mkOverride 1002 null;
        "started" = mkOverride 1002 null;
        "starting" = mkOverride 1002 null;
        "storageIP" = mkOverride 1002 null;
        "switchoverPhase" = mkOverride 1002 null;
        "targetIP" = mkOverride 1002 null;
        "targetPort" = mkOverride 1002 null;
        "ublkID" = mkOverride 1002 null;
        "uuid" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.EngineFrontendStatusConditions" = {

      options = {
        "lastProbeTime" = mkOption {
          description = "Last time we probed the condition.";
          type = (types.nullOr types.str);
        };
        "lastTransitionTime" = mkOption {
          description = "Last time the condition transitioned from one status to another.";
          type = (types.nullOr types.str);
        };
        "message" = mkOption {
          description = "Human-readable message indicating details about last transition.";
          type = (types.nullOr types.str);
        };
        "reason" = mkOption {
          description = "Unique, one-word, CamelCase reason for the condition's last transition.";
          type = (types.nullOr types.str);
        };
        "status" = mkOption {
          description = "Status is the status of the condition.\nCan be True, False, Unknown.";
          type = (types.nullOr types.str);
        };
        "type" = mkOption {
          description = "Type is the type of the condition.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "lastProbeTime" = mkOverride 1002 null;
        "lastTransitionTime" = mkOverride 1002 null;
        "message" = mkOverride 1002 null;
        "reason" = mkOverride 1002 null;
        "status" = mkOverride 1002 null;
        "type" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.EngineFrontendStatusPaths" = {

      options = {
        "anaState" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "engineName" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "nguid" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "nqn" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "targetIP" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "targetPort" = mkOption {
          description = "";
          type = (types.nullOr types.int);
        };
      };

      config = {
        "anaState" = mkOverride 1002 null;
        "engineName" = mkOverride 1002 null;
        "nguid" = mkOverride 1002 null;
        "nqn" = mkOverride 1002 null;
        "targetIP" = mkOverride 1002 null;
        "targetPort" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.EngineImage" = {

      options = {
        "apiVersion" = mkOption {
          description = "APIVersion defines the versioned schema of this representation of an object.\nServers should convert recognized schemas to the latest internal value, and\nmay reject unrecognized values.\nMore info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#resources";
          type = (types.nullOr types.str);
        };
        "kind" = mkOption {
          description = "Kind is a string value representing the REST resource this object represents.\nServers may infer this from the endpoint the client submits requests to.\nCannot be updated.\nIn CamelCase.\nMore info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#types-kinds";
          type = (types.nullOr types.str);
        };
        "metadata" = mkOption {
          description = "Standard object's metadata. More info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#metadata";
          type = (types.nullOr (globalSubmoduleOf "io.k8s.apimachinery.pkg.apis.meta.v1.ObjectMeta"));
        };
        "spec" = mkOption {
          description = "EngineImageSpec defines the desired state of the Longhorn engine image";
          type = (types.nullOr (submoduleOf "longhorn.io.v1beta2.EngineImageSpec"));
        };
        "status" = mkOption {
          description = "EngineImageStatus defines the observed state of the Longhorn engine image";
          type = (types.nullOr (submoduleOf "longhorn.io.v1beta2.EngineImageStatus"));
        };
      };

      config = {
        "apiVersion" = mkOverride 1002 null;
        "kind" = mkOverride 1002 null;
        "metadata" = mkOverride 1002 null;
        "spec" = mkOverride 1002 null;
        "status" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.EngineImageSpec" = {

      options = {
        "image" = mkOption {
          description = "";
          type = (types.withMinLength 1 types.str);
        };
      };

      config = { };

    };
    "longhorn.io.v1beta2.EngineImageStatus" = {

      options = {
        "buildDate" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "cliAPIMinVersion" = mkOption {
          description = "";
          type = (types.nullOr types.int);
        };
        "cliAPIVersion" = mkOption {
          description = "";
          type = (types.nullOr types.int);
        };
        "conditions" = mkOption {
          description = "";
          type = (
            types.nullOr (types.listOf (submoduleOf "longhorn.io.v1beta2.EngineImageStatusConditions"))
          );
        };
        "controllerAPIMinVersion" = mkOption {
          description = "";
          type = (types.nullOr types.int);
        };
        "controllerAPIVersion" = mkOption {
          description = "";
          type = (types.nullOr types.int);
        };
        "dataFormatMinVersion" = mkOption {
          description = "";
          type = (types.nullOr types.int);
        };
        "dataFormatVersion" = mkOption {
          description = "";
          type = (types.nullOr types.int);
        };
        "gitCommit" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "incompatible" = mkOption {
          description = "";
          type = (types.nullOr types.bool);
        };
        "noRefSince" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "nodeDeploymentMap" = mkOption {
          description = "";
          type = (types.nullOr (types.attrsOf types.bool));
        };
        "ownerID" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "refCount" = mkOption {
          description = "";
          type = (types.nullOr types.int);
        };
        "state" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "version" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "buildDate" = mkOverride 1002 null;
        "cliAPIMinVersion" = mkOverride 1002 null;
        "cliAPIVersion" = mkOverride 1002 null;
        "conditions" = mkOverride 1002 null;
        "controllerAPIMinVersion" = mkOverride 1002 null;
        "controllerAPIVersion" = mkOverride 1002 null;
        "dataFormatMinVersion" = mkOverride 1002 null;
        "dataFormatVersion" = mkOverride 1002 null;
        "gitCommit" = mkOverride 1002 null;
        "incompatible" = mkOverride 1002 null;
        "noRefSince" = mkOverride 1002 null;
        "nodeDeploymentMap" = mkOverride 1002 null;
        "ownerID" = mkOverride 1002 null;
        "refCount" = mkOverride 1002 null;
        "state" = mkOverride 1002 null;
        "version" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.EngineImageStatusConditions" = {

      options = {
        "lastProbeTime" = mkOption {
          description = "Last time we probed the condition.";
          type = (types.nullOr types.str);
        };
        "lastTransitionTime" = mkOption {
          description = "Last time the condition transitioned from one status to another.";
          type = (types.nullOr types.str);
        };
        "message" = mkOption {
          description = "Human-readable message indicating details about last transition.";
          type = (types.nullOr types.str);
        };
        "reason" = mkOption {
          description = "Unique, one-word, CamelCase reason for the condition's last transition.";
          type = (types.nullOr types.str);
        };
        "status" = mkOption {
          description = "Status is the status of the condition.\nCan be True, False, Unknown.";
          type = (types.nullOr types.str);
        };
        "type" = mkOption {
          description = "Type is the type of the condition.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "lastProbeTime" = mkOverride 1002 null;
        "lastTransitionTime" = mkOverride 1002 null;
        "message" = mkOverride 1002 null;
        "reason" = mkOverride 1002 null;
        "status" = mkOverride 1002 null;
        "type" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.EngineSpec" = {

      options = {
        "active" = mkOption {
          description = "";
          type = (types.nullOr types.bool);
        };
        "backupVolume" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "dataEngine" = mkOption {
          description = "";
          type = (
            types.nullOr (
              types.enum [
                "v1"
                "v2"
              ]
            )
          );
        };
        "desireState" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "disableFrontend" = mkOption {
          description = "";
          type = (types.nullOr types.bool);
        };
        "frontend" = mkOption {
          description = "";
          type = (
            types.nullOr (
              types.enum [
                "blockdev"
                "iscsi"
                "nvmf"
                "ublk"
                ""
              ]
            )
          );
        };
        "image" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "logRequested" = mkOption {
          description = "";
          type = (types.nullOr types.bool);
        };
        "nodeID" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "rebuildConcurrentSyncLimit" = mkOption {
          description = "RebuildConcurrentSyncLimit controls the maximum number of file synchronization operations that can run\nconcurrently during a single replica rebuild.\nIt is determined by the global setting or the volume spec field with the same name.";
          type = (types.nullOr (types.withMaximum 5 (types.withMinimum 0 types.int)));
        };
        "replicaAddressMap" = mkOption {
          description = "";
          type = (types.nullOr (types.attrsOf types.str));
        };
        "requestedBackupRestore" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "requestedDataSource" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "revisionCounterDisabled" = mkOption {
          description = "";
          type = (types.nullOr types.bool);
        };
        "salvageRequested" = mkOption {
          description = "";
          type = (types.nullOr types.bool);
        };
        "snapshotMaxCount" = mkOption {
          description = "";
          type = (types.nullOr types.int);
        };
        "snapshotMaxSize" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "ublkNumberOfQueue" = mkOption {
          description = "ublkNumberOfQueue controls the number of queues for ublk frontend.";
          type = (types.nullOr types.int);
        };
        "ublkQueueDepth" = mkOption {
          description = "ublkQueueDepth controls the depth of each queue for ublk frontend.";
          type = (types.nullOr types.int);
        };
        "unmapMarkSnapChainRemovedEnabled" = mkOption {
          description = "";
          type = (types.nullOr types.bool);
        };
        "upgradedReplicaAddressMap" = mkOption {
          description = "";
          type = (types.nullOr (types.attrsOf types.str));
        };
        "volumeName" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "volumeSize" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "active" = mkOverride 1002 null;
        "backupVolume" = mkOverride 1002 null;
        "dataEngine" = mkOverride 1002 null;
        "desireState" = mkOverride 1002 null;
        "disableFrontend" = mkOverride 1002 null;
        "frontend" = mkOverride 1002 null;
        "image" = mkOverride 1002 null;
        "logRequested" = mkOverride 1002 null;
        "nodeID" = mkOverride 1002 null;
        "rebuildConcurrentSyncLimit" = mkOverride 1002 null;
        "replicaAddressMap" = mkOverride 1002 null;
        "requestedBackupRestore" = mkOverride 1002 null;
        "requestedDataSource" = mkOverride 1002 null;
        "revisionCounterDisabled" = mkOverride 1002 null;
        "salvageRequested" = mkOverride 1002 null;
        "snapshotMaxCount" = mkOverride 1002 null;
        "snapshotMaxSize" = mkOverride 1002 null;
        "ublkNumberOfQueue" = mkOverride 1002 null;
        "ublkQueueDepth" = mkOverride 1002 null;
        "unmapMarkSnapChainRemovedEnabled" = mkOverride 1002 null;
        "upgradedReplicaAddressMap" = mkOverride 1002 null;
        "volumeName" = mkOverride 1002 null;
        "volumeSize" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.EngineStatus" = {

      options = {
        "backupStatus" = mkOption {
          description = "";
          type = (types.nullOr (types.attrsOf types.attrs));
        };
        "cloneStatus" = mkOption {
          description = "";
          type = (types.nullOr (types.attrsOf types.attrs));
        };
        "conditions" = mkOption {
          description = "";
          type = (types.nullOr (types.listOf (submoduleOf "longhorn.io.v1beta2.EngineStatusConditions")));
        };
        "currentImage" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "currentReplicaAddressMap" = mkOption {
          description = "";
          type = (types.nullOr (types.attrsOf types.str));
        };
        "currentSize" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "currentState" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "endpoint" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "engineRestoreError" = mkOption {
          description = "EngineRestoreError is set when a backup restore fails with an error\nthat cannot be attributed to a current replica, for example when the\nbackup target is unreachable or the replica that failed has already\nbeen removed from the engine. It is cleared when the next restore\nattempt starts, and set again if that attempt fails. Longhorn retries\nthe restore within a time budget and then gives up. Only the V2 Data\nEngine reports it.\n\nErrors attributed to a current replica appear in that replica's\nRestoreStatus entry instead and fail only that replica.";
          type = (types.nullOr types.str);
        };
        "instanceManagerName" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "ip" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "isExpanding" = mkOption {
          description = "";
          type = (types.nullOr types.bool);
        };
        "lastExpansionError" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "lastExpansionFailedAt" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "lastRestoredBackup" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "logFetched" = mkOption {
          description = "";
          type = (types.nullOr types.bool);
        };
        "ownerID" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "port" = mkOption {
          description = "";
          type = (types.nullOr types.int);
        };
        "purgeStatus" = mkOption {
          description = "";
          type = (types.nullOr (types.attrsOf types.attrs));
        };
        "rebuildConcurrentSyncLimit" = mkOption {
          description = "RebuildConcurrentSyncLimit controls the maximum number of file synchronization operations that can run\nconcurrently during a single replica rebuild.\nIt is determined by the global setting or the volume spec field with the same name.";
          type = (types.nullOr (types.withMinimum 0 types.int));
        };
        "rebuildStatus" = mkOption {
          description = "";
          type = (types.nullOr (types.attrsOf types.attrs));
        };
        "replicaModeMap" = mkOption {
          description = "";
          type = (types.nullOr (types.attrsOf types.str));
        };
        "replicaTransitionTimeMap" = mkOption {
          description = "ReplicaTransitionTimeMap records the time a replica in ReplicaModeMap transitions from one mode to another (or\nfrom not being in the ReplicaModeMap to being in it). This information is sometimes required by other controllers\n(e.g. the volume controller uses it to determine the correct value for replica.Spec.lastHealthyAt).";
          type = (types.nullOr (types.attrsOf types.str));
        };
        "restoreStatus" = mkOption {
          description = "";
          type = (types.nullOr (types.attrsOf types.attrs));
        };
        "salvageExecuted" = mkOption {
          description = "";
          type = (types.nullOr types.bool);
        };
        "snapshotMaxCount" = mkOption {
          description = "";
          type = (types.nullOr types.int);
        };
        "snapshotMaxSize" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "snapshots" = mkOption {
          description = "";
          type = (types.nullOr (types.attrsOf types.attrs));
        };
        "snapshotsError" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "started" = mkOption {
          description = "";
          type = (types.nullOr types.bool);
        };
        "starting" = mkOption {
          description = "";
          type = (types.nullOr types.bool);
        };
        "storageIP" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "ublkID" = mkOption {
          description = "";
          type = (types.nullOr types.int);
        };
        "unmapMarkSnapChainRemovedEnabled" = mkOption {
          description = "";
          type = (types.nullOr types.bool);
        };
        "uuid" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "backupStatus" = mkOverride 1002 null;
        "cloneStatus" = mkOverride 1002 null;
        "conditions" = mkOverride 1002 null;
        "currentImage" = mkOverride 1002 null;
        "currentReplicaAddressMap" = mkOverride 1002 null;
        "currentSize" = mkOverride 1002 null;
        "currentState" = mkOverride 1002 null;
        "endpoint" = mkOverride 1002 null;
        "engineRestoreError" = mkOverride 1002 null;
        "instanceManagerName" = mkOverride 1002 null;
        "ip" = mkOverride 1002 null;
        "isExpanding" = mkOverride 1002 null;
        "lastExpansionError" = mkOverride 1002 null;
        "lastExpansionFailedAt" = mkOverride 1002 null;
        "lastRestoredBackup" = mkOverride 1002 null;
        "logFetched" = mkOverride 1002 null;
        "ownerID" = mkOverride 1002 null;
        "port" = mkOverride 1002 null;
        "purgeStatus" = mkOverride 1002 null;
        "rebuildConcurrentSyncLimit" = mkOverride 1002 null;
        "rebuildStatus" = mkOverride 1002 null;
        "replicaModeMap" = mkOverride 1002 null;
        "replicaTransitionTimeMap" = mkOverride 1002 null;
        "restoreStatus" = mkOverride 1002 null;
        "salvageExecuted" = mkOverride 1002 null;
        "snapshotMaxCount" = mkOverride 1002 null;
        "snapshotMaxSize" = mkOverride 1002 null;
        "snapshots" = mkOverride 1002 null;
        "snapshotsError" = mkOverride 1002 null;
        "started" = mkOverride 1002 null;
        "starting" = mkOverride 1002 null;
        "storageIP" = mkOverride 1002 null;
        "ublkID" = mkOverride 1002 null;
        "unmapMarkSnapChainRemovedEnabled" = mkOverride 1002 null;
        "uuid" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.EngineStatusConditions" = {

      options = {
        "lastProbeTime" = mkOption {
          description = "Last time we probed the condition.";
          type = (types.nullOr types.str);
        };
        "lastTransitionTime" = mkOption {
          description = "Last time the condition transitioned from one status to another.";
          type = (types.nullOr types.str);
        };
        "message" = mkOption {
          description = "Human-readable message indicating details about last transition.";
          type = (types.nullOr types.str);
        };
        "reason" = mkOption {
          description = "Unique, one-word, CamelCase reason for the condition's last transition.";
          type = (types.nullOr types.str);
        };
        "status" = mkOption {
          description = "Status is the status of the condition.\nCan be True, False, Unknown.";
          type = (types.nullOr types.str);
        };
        "type" = mkOption {
          description = "Type is the type of the condition.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "lastProbeTime" = mkOverride 1002 null;
        "lastTransitionTime" = mkOverride 1002 null;
        "message" = mkOverride 1002 null;
        "reason" = mkOverride 1002 null;
        "status" = mkOverride 1002 null;
        "type" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.InstanceManager" = {

      options = {
        "apiVersion" = mkOption {
          description = "APIVersion defines the versioned schema of this representation of an object.\nServers should convert recognized schemas to the latest internal value, and\nmay reject unrecognized values.\nMore info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#resources";
          type = (types.nullOr types.str);
        };
        "kind" = mkOption {
          description = "Kind is a string value representing the REST resource this object represents.\nServers may infer this from the endpoint the client submits requests to.\nCannot be updated.\nIn CamelCase.\nMore info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#types-kinds";
          type = (types.nullOr types.str);
        };
        "metadata" = mkOption {
          description = "Standard object's metadata. More info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#metadata";
          type = (types.nullOr (globalSubmoduleOf "io.k8s.apimachinery.pkg.apis.meta.v1.ObjectMeta"));
        };
        "spec" = mkOption {
          description = "InstanceManagerSpec defines the desired state of the Longhorn instance manager";
          type = (types.nullOr (submoduleOf "longhorn.io.v1beta2.InstanceManagerSpec"));
        };
        "status" = mkOption {
          description = "InstanceManagerStatus defines the observed state of the Longhorn instance manager";
          type = (types.nullOr (submoduleOf "longhorn.io.v1beta2.InstanceManagerStatus"));
        };
      };

      config = {
        "apiVersion" = mkOverride 1002 null;
        "kind" = mkOverride 1002 null;
        "metadata" = mkOverride 1002 null;
        "spec" = mkOverride 1002 null;
        "status" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.InstanceManagerSpec" = {

      options = {
        "dataEngine" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "dataEngineSpec" = mkOption {
          description = "";
          type = (types.nullOr (submoduleOf "longhorn.io.v1beta2.InstanceManagerSpecDataEngineSpec"));
        };
        "image" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "nodeID" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "type" = mkOption {
          description = "";
          type = (
            types.nullOr (
              types.enum [
                "aio"
                "engine"
                "replica"
              ]
            )
          );
        };
      };

      config = {
        "dataEngine" = mkOverride 1002 null;
        "dataEngineSpec" = mkOverride 1002 null;
        "image" = mkOverride 1002 null;
        "nodeID" = mkOverride 1002 null;
        "type" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.InstanceManagerSpecDataEngineSpec" = {

      options = {
        "v2" = mkOption {
          description = "";
          type = (types.nullOr (submoduleOf "longhorn.io.v1beta2.InstanceManagerSpecDataEngineSpecV2"));
        };
      };

      config = {
        "v2" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.InstanceManagerSpecDataEngineSpecV2" = {

      options = {
        "cpuIsolationEnabled" = mkOption {
          description = "CPUIsolationEnabled overrides the cluster-wide\ndata-engine-cpu-isolation-enabled setting for this instance manager.\n\"true\"  -> pass --enable-irq-affinity and --enable-workqueue-affinity\n           to start-spdk-tgt (steer host IRQs and unbound kernel\n           workqueues away from the SPDK reactor CPUs).\n\"false\" -> do not pass the flags.\n\"\"      -> inherit the global setting value.\nThis field is ignored when interrupt mode is enabled, since the SPDK\nreactors no longer busy-poll and CPU isolation is always disabled.";
          type = (
            types.nullOr (
              types.enum [
                ""
                "true"
                "false"
              ]
            )
          );
        };
        "cpuMask" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "cpuIsolationEnabled" = mkOverride 1002 null;
        "cpuMask" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.InstanceManagerStatus" = {

      options = {
        "apiMinVersion" = mkOption {
          description = "";
          type = (types.nullOr types.int);
        };
        "apiVersion" = mkOption {
          description = "";
          type = (types.nullOr types.int);
        };
        "backingImages" = mkOption {
          description = "";
          type = (types.nullOr (types.attrsOf types.attrs));
        };
        "conditions" = mkOption {
          description = "";
          type = (
            types.nullOr (types.listOf (submoduleOf "longhorn.io.v1beta2.InstanceManagerStatusConditions"))
          );
        };
        "currentState" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "dataEngineStatus" = mkOption {
          description = "";
          type = (types.nullOr (submoduleOf "longhorn.io.v1beta2.InstanceManagerStatusDataEngineStatus"));
        };
        "instanceEngineFrontends" = mkOption {
          description = "";
          type = (types.nullOr (types.attrsOf types.attrs));
        };
        "instanceEngines" = mkOption {
          description = "";
          type = (types.nullOr (types.attrsOf types.attrs));
        };
        "instanceReplicas" = mkOption {
          description = "";
          type = (types.nullOr (types.attrsOf types.attrs));
        };
        "instanceShardGroups" = mkOption {
          description = "";
          type = (types.nullOr (types.attrsOf types.attrs));
        };
        "instanceShards" = mkOption {
          description = "";
          type = (types.nullOr (types.attrsOf types.attrs));
        };
        "ip" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "ownerID" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "proxyApiMinVersion" = mkOption {
          description = "";
          type = (types.nullOr types.int);
        };
        "proxyApiVersion" = mkOption {
          description = "";
          type = (types.nullOr types.int);
        };
      };

      config = {
        "apiMinVersion" = mkOverride 1002 null;
        "apiVersion" = mkOverride 1002 null;
        "backingImages" = mkOverride 1002 null;
        "conditions" = mkOverride 1002 null;
        "currentState" = mkOverride 1002 null;
        "dataEngineStatus" = mkOverride 1002 null;
        "instanceEngineFrontends" = mkOverride 1002 null;
        "instanceEngines" = mkOverride 1002 null;
        "instanceReplicas" = mkOverride 1002 null;
        "instanceShardGroups" = mkOverride 1002 null;
        "instanceShards" = mkOverride 1002 null;
        "ip" = mkOverride 1002 null;
        "ownerID" = mkOverride 1002 null;
        "proxyApiMinVersion" = mkOverride 1002 null;
        "proxyApiVersion" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.InstanceManagerStatusConditions" = {

      options = {
        "lastProbeTime" = mkOption {
          description = "Last time we probed the condition.";
          type = (types.nullOr types.str);
        };
        "lastTransitionTime" = mkOption {
          description = "Last time the condition transitioned from one status to another.";
          type = (types.nullOr types.str);
        };
        "message" = mkOption {
          description = "Human-readable message indicating details about last transition.";
          type = (types.nullOr types.str);
        };
        "reason" = mkOption {
          description = "Unique, one-word, CamelCase reason for the condition's last transition.";
          type = (types.nullOr types.str);
        };
        "status" = mkOption {
          description = "Status is the status of the condition.\nCan be True, False, Unknown.";
          type = (types.nullOr types.str);
        };
        "type" = mkOption {
          description = "Type is the type of the condition.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "lastProbeTime" = mkOverride 1002 null;
        "lastTransitionTime" = mkOverride 1002 null;
        "message" = mkOverride 1002 null;
        "reason" = mkOverride 1002 null;
        "status" = mkOverride 1002 null;
        "type" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.InstanceManagerStatusDataEngineStatus" = {

      options = {
        "v2" = mkOption {
          description = "";
          type = (types.nullOr (submoduleOf "longhorn.io.v1beta2.InstanceManagerStatusDataEngineStatusV2"));
        };
      };

      config = {
        "v2" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.InstanceManagerStatusDataEngineStatusV2" = {

      options = {
        "cpuCoreNumber" = mkOption {
          description = "";
          type = (types.nullOr types.int);
        };
        "cpuMask" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "interruptModeEnabled" = mkOption {
          description = "InterruptModeEnabled indicates whether the V2 data engine is running in\ninterrupt mode (true) or polling mode (false). Set by Longhorn manager;\nread-only to users.";
          type = (
            types.nullOr (
              types.enum [
                ""
                "true"
                "false"
              ]
            )
          );
        };
      };

      config = {
        "cpuCoreNumber" = mkOverride 1002 null;
        "cpuMask" = mkOverride 1002 null;
        "interruptModeEnabled" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.InstanceManagerUpgrade" = {

      options = {
        "apiVersion" = mkOption {
          description = "APIVersion defines the versioned schema of this representation of an object.\nServers should convert recognized schemas to the latest internal value, and\nmay reject unrecognized values.\nMore info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#resources";
          type = (types.nullOr types.str);
        };
        "kind" = mkOption {
          description = "Kind is a string value representing the REST resource this object represents.\nServers may infer this from the endpoint the client submits requests to.\nCannot be updated.\nIn CamelCase.\nMore info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#types-kinds";
          type = (types.nullOr types.str);
        };
        "metadata" = mkOption {
          description = "Standard object's metadata. More info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#metadata";
          type = (types.nullOr (globalSubmoduleOf "io.k8s.apimachinery.pkg.apis.meta.v1.ObjectMeta"));
        };
        "spec" = mkOption {
          description = "InstanceManagerUpgradeSpec defines the desired state of the InstanceManagerUpgrade.";
          type = (types.nullOr (submoduleOf "longhorn.io.v1beta2.InstanceManagerUpgradeSpec"));
        };
        "status" = mkOption {
          description = "InstanceManagerUpgradeStatus defines the observed state of the InstanceManagerUpgrade.";
          type = (types.nullOr (submoduleOf "longhorn.io.v1beta2.InstanceManagerUpgradeStatus"));
        };
      };

      config = {
        "apiVersion" = mkOverride 1002 null;
        "kind" = mkOverride 1002 null;
        "metadata" = mkOverride 1002 null;
        "spec" = mkOverride 1002 null;
        "status" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.InstanceManagerUpgradeControl" = {

      options = {
        "apiVersion" = mkOption {
          description = "APIVersion defines the versioned schema of this representation of an object.\nServers should convert recognized schemas to the latest internal value, and\nmay reject unrecognized values.\nMore info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#resources";
          type = (types.nullOr types.str);
        };
        "kind" = mkOption {
          description = "Kind is a string value representing the REST resource this object represents.\nServers may infer this from the endpoint the client submits requests to.\nCannot be updated.\nIn CamelCase.\nMore info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#types-kinds";
          type = (types.nullOr types.str);
        };
        "metadata" = mkOption {
          description = "Standard object's metadata. More info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#metadata";
          type = (types.nullOr (globalSubmoduleOf "io.k8s.apimachinery.pkg.apis.meta.v1.ObjectMeta"));
        };
        "spec" = mkOption {
          description = "InstanceManagerUpgradeControlSpec defines the desired state of the\nInstanceManagerUpgradeControl singleton.";
          type = (types.nullOr (submoduleOf "longhorn.io.v1beta2.InstanceManagerUpgradeControlSpec"));
        };
        "status" = mkOption {
          description = "InstanceManagerUpgradeControlStatus defines the observed state of the\nInstanceManagerUpgradeControl.";
          type = (types.nullOr (submoduleOf "longhorn.io.v1beta2.InstanceManagerUpgradeControlStatus"));
        };
      };

      config = {
        "apiVersion" = mkOverride 1002 null;
        "kind" = mkOverride 1002 null;
        "metadata" = mkOverride 1002 null;
        "spec" = mkOverride 1002 null;
        "status" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.InstanceManagerUpgradeControlSpec" = {

      options = {
        "startAt" = mkOption {
          description = "StartAt is the RFC3339 timestamp at which the upgrade cycle should begin.";
          type = (types.nullOr types.str);
        };
        "targetImage" = mkOption {
          description = "TargetImage is the desired instance manager image for all nodes.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "startAt" = mkOverride 1002 null;
        "targetImage" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.InstanceManagerUpgradeControlStatus" = {

      options = {
        "currentNode" = mkOption {
          description = "CurrentNode is the name of the node that is actively being upgraded.";
          type = (types.nullOr types.str);
        };
        "nodes" = mkOption {
          description = "Nodes holds the upgrade status for nodes participating in the current or\nmost recent upgrade cycle.";
          type = (types.nullOr (types.attrsOf types.attrs));
        };
        "ownerID" = mkOption {
          description = "OwnerID is the ID of the Longhorn manager pod that currently owns this CR.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "currentNode" = mkOverride 1002 null;
        "nodes" = mkOverride 1002 null;
        "ownerID" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.InstanceManagerUpgradeSpec" = {

      options = {
        "nodeID" = mkOption {
          description = "NodeID is the node where the source instance manager is running.";
          type = types.str;
        };
        "targetImage" = mkOption {
          description = "TargetImage is the desired instance manager image after upgrade.";
          type = types.str;
        };
      };

      config = { };

    };
    "longhorn.io.v1beta2.InstanceManagerUpgradeStatus" = {

      options = {
        "abortReason" = mkOption {
          description = "AbortReason explains why AbortRequested was set.";
          type = (types.nullOr types.str);
        };
        "abortRequested" = mkOption {
          description = "AbortRequested is set by the controller when an abort condition is detected.";
          type = (types.nullOr types.bool);
        };
        "conditions" = mkOption {
          description = "Conditions records the current conditions of the upgrade.";
          type = (
            types.nullOr (
              types.listOf (submoduleOf "longhorn.io.v1beta2.InstanceManagerUpgradeStatusConditions")
            )
          );
        };
        "engines" = mkOption {
          description = "Engines records the relocation plan for each engine managed by the source\ninstance manager. The map key is the volume name.";
          type = (types.nullOr (types.attrsOf types.attrs));
        };
        "errorMsg" = mkOption {
          description = "ErrorMsg records the terminal error encountered during the upgrade, if any.";
          type = (types.nullOr types.str);
        };
        "ownerID" = mkOption {
          description = "OwnerID is the owner node ID of this InstanceManagerUpgrade.";
          type = (types.nullOr types.str);
        };
        "plannedDetachedReplicas" = mkOption {
          description = "PlannedDetachedReplicas records the replicas that should be temporarily\ndetached from engines during the instance manager upgrade. The map key is\nthe volume name.";
          type = (types.nullOr (types.loaOf types.attrs));
        };
        "startedAt" = mkOption {
          description = "StartedAt records when the timed or active portion of the upgrade began.";
          type = (types.nullOr types.str);
        };
        "state" = mkOption {
          description = "State indicates the overall progress of the instance manager upgrade.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "abortReason" = mkOverride 1002 null;
        "abortRequested" = mkOverride 1002 null;
        "conditions" = mkOverride 1002 null;
        "engines" = mkOverride 1002 null;
        "errorMsg" = mkOverride 1002 null;
        "ownerID" = mkOverride 1002 null;
        "plannedDetachedReplicas" = mkOverride 1002 null;
        "startedAt" = mkOverride 1002 null;
        "state" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.InstanceManagerUpgradeStatusConditions" = {

      options = {
        "lastProbeTime" = mkOption {
          description = "Last time we probed the condition.";
          type = (types.nullOr types.str);
        };
        "lastTransitionTime" = mkOption {
          description = "Last time the condition transitioned from one status to another.";
          type = (types.nullOr types.str);
        };
        "message" = mkOption {
          description = "Human-readable message indicating details about last transition.";
          type = (types.nullOr types.str);
        };
        "reason" = mkOption {
          description = "Unique, one-word, CamelCase reason for the condition's last transition.";
          type = (types.nullOr types.str);
        };
        "status" = mkOption {
          description = "Status is the status of the condition.\nCan be True, False, Unknown.";
          type = (types.nullOr types.str);
        };
        "type" = mkOption {
          description = "Type is the type of the condition.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "lastProbeTime" = mkOverride 1002 null;
        "lastTransitionTime" = mkOverride 1002 null;
        "message" = mkOverride 1002 null;
        "reason" = mkOverride 1002 null;
        "status" = mkOverride 1002 null;
        "type" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.Node" = {

      options = {
        "apiVersion" = mkOption {
          description = "APIVersion defines the versioned schema of this representation of an object.\nServers should convert recognized schemas to the latest internal value, and\nmay reject unrecognized values.\nMore info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#resources";
          type = (types.nullOr types.str);
        };
        "kind" = mkOption {
          description = "Kind is a string value representing the REST resource this object represents.\nServers may infer this from the endpoint the client submits requests to.\nCannot be updated.\nIn CamelCase.\nMore info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#types-kinds";
          type = (types.nullOr types.str);
        };
        "metadata" = mkOption {
          description = "Standard object's metadata. More info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#metadata";
          type = (types.nullOr (globalSubmoduleOf "io.k8s.apimachinery.pkg.apis.meta.v1.ObjectMeta"));
        };
        "spec" = mkOption {
          description = "NodeSpec defines the desired state of the Longhorn node";
          type = (types.nullOr (submoduleOf "longhorn.io.v1beta2.NodeSpec"));
        };
        "status" = mkOption {
          description = "NodeStatus defines the observed state of the Longhorn node";
          type = (types.nullOr (submoduleOf "longhorn.io.v1beta2.NodeStatus"));
        };
      };

      config = {
        "apiVersion" = mkOverride 1002 null;
        "kind" = mkOverride 1002 null;
        "metadata" = mkOverride 1002 null;
        "spec" = mkOverride 1002 null;
        "status" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.NodeSpec" = {

      options = {
        "allowScheduling" = mkOption {
          description = "";
          type = (types.nullOr types.bool);
        };
        "disks" = mkOption {
          description = "";
          type = (types.nullOr (types.attrsOf types.attrs));
        };
        "evictionRequested" = mkOption {
          description = "";
          type = (types.nullOr types.bool);
        };
        "instanceManagerCPURequest" = mkOption {
          description = "";
          type = (types.nullOr types.int);
        };
        "name" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "tags" = mkOption {
          description = "";
          type = (types.nullOr (types.listOf types.str));
        };
      };

      config = {
        "allowScheduling" = mkOverride 1002 null;
        "disks" = mkOverride 1002 null;
        "evictionRequested" = mkOverride 1002 null;
        "instanceManagerCPURequest" = mkOverride 1002 null;
        "name" = mkOverride 1002 null;
        "tags" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.NodeStatus" = {

      options = {
        "autoEvicting" = mkOption {
          description = "";
          type = (types.nullOr types.bool);
        };
        "conditions" = mkOption {
          description = "";
          type = (types.nullOr (types.listOf (submoduleOf "longhorn.io.v1beta2.NodeStatusConditions")));
        };
        "cpuPolicy" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "diskStatus" = mkOption {
          description = "";
          type = (types.nullOr (types.attrsOf types.attrs));
        };
        "region" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "snapshotCheckStatus" = mkOption {
          description = "";
          type = (types.nullOr (submoduleOf "longhorn.io.v1beta2.NodeStatusSnapshotCheckStatus"));
        };
        "zone" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "autoEvicting" = mkOverride 1002 null;
        "conditions" = mkOverride 1002 null;
        "cpuPolicy" = mkOverride 1002 null;
        "diskStatus" = mkOverride 1002 null;
        "region" = mkOverride 1002 null;
        "snapshotCheckStatus" = mkOverride 1002 null;
        "zone" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.NodeStatusConditions" = {

      options = {
        "lastProbeTime" = mkOption {
          description = "Last time we probed the condition.";
          type = (types.nullOr types.str);
        };
        "lastTransitionTime" = mkOption {
          description = "Last time the condition transitioned from one status to another.";
          type = (types.nullOr types.str);
        };
        "message" = mkOption {
          description = "Human-readable message indicating details about last transition.";
          type = (types.nullOr types.str);
        };
        "reason" = mkOption {
          description = "Unique, one-word, CamelCase reason for the condition's last transition.";
          type = (types.nullOr types.str);
        };
        "status" = mkOption {
          description = "Status is the status of the condition.\nCan be True, False, Unknown.";
          type = (types.nullOr types.str);
        };
        "type" = mkOption {
          description = "Type is the type of the condition.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "lastProbeTime" = mkOverride 1002 null;
        "lastTransitionTime" = mkOverride 1002 null;
        "message" = mkOverride 1002 null;
        "reason" = mkOverride 1002 null;
        "status" = mkOverride 1002 null;
        "type" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.NodeStatusSnapshotCheckStatus" = {

      options = {
        "lastPeriodicCheckedAt" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "lastPeriodicCheckedAt" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.Orphan" = {

      options = {
        "apiVersion" = mkOption {
          description = "APIVersion defines the versioned schema of this representation of an object.\nServers should convert recognized schemas to the latest internal value, and\nmay reject unrecognized values.\nMore info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#resources";
          type = (types.nullOr types.str);
        };
        "kind" = mkOption {
          description = "Kind is a string value representing the REST resource this object represents.\nServers may infer this from the endpoint the client submits requests to.\nCannot be updated.\nIn CamelCase.\nMore info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#types-kinds";
          type = (types.nullOr types.str);
        };
        "metadata" = mkOption {
          description = "Standard object's metadata. More info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#metadata";
          type = (types.nullOr (globalSubmoduleOf "io.k8s.apimachinery.pkg.apis.meta.v1.ObjectMeta"));
        };
        "spec" = mkOption {
          description = "OrphanSpec defines the desired state of the Longhorn orphaned data";
          type = (types.nullOr (submoduleOf "longhorn.io.v1beta2.OrphanSpec"));
        };
        "status" = mkOption {
          description = "OrphanStatus defines the observed state of the Longhorn orphaned data";
          type = (types.nullOr (submoduleOf "longhorn.io.v1beta2.OrphanStatus"));
        };
      };

      config = {
        "apiVersion" = mkOverride 1002 null;
        "kind" = mkOverride 1002 null;
        "metadata" = mkOverride 1002 null;
        "spec" = mkOverride 1002 null;
        "status" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.OrphanSpec" = {

      options = {
        "dataEngine" = mkOption {
          description = "The type of data engine for instance orphan.\nCan be \"v1\", \"v2\".";
          type = (
            types.nullOr (
              types.enum [
                "v1"
                "v2"
              ]
            )
          );
        };
        "nodeID" = mkOption {
          description = "The node ID on which the controller is responsible to reconcile this orphan CR.";
          type = (types.nullOr types.str);
        };
        "orphanType" = mkOption {
          description = "The type of the orphaned data.\nCan be \"replica\".";
          type = (types.nullOr types.str);
        };
        "parameters" = mkOption {
          description = "The parameters of the orphaned data";
          type = (types.nullOr (types.attrsOf types.str));
        };
      };

      config = {
        "dataEngine" = mkOverride 1002 null;
        "nodeID" = mkOverride 1002 null;
        "orphanType" = mkOverride 1002 null;
        "parameters" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.OrphanStatus" = {

      options = {
        "conditions" = mkOption {
          description = "";
          type = (types.nullOr (types.listOf (submoduleOf "longhorn.io.v1beta2.OrphanStatusConditions")));
        };
        "ownerID" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "conditions" = mkOverride 1002 null;
        "ownerID" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.OrphanStatusConditions" = {

      options = {
        "lastProbeTime" = mkOption {
          description = "Last time we probed the condition.";
          type = (types.nullOr types.str);
        };
        "lastTransitionTime" = mkOption {
          description = "Last time the condition transitioned from one status to another.";
          type = (types.nullOr types.str);
        };
        "message" = mkOption {
          description = "Human-readable message indicating details about last transition.";
          type = (types.nullOr types.str);
        };
        "reason" = mkOption {
          description = "Unique, one-word, CamelCase reason for the condition's last transition.";
          type = (types.nullOr types.str);
        };
        "status" = mkOption {
          description = "Status is the status of the condition.\nCan be True, False, Unknown.";
          type = (types.nullOr types.str);
        };
        "type" = mkOption {
          description = "Type is the type of the condition.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "lastProbeTime" = mkOverride 1002 null;
        "lastTransitionTime" = mkOverride 1002 null;
        "message" = mkOverride 1002 null;
        "reason" = mkOverride 1002 null;
        "status" = mkOverride 1002 null;
        "type" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.RecurringJob" = {

      options = {
        "apiVersion" = mkOption {
          description = "APIVersion defines the versioned schema of this representation of an object.\nServers should convert recognized schemas to the latest internal value, and\nmay reject unrecognized values.\nMore info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#resources";
          type = (types.nullOr types.str);
        };
        "kind" = mkOption {
          description = "Kind is a string value representing the REST resource this object represents.\nServers may infer this from the endpoint the client submits requests to.\nCannot be updated.\nIn CamelCase.\nMore info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#types-kinds";
          type = (types.nullOr types.str);
        };
        "metadata" = mkOption {
          description = "Standard object's metadata. More info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#metadata";
          type = (types.nullOr (globalSubmoduleOf "io.k8s.apimachinery.pkg.apis.meta.v1.ObjectMeta"));
        };
        "spec" = mkOption {
          description = "RecurringJobSpec defines the desired state of the Longhorn recurring job";
          type = (types.nullOr (submoduleOf "longhorn.io.v1beta2.RecurringJobSpec"));
        };
        "status" = mkOption {
          description = "RecurringJobStatus defines the observed state of the Longhorn recurring job";
          type = (types.nullOr (submoduleOf "longhorn.io.v1beta2.RecurringJobStatus"));
        };
      };

      config = {
        "apiVersion" = mkOverride 1002 null;
        "kind" = mkOverride 1002 null;
        "metadata" = mkOverride 1002 null;
        "spec" = mkOverride 1002 null;
        "status" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.RecurringJobSpec" = {

      options = {
        "concurrency" = mkOption {
          description = "The concurrency of taking the snapshot/backup.";
          type = (types.nullOr types.int);
        };
        "cron" = mkOption {
          description = "The cron setting.";
          type = (types.nullOr types.str);
        };
        "groups" = mkOption {
          description = "The recurring job group.";
          type = (types.nullOr (types.listOf types.str));
        };
        "labels" = mkOption {
          description = "The label of the snapshot/backup.";
          type = (types.nullOr (types.attrsOf types.str));
        };
        "name" = mkOption {
          description = "The recurring job name.";
          type = (types.nullOr types.str);
        };
        "parameters" = mkOption {
          description = "The parameters of the snapshot/backup.\nSupport parameters: \"full-backup-interval\", \"volume-backup-policy\".";
          type = (types.nullOr (types.attrsOf types.str));
        };
        "retain" = mkOption {
          description = "The retain count of the snapshot/backup.\nRetain represents the number of snapshots/backups to retain and only when the retention policy is \"count-based\".";
          type = (types.nullOr types.int);
        };
        "retainAge" = mkOption {
          description = "The retention age of the snapshot/backup, specified as a Go duration string,\nsuch as \"10m\", \"24h\", or \"8760h\". Note that Go durations have no day or year unit,\nso a day is \"24h\". Snapshots/backups older than this are cleaned up by the recurring job.\nOnly takes effect when the retention policy is \"age-based\".\nIf the retention policy is \"age-based\", this value is 0s, the recurring job will not start.";
          type = (types.nullOr types.str);
        };
        "retentionPolicy" = mkOption {
          description = "The retention policy that determines whether the recurring job cleans up\nsnapshots/backups based on their count or age. Can be \"count-based\" or\n\"age-based\". The two policies work independently: \"count-based\" (the default)\nretains the configured number of newest snapshots/backups and ignores\nRetainAge, while \"age-based\" retains snapshots/backups no older than RetainAge\nand ignores Retain.";
          type = (
            types.nullOr (
              types.enum [
                "count-based"
                "age-based"
              ]
            )
          );
        };
        "task" = mkOption {
          description = "The recurring job task.\nCan be \"snapshot\", \"snapshot-force-create\", \"snapshot-cleanup\", \"snapshot-delete\", \"backup\", \"backup-force-create\", \"filesystem-trim\" or \"system-backup\".";
          type = (
            types.nullOr (
              types.enum [
                "snapshot"
                "snapshot-force-create"
                "snapshot-cleanup"
                "snapshot-delete"
                "backup"
                "backup-force-create"
                "filesystem-trim"
                "system-backup"
              ]
            )
          );
        };
      };

      config = {
        "concurrency" = mkOverride 1002 null;
        "cron" = mkOverride 1002 null;
        "groups" = mkOverride 1002 null;
        "labels" = mkOverride 1002 null;
        "name" = mkOverride 1002 null;
        "parameters" = mkOverride 1002 null;
        "retain" = mkOverride 1002 null;
        "retainAge" = mkOverride 1002 null;
        "retentionPolicy" = mkOverride 1002 null;
        "task" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.RecurringJobStatus" = {

      options = {
        "conditions" = mkOption {
          description = "Records the outcome of the latest run of the recurring job.";
          type = (
            types.nullOr (types.listOf (submoduleOf "longhorn.io.v1beta2.RecurringJobStatusConditions"))
          );
        };
        "executionCount" = mkOption {
          description = "The number of jobs that have been triggered.";
          type = (types.nullOr types.int);
        };
        "ownerID" = mkOption {
          description = "The owner ID which is responsible to reconcile this recurring job CR.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "conditions" = mkOverride 1002 null;
        "executionCount" = mkOverride 1002 null;
        "ownerID" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.RecurringJobStatusConditions" = {

      options = {
        "lastProbeTime" = mkOption {
          description = "Last time we probed the condition.";
          type = (types.nullOr types.str);
        };
        "lastTransitionTime" = mkOption {
          description = "Last time the condition transitioned from one status to another.";
          type = (types.nullOr types.str);
        };
        "message" = mkOption {
          description = "Human-readable message indicating details about last transition.";
          type = (types.nullOr types.str);
        };
        "reason" = mkOption {
          description = "Unique, one-word, CamelCase reason for the condition's last transition.";
          type = (types.nullOr types.str);
        };
        "status" = mkOption {
          description = "Status is the status of the condition.\nCan be True, False, Unknown.";
          type = (types.nullOr types.str);
        };
        "type" = mkOption {
          description = "Type is the type of the condition.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "lastProbeTime" = mkOverride 1002 null;
        "lastTransitionTime" = mkOverride 1002 null;
        "message" = mkOverride 1002 null;
        "reason" = mkOverride 1002 null;
        "status" = mkOverride 1002 null;
        "type" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.Replica" = {

      options = {
        "apiVersion" = mkOption {
          description = "APIVersion defines the versioned schema of this representation of an object.\nServers should convert recognized schemas to the latest internal value, and\nmay reject unrecognized values.\nMore info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#resources";
          type = (types.nullOr types.str);
        };
        "kind" = mkOption {
          description = "Kind is a string value representing the REST resource this object represents.\nServers may infer this from the endpoint the client submits requests to.\nCannot be updated.\nIn CamelCase.\nMore info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#types-kinds";
          type = (types.nullOr types.str);
        };
        "metadata" = mkOption {
          description = "Standard object's metadata. More info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#metadata";
          type = (types.nullOr (globalSubmoduleOf "io.k8s.apimachinery.pkg.apis.meta.v1.ObjectMeta"));
        };
        "spec" = mkOption {
          description = "ReplicaSpec defines the desired state of the Longhorn replica";
          type = (types.nullOr (submoduleOf "longhorn.io.v1beta2.ReplicaSpec"));
        };
        "status" = mkOption {
          description = "ReplicaStatus defines the observed state of the Longhorn replica";
          type = (types.nullOr (submoduleOf "longhorn.io.v1beta2.ReplicaStatus"));
        };
      };

      config = {
        "apiVersion" = mkOverride 1002 null;
        "kind" = mkOverride 1002 null;
        "metadata" = mkOverride 1002 null;
        "spec" = mkOverride 1002 null;
        "status" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.ReplicaSpec" = {

      options = {
        "active" = mkOption {
          description = "";
          type = (types.nullOr types.bool);
        };
        "backingImage" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "dataDirectoryName" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "dataEngine" = mkOption {
          description = "";
          type = (
            types.nullOr (
              types.enum [
                "v1"
                "v2"
              ]
            )
          );
        };
        "desireState" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "diskID" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "diskPath" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "engineName" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "evictionRequested" = mkOption {
          description = "";
          type = (types.nullOr types.bool);
        };
        "failedAt" = mkOption {
          description = "FailedAt is set when a running replica fails or when a running engine is unable to use a replica for any reason.\nFailedAt indicates the time the failure occurred. When FailedAt is set, a replica is likely to have useful\n(though possibly stale) data. A replica with FailedAt set must be rebuilt from a non-failed replica (or it can\nbe used in a salvage if all replicas are failed). FailedAt is cleared before a rebuild or salvage. FailedAt may\nbe later than the corresponding entry in an engine's replicaTransitionTimeMap because it is set when the volume\ncontroller acknowledges the change.";
          type = (types.nullOr types.str);
        };
        "hardNodeAffinity" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "healthyAt" = mkOption {
          description = "HealthyAt is set the first time a replica becomes read/write in an engine after creation or rebuild. HealthyAt\nindicates the time the last successful rebuild occurred. When HealthyAt is set, a replica is likely to have\nuseful (though possibly stale) data. HealthyAt is cleared before a rebuild. HealthyAt may be later than the\ncorresponding entry in an engine's replicaTransitionTimeMap because it is set when the volume controller\nacknowledges the change.";
          type = (types.nullOr types.str);
        };
        "image" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "lastFailedAt" = mkOption {
          description = "LastFailedAt is always set at the same time as FailedAt. Unlike FailedAt, LastFailedAt is never cleared.\nLastFailedAt is not a reliable indicator of the state of a replica's data. For example, a replica with\nLastFailedAt may already be healthy and in use again. However, because it is never cleared, it can be compared to\nLastHealthyAt to help prevent dangerous replica deletion in some corner cases. LastFailedAt may be later than the\ncorresponding entry in an engine's replicaTransitionTimeMap because it is set when the volume controller\nacknowledges the change.";
          type = (types.nullOr types.str);
        };
        "lastHealthyAt" = mkOption {
          description = "LastHealthyAt is set every time a replica becomes read/write in an engine. Unlike HealthyAt, LastHealthyAt is\nnever cleared. LastHealthyAt is not a reliable indicator of the state of a replica's data. For example, a\nreplica with LastHealthyAt set may be in the middle of a rebuild. However, because it is never cleared, it can be\ncompared to LastFailedAt to help prevent dangerous replica deletion in some corner cases. LastHealthyAt may be\nlater than the corresponding entry in an engine's replicaTransitionTimeMap because it is set when the volume\ncontroller acknowledges the change.";
          type = (types.nullOr types.str);
        };
        "linkedCloneSrcReplicaName" = mkOption {
          description = "LinkedCloneSrcReplicaName is the name of the src replica this clone replica is parented to.\nImmutable once set. Non-empty only for linked-clone replicas.";
          type = (types.nullOr types.str);
        };
        "logRequested" = mkOption {
          description = "";
          type = (types.nullOr types.bool);
        };
        "migrationEngineName" = mkOption {
          description = "MigrationEngineName is indicating the migrating engine which current connected to this replica. This is only\nused for live migration of v2 data engine";
          type = (types.nullOr types.str);
        };
        "nodeID" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "rebuildRetryCount" = mkOption {
          description = "";
          type = (types.nullOr types.int);
        };
        "revisionCounterDisabled" = mkOption {
          description = "";
          type = (types.nullOr types.bool);
        };
        "salvageRequested" = mkOption {
          description = "";
          type = (types.nullOr types.bool);
        };
        "snapshotMaxCount" = mkOption {
          description = "";
          type = (types.nullOr types.int);
        };
        "snapshotMaxSize" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "unmapMarkDiskChainRemovedEnabled" = mkOption {
          description = "";
          type = (types.nullOr types.bool);
        };
        "volumeName" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "volumeSize" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "active" = mkOverride 1002 null;
        "backingImage" = mkOverride 1002 null;
        "dataDirectoryName" = mkOverride 1002 null;
        "dataEngine" = mkOverride 1002 null;
        "desireState" = mkOverride 1002 null;
        "diskID" = mkOverride 1002 null;
        "diskPath" = mkOverride 1002 null;
        "engineName" = mkOverride 1002 null;
        "evictionRequested" = mkOverride 1002 null;
        "failedAt" = mkOverride 1002 null;
        "hardNodeAffinity" = mkOverride 1002 null;
        "healthyAt" = mkOverride 1002 null;
        "image" = mkOverride 1002 null;
        "lastFailedAt" = mkOverride 1002 null;
        "lastHealthyAt" = mkOverride 1002 null;
        "linkedCloneSrcReplicaName" = mkOverride 1002 null;
        "logRequested" = mkOverride 1002 null;
        "migrationEngineName" = mkOverride 1002 null;
        "nodeID" = mkOverride 1002 null;
        "rebuildRetryCount" = mkOverride 1002 null;
        "revisionCounterDisabled" = mkOverride 1002 null;
        "salvageRequested" = mkOverride 1002 null;
        "snapshotMaxCount" = mkOverride 1002 null;
        "snapshotMaxSize" = mkOverride 1002 null;
        "unmapMarkDiskChainRemovedEnabled" = mkOverride 1002 null;
        "volumeName" = mkOverride 1002 null;
        "volumeSize" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.ReplicaStatus" = {

      options = {
        "conditions" = mkOption {
          description = "";
          type = (types.nullOr (types.listOf (submoduleOf "longhorn.io.v1beta2.ReplicaStatusConditions")));
        };
        "currentImage" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "currentState" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "instanceManagerName" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "ip" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "logFetched" = mkOption {
          description = "";
          type = (types.nullOr types.bool);
        };
        "ownerID" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "port" = mkOption {
          description = "";
          type = (types.nullOr types.int);
        };
        "salvageExecuted" = mkOption {
          description = "";
          type = (types.nullOr types.bool);
        };
        "started" = mkOption {
          description = "";
          type = (types.nullOr types.bool);
        };
        "starting" = mkOption {
          description = "";
          type = (types.nullOr types.bool);
        };
        "storageIP" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "ublkID" = mkOption {
          description = "";
          type = (types.nullOr types.int);
        };
        "uuid" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "conditions" = mkOverride 1002 null;
        "currentImage" = mkOverride 1002 null;
        "currentState" = mkOverride 1002 null;
        "instanceManagerName" = mkOverride 1002 null;
        "ip" = mkOverride 1002 null;
        "logFetched" = mkOverride 1002 null;
        "ownerID" = mkOverride 1002 null;
        "port" = mkOverride 1002 null;
        "salvageExecuted" = mkOverride 1002 null;
        "started" = mkOverride 1002 null;
        "starting" = mkOverride 1002 null;
        "storageIP" = mkOverride 1002 null;
        "ublkID" = mkOverride 1002 null;
        "uuid" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.ReplicaStatusConditions" = {

      options = {
        "lastProbeTime" = mkOption {
          description = "Last time we probed the condition.";
          type = (types.nullOr types.str);
        };
        "lastTransitionTime" = mkOption {
          description = "Last time the condition transitioned from one status to another.";
          type = (types.nullOr types.str);
        };
        "message" = mkOption {
          description = "Human-readable message indicating details about last transition.";
          type = (types.nullOr types.str);
        };
        "reason" = mkOption {
          description = "Unique, one-word, CamelCase reason for the condition's last transition.";
          type = (types.nullOr types.str);
        };
        "status" = mkOption {
          description = "Status is the status of the condition.\nCan be True, False, Unknown.";
          type = (types.nullOr types.str);
        };
        "type" = mkOption {
          description = "Type is the type of the condition.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "lastProbeTime" = mkOverride 1002 null;
        "lastTransitionTime" = mkOverride 1002 null;
        "message" = mkOverride 1002 null;
        "reason" = mkOverride 1002 null;
        "status" = mkOverride 1002 null;
        "type" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.Setting" = {

      options = {
        "apiVersion" = mkOption {
          description = "APIVersion defines the versioned schema of this representation of an object.\nServers should convert recognized schemas to the latest internal value, and\nmay reject unrecognized values.\nMore info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#resources";
          type = (types.nullOr types.str);
        };
        "kind" = mkOption {
          description = "Kind is a string value representing the REST resource this object represents.\nServers may infer this from the endpoint the client submits requests to.\nCannot be updated.\nIn CamelCase.\nMore info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#types-kinds";
          type = (types.nullOr types.str);
        };
        "metadata" = mkOption {
          description = "Standard object's metadata. More info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#metadata";
          type = (types.nullOr (globalSubmoduleOf "io.k8s.apimachinery.pkg.apis.meta.v1.ObjectMeta"));
        };
        "status" = mkOption {
          description = "The status of the setting.";
          type = (types.nullOr (submoduleOf "longhorn.io.v1beta2.SettingStatus"));
        };
        "value" = mkOption {
          description = "The value of the setting.\n- It can be a non-JSON formatted string that is applied to all the applicable data engines listed in the setting definition.\n- It can be a JSON formatted string that contains values for applicable data engines listed in the setting definition's Default.";
          type = types.str;
        };
      };

      config = {
        "apiVersion" = mkOverride 1002 null;
        "kind" = mkOverride 1002 null;
        "metadata" = mkOverride 1002 null;
        "status" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.SettingStatus" = {

      options = {
        "applied" = mkOption {
          description = "The setting is applied.";
          type = types.bool;
        };
      };

      config = { };

    };
    "longhorn.io.v1beta2.Shard" = {

      options = {
        "apiVersion" = mkOption {
          description = "APIVersion defines the versioned schema of this representation of an object.\nServers should convert recognized schemas to the latest internal value, and\nmay reject unrecognized values.\nMore info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#resources";
          type = (types.nullOr types.str);
        };
        "kind" = mkOption {
          description = "Kind is a string value representing the REST resource this object represents.\nServers may infer this from the endpoint the client submits requests to.\nCannot be updated.\nIn CamelCase.\nMore info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#types-kinds";
          type = (types.nullOr types.str);
        };
        "metadata" = mkOption {
          description = "Standard object's metadata. More info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#metadata";
          type = (types.nullOr (globalSubmoduleOf "io.k8s.apimachinery.pkg.apis.meta.v1.ObjectMeta"));
        };
        "spec" = mkOption {
          description = "ShardSpec defines the desired state of the Longhorn Shard";
          type = (types.nullOr (submoduleOf "longhorn.io.v1beta2.ShardSpec"));
        };
        "status" = mkOption {
          description = "ShardStatus defines the observed state of the Longhorn Shard";
          type = (types.nullOr (submoduleOf "longhorn.io.v1beta2.ShardStatus"));
        };
      };

      config = {
        "apiVersion" = mkOverride 1002 null;
        "kind" = mkOverride 1002 null;
        "metadata" = mkOverride 1002 null;
        "spec" = mkOverride 1002 null;
        "status" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.ShardGroup" = {

      options = {
        "apiVersion" = mkOption {
          description = "APIVersion defines the versioned schema of this representation of an object.\nServers should convert recognized schemas to the latest internal value, and\nmay reject unrecognized values.\nMore info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#resources";
          type = (types.nullOr types.str);
        };
        "kind" = mkOption {
          description = "Kind is a string value representing the REST resource this object represents.\nServers may infer this from the endpoint the client submits requests to.\nCannot be updated.\nIn CamelCase.\nMore info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#types-kinds";
          type = (types.nullOr types.str);
        };
        "metadata" = mkOption {
          description = "Standard object's metadata. More info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#metadata";
          type = (types.nullOr (globalSubmoduleOf "io.k8s.apimachinery.pkg.apis.meta.v1.ObjectMeta"));
        };
        "spec" = mkOption {
          description = "ShardGroupSpec defines the desired state of the Longhorn ShardGroup";
          type = (types.nullOr (submoduleOf "longhorn.io.v1beta2.ShardGroupSpec"));
        };
        "status" = mkOption {
          description = "ShardGroupStatus defines the observed state of the Longhorn ShardGroup";
          type = (types.nullOr (submoduleOf "longhorn.io.v1beta2.ShardGroupStatus"));
        };
      };

      config = {
        "apiVersion" = mkOverride 1002 null;
        "kind" = mkOverride 1002 null;
        "metadata" = mkOverride 1002 null;
        "spec" = mkOverride 1002 null;
        "status" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.ShardGroupSpec" = {

      options = {
        "creationSize" = mkOption {
          description = "CreationSize is the volume size in bytes when the lvstore is first\ncreated. The lvstore metadata region is sized from it and never grows,\nso in-place expansion is limited to EcLvstoreMaxGrowthFactor (10x) of\nthis size. Zero means the lvstore does not exist yet; the creation cap\napplies instead. Immutable once set.";
          type = (types.nullOr types.int);
        };
        "dataChunks" = mkOption {
          description = "DataChunks is the k parameter of the EC array. Immutable after creation.";
          type = (types.nullOr (types.withMinimum 1 types.int));
        };
        "nodeID" = mkOption {
          description = "NodeID identifies the node hosting the long-lived ShardGroup process that owns the\nEC volume's bdev_ec, lvol store, head lvol, and NVMe-oF export. It is typically equal\nto Engine.Spec.NodeID for engine-process co-location. The Volume controller is the\nsole writer and sets this field at first attach. NodeID is NOT cleared on volume\ndetach (the ShardGroup process keeps running across detach to preserve the lvstore\nand head lvol on the encoded shard blocks for fast re-attach); it only changes on\nengine-node failover or volume deletion.";
          type = (types.nullOr types.str);
        };
        "parityChunks" = mkOption {
          description = "ParityChunks is the m parameter of the EC array. The ShardGroup tolerates up to m\nsimultaneous shard failures. Immutable after creation.";
          type = (types.nullOr (types.withMinimum 1 types.int));
        };
        "stripSizeKB" = mkOption {
          description = "StripSizeKB is the EC chunk size in KiB. Must be a power of two in the range [4, 1024].\nImmutable after creation.";
          type = (types.nullOr (types.withMaximum 1024 (types.withMinimum 4 types.int)));
        };
        "volumeName" = mkOption {
          description = "VolumeName is the name of the owning Volume CR. Immutable after creation.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "creationSize" = mkOverride 1002 null;
        "dataChunks" = mkOverride 1002 null;
        "nodeID" = mkOverride 1002 null;
        "parityChunks" = mkOverride 1002 null;
        "stripSizeKB" = mkOverride 1002 null;
        "volumeName" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.ShardGroupStatus" = {

      options = {
        "conditions" = mkOption {
          description = "Conditions holds the latest observations of the ShardGroup's state, such as a\ndegraded read that returned EIO.";
          type = (types.nullOr (types.listOf (submoduleOf "longhorn.io.v1beta2.ShardGroupStatusConditions")));
        };
        "ecShardAddressMap" = mkOption {
          description = "ECShardAddressMap maps shard slot index (as string) to the NVMe-oF address (\"ip:port\")\nof each healthy shard instance (ShardStateNormal with a non-empty StorageIP and Port).\nIt is the base-bdev list for the ShardGroup process's EC array, and acts as the readiness\ngate (together with every Shard CR being in ShardStateNormal) before the ShardGroup\nprocess is provisioned.";
          type = (types.nullOr (types.attrsOf types.str));
        };
        "evictingSlots" = mkOption {
          description = "EvictingSlots is the ordered list of slot indices currently in the eviction\npipeline (old Shard CR deleted, replacement not yet rebuilt). Tracked in\nstatus so VolumeEvictionController can observe progress without annotation parsing.";
          type = (types.nullOr (types.listOf types.int));
        };
        "failedCount" = mkOption {
          description = "FailedCount is the number of slots currently in the failed state. Slots being replaced\n(ShardStateReplacing) are not counted; an active rebuild is tracked separately via\nRebuildInProgress.";
          type = (types.nullOr types.int);
        };
        "growInProgress" = mkOption {
          description = "GrowInProgress indicates whether a capacity expansion is currently running.";
          type = (types.nullOr types.bool);
        };
        "headLvolUUID" = mkOption {
          description = "HeadLvolUUID is the UUID of the head lvol on the ShardGroup-process-owned lvol\nstore. Surfaced for observability and debugging only.";
          type = (types.nullOr types.str);
        };
        "instanceManagerName" = mkOption {
          description = "InstanceManagerName is the InstanceManager currently hosting the ShardGroup process,\nset during provisioning and cleared on teardown. During a re-bind to a new node it may\nstill reference the previous InstanceManager until teardown completes, so consumers must\nvalidate it against Spec.NodeID before trusting the endpoint above.";
          type = (types.nullOr types.str);
        };
        "intentionalDeleteSlots" = mkOption {
          description = "IntentionalDeleteSlots is the list of slot indices whose old Shard CR was\ndeleted intentionally (admin kubectl delete, eviction, drain). The replacement\nShard CR's failure-recovery debounce is bypassed for these slots so the\nreplace+rebuild sequence runs immediately rather than after the full\nreplica-replenishment-wait-interval. Cleared once the replacement reaches\nShardStateNormal with StorageIP set, and defensively cleared on ShardGroup\nprocess re-bind.";
          type = (types.nullOr (types.listOf types.int));
        };
        "lvstoreUUID" = mkOption {
          description = "LvstoreUUID is reserved for the UUID of the lvol store created on bdev_ec inside the\nShardGroup process. It is currently unpopulated: the ShardGroup instance does not surface\nthe lvstore UUID over the instance-manager proto yet. Kept for forward-compatible\nobservability; not on the engine data path.";
          type = (types.nullOr types.str);
        };
        "nqn" = mkOption {
          description = "NQN is the NVMe-oF subsystem NQN of the ShardGroup process's exposed head lvol.";
          type = (types.nullOr types.str);
        };
        "ownerID" = mkOption {
          description = "OwnerID is the ID of the node that owns this ShardGroup.";
          type = (types.nullOr types.str);
        };
        "port" = mkOption {
          description = "Port is the NVMe-oF port allocated for the ShardGroup process's exposed head lvol.";
          type = (types.nullOr types.int);
        };
        "processState" = mkOption {
          description = "ProcessState is the runtime state of the ShardGroup process owned by this CR.";
          type = (types.nullOr types.str);
        };
        "rebuildInProgress" = mkOption {
          description = "RebuildInProgress indicates whether a background shard rebuild is currently running.";
          type = (types.nullOr types.bool);
        };
        "scrubInProgress" = mkOption {
          description = "ScrubInProgress indicates whether a background scrub is currently running.";
          type = (types.nullOr types.bool);
        };
        "shardRefs" = mkOption {
          description = "ShardRefs is an ordered list of Shard CR names, where the list index equals the EC slot index.";
          type = (types.nullOr (types.listOf types.str));
        };
        "state" = mkOption {
          description = "State is the aggregate health state of the EC array.";
          type = (
            types.nullOr (
              types.enum [
                "healthy"
                "degraded"
                "offline"
                "rebuilding"
                "growing"
                ""
              ]
            )
          );
        };
        "storageIP" = mkOption {
          description = "StorageIP is the storage-network IP of the InstanceManager pod hosting the ShardGroup\nprocess. Combined with Port and NQN, it forms the NVMe-oF endpoint that an EC volume's\nengine attaches to.";
          type = (types.nullOr types.str);
        };
        "wibDirtyRegion" = mkOption {
          description = "WIBDirtyRegion is the number of dirty WIB regions reported by the EC bdev.";
          type = (types.nullOr types.int);
        };
      };

      config = {
        "conditions" = mkOverride 1002 null;
        "ecShardAddressMap" = mkOverride 1002 null;
        "evictingSlots" = mkOverride 1002 null;
        "failedCount" = mkOverride 1002 null;
        "growInProgress" = mkOverride 1002 null;
        "headLvolUUID" = mkOverride 1002 null;
        "instanceManagerName" = mkOverride 1002 null;
        "intentionalDeleteSlots" = mkOverride 1002 null;
        "lvstoreUUID" = mkOverride 1002 null;
        "nqn" = mkOverride 1002 null;
        "ownerID" = mkOverride 1002 null;
        "port" = mkOverride 1002 null;
        "processState" = mkOverride 1002 null;
        "rebuildInProgress" = mkOverride 1002 null;
        "scrubInProgress" = mkOverride 1002 null;
        "shardRefs" = mkOverride 1002 null;
        "state" = mkOverride 1002 null;
        "storageIP" = mkOverride 1002 null;
        "wibDirtyRegion" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.ShardGroupStatusConditions" = {

      options = {
        "lastProbeTime" = mkOption {
          description = "Last time we probed the condition.";
          type = (types.nullOr types.str);
        };
        "lastTransitionTime" = mkOption {
          description = "Last time the condition transitioned from one status to another.";
          type = (types.nullOr types.str);
        };
        "message" = mkOption {
          description = "Human-readable message indicating details about last transition.";
          type = (types.nullOr types.str);
        };
        "reason" = mkOption {
          description = "Unique, one-word, CamelCase reason for the condition's last transition.";
          type = (types.nullOr types.str);
        };
        "status" = mkOption {
          description = "Status is the status of the condition.\nCan be True, False, Unknown.";
          type = (types.nullOr types.str);
        };
        "type" = mkOption {
          description = "Type is the type of the condition.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "lastProbeTime" = mkOverride 1002 null;
        "lastTransitionTime" = mkOverride 1002 null;
        "message" = mkOverride 1002 null;
        "reason" = mkOverride 1002 null;
        "status" = mkOverride 1002 null;
        "type" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.ShardSpec" = {

      options = {
        "diskPath" = mkOption {
          description = "DiskPath is the path of the disk that hosts the shard lvol.";
          type = (types.nullOr types.str);
        };
        "diskUUID" = mkOption {
          description = "DiskUUID is the UUID of the disk that hosts the shard lvol.";
          type = (types.nullOr types.str);
        };
        "evictionRequested" = mkOption {
          description = "EvictionRequested indicates this shard should be relocated to a different node or disk.\nSet by the node controller when the shard's node is being drained or its disk is evicted.";
          type = (types.nullOr types.bool);
        };
        "nodeID" = mkOption {
          description = "NodeID is the node where this shard's lvol resides and its NVMe-oF target runs.";
          type = (types.nullOr types.str);
        };
        "shardGroupName" = mkOption {
          description = "ShardGroupName is the name of the owning ShardGroup CR. Immutable after creation.";
          type = (types.nullOr types.str);
        };
        "size" = mkOption {
          description = "Size is the shard lvol size in bytes. Set by the ShardGroup controller at creation time\nand used for idempotent reconciliation.";
          type = (types.nullOr types.str);
        };
        "slotIndex" = mkOption {
          description = "SlotIndex is the zero-based position of this shard in the EC base-bdev array.\nDetermines the shard's role: indices 0..k-1 are DATA, k..k+m-1 are PARITY.\nImmutable after creation.";
          type = (types.nullOr (types.withMinimum 0 types.int));
        };
      };

      config = {
        "diskPath" = mkOverride 1002 null;
        "diskUUID" = mkOverride 1002 null;
        "evictionRequested" = mkOverride 1002 null;
        "nodeID" = mkOverride 1002 null;
        "shardGroupName" = mkOverride 1002 null;
        "size" = mkOverride 1002 null;
        "slotIndex" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.ShardStatus" = {

      options = {
        "lastFailureTimestamp" = mkOption {
          description = "LastFailureTimestamp is the RFC3339 timestamp of the most recent shard failure.";
          type = (types.nullOr types.str);
        };
        "ownerID" = mkOption {
          description = "OwnerID is the ID of the node that owns this Shard.";
          type = (types.nullOr types.str);
        };
        "port" = mkOption {
          description = "Port is the NVMe-oF port of the shard's target export.";
          type = (types.nullOr types.int);
        };
        "rebuildProgress" = mkOption {
          description = "RebuildProgress is the rebuild completion percentage (0-100).";
          type = (types.nullOr types.int);
        };
        "replaceTriggered" = mkOption {
          description = "ReplaceTriggered is set to true after shard replacement has been initiated, to prevent\nre-issuing the replace command on subsequent cycles while SPDK advances the slot state.\nCleared when the slot state transitions away from Failed.";
          type = (types.nullOr types.bool);
        };
        "role" = mkOption {
          description = "Role is the EC role of this slot (data or parity). Derived from SlotIndex and the parent\nShardGroup's DataChunks; stored here for informational purposes only.";
          type = (
            types.nullOr (
              types.enum [
                "data"
                "parity"
                ""
              ]
            )
          );
        };
        "state" = mkOption {
          description = "State is the health state of this EC shard slot.";
          type = (
            types.nullOr (
              types.enum [
                "normal"
                "failed"
                "replacing"
                ""
              ]
            )
          );
        };
        "storageIP" = mkOption {
          description = "StorageIP is the IP address of the NVMe-oF target exported by the shard's InstanceManager.\nPopulated after the shard instance is running.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "lastFailureTimestamp" = mkOverride 1002 null;
        "ownerID" = mkOverride 1002 null;
        "port" = mkOverride 1002 null;
        "rebuildProgress" = mkOverride 1002 null;
        "replaceTriggered" = mkOverride 1002 null;
        "role" = mkOverride 1002 null;
        "state" = mkOverride 1002 null;
        "storageIP" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.ShareManager" = {

      options = {
        "apiVersion" = mkOption {
          description = "APIVersion defines the versioned schema of this representation of an object.\nServers should convert recognized schemas to the latest internal value, and\nmay reject unrecognized values.\nMore info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#resources";
          type = (types.nullOr types.str);
        };
        "kind" = mkOption {
          description = "Kind is a string value representing the REST resource this object represents.\nServers may infer this from the endpoint the client submits requests to.\nCannot be updated.\nIn CamelCase.\nMore info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#types-kinds";
          type = (types.nullOr types.str);
        };
        "metadata" = mkOption {
          description = "Standard object's metadata. More info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#metadata";
          type = (types.nullOr (globalSubmoduleOf "io.k8s.apimachinery.pkg.apis.meta.v1.ObjectMeta"));
        };
        "spec" = mkOption {
          description = "ShareManagerSpec defines the desired state of the Longhorn share manager";
          type = (types.nullOr (submoduleOf "longhorn.io.v1beta2.ShareManagerSpec"));
        };
        "status" = mkOption {
          description = "ShareManagerStatus defines the observed state of the Longhorn share manager";
          type = (types.nullOr (submoduleOf "longhorn.io.v1beta2.ShareManagerStatus"));
        };
      };

      config = {
        "apiVersion" = mkOverride 1002 null;
        "kind" = mkOverride 1002 null;
        "metadata" = mkOverride 1002 null;
        "spec" = mkOverride 1002 null;
        "status" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.ShareManagerSpec" = {

      options = {
        "image" = mkOption {
          description = "Share manager image used for creating a share manager pod";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "image" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.ShareManagerStatus" = {

      options = {
        "currentImage" = mkOption {
          description = "The image currently used by the share manager pod";
          type = (types.nullOr types.str);
        };
        "endpoint" = mkOption {
          description = "NFS endpoint that can access the mounted filesystem of the volume";
          type = (types.nullOr types.str);
        };
        "ownerID" = mkOption {
          description = "The node ID on which the controller is responsible to reconcile this share manager resource";
          type = (types.nullOr types.str);
        };
        "state" = mkOption {
          description = "The state of the share manager resource";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "currentImage" = mkOverride 1002 null;
        "endpoint" = mkOverride 1002 null;
        "ownerID" = mkOverride 1002 null;
        "state" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.Snapshot" = {

      options = {
        "apiVersion" = mkOption {
          description = "APIVersion defines the versioned schema of this representation of an object.\nServers should convert recognized schemas to the latest internal value, and\nmay reject unrecognized values.\nMore info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#resources";
          type = (types.nullOr types.str);
        };
        "kind" = mkOption {
          description = "Kind is a string value representing the REST resource this object represents.\nServers may infer this from the endpoint the client submits requests to.\nCannot be updated.\nIn CamelCase.\nMore info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#types-kinds";
          type = (types.nullOr types.str);
        };
        "metadata" = mkOption {
          description = "Standard object's metadata. More info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#metadata";
          type = (types.nullOr (globalSubmoduleOf "io.k8s.apimachinery.pkg.apis.meta.v1.ObjectMeta"));
        };
        "spec" = mkOption {
          description = "SnapshotSpec defines the desired state of Longhorn Snapshot";
          type = (types.nullOr (submoduleOf "longhorn.io.v1beta2.SnapshotSpec"));
        };
        "status" = mkOption {
          description = "SnapshotStatus defines the observed state of Longhorn Snapshot";
          type = (types.nullOr (submoduleOf "longhorn.io.v1beta2.SnapshotStatus"));
        };
      };

      config = {
        "apiVersion" = mkOverride 1002 null;
        "kind" = mkOverride 1002 null;
        "metadata" = mkOverride 1002 null;
        "spec" = mkOverride 1002 null;
        "status" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.SnapshotGroup" = {

      options = {
        "apiVersion" = mkOption {
          description = "APIVersion defines the versioned schema of this representation of an object.\nServers should convert recognized schemas to the latest internal value, and\nmay reject unrecognized values.\nMore info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#resources";
          type = (types.nullOr types.str);
        };
        "kind" = mkOption {
          description = "Kind is a string value representing the REST resource this object represents.\nServers may infer this from the endpoint the client submits requests to.\nCannot be updated.\nIn CamelCase.\nMore info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#types-kinds";
          type = (types.nullOr types.str);
        };
        "metadata" = mkOption {
          description = "Standard object's metadata. More info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#metadata";
          type = (types.nullOr (globalSubmoduleOf "io.k8s.apimachinery.pkg.apis.meta.v1.ObjectMeta"));
        };
        "spec" = mkOption {
          description = "SnapshotGroupSpec defines the desired state of the Longhorn SnapshotGroup.\nThe whole spec is immutable after creation: a group is a point-in-time\nrequest, so changing members later has no meaning.";
          type = (types.nullOr (submoduleOf "longhorn.io.v1beta2.SnapshotGroupSpec"));
        };
        "status" = mkOption {
          description = "SnapshotGroupStatus defines the observed state of the Longhorn SnapshotGroup";
          type = (types.nullOr (submoduleOf "longhorn.io.v1beta2.SnapshotGroupStatus"));
        };
      };

      config = {
        "apiVersion" = mkOverride 1002 null;
        "kind" = mkOverride 1002 null;
        "metadata" = mkOverride 1002 null;
        "spec" = mkOverride 1002 null;
        "status" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.SnapshotGroupSpec" = {

      options = {
        "deadlineSeconds" = mkOption {
          description = "DeadlineSeconds is the deadline for taking every member snapshot,\nmeasured from the group's metadata.creationTimestamp. When the field is\nomitted, the CRD default applies. Go clients cannot omit the field: an\nunset field arrives as 0, and the mutating webhook replaces the 0 with\nthe default.";
          type = (types.nullOr (types.withMaximum 3600 (types.withMinimum 10 types.int)));
        };
        "labels" = mkOption {
          description = "Labels are engine snapshot labels applied to every member (Snapshot\nspec.labels). They are not visible to Kubernetes label selectors.\nReserved recurring-job label keys are rejected at admission.";
          type = (types.nullOr (types.attrsOf types.str));
        };
        "members" = mkOption {
          description = "Members is the fixed member set, resolved from Volumes or VolumeSelector\nand stamped by the mutating webhook at admission. It may not be set by\nthe user.";
          type = (types.nullOr (types.listOf (submoduleOf "longhorn.io.v1beta2.SnapshotGroupSpecMembers")));
        };
        "volumeSelector" = mkOption {
          description = "VolumeSelector selects the member volumes by their labels. Exactly one of\nVolumes or VolumeSelector may be set at creation.";
          type = (types.nullOr (submoduleOf "longhorn.io.v1beta2.SnapshotGroupSpecVolumeSelector"));
        };
        "volumes" = mkOption {
          description = "Volumes explicitly lists the member volumes. Exactly one of Volumes or\nVolumeSelector may be set at creation; the mutating webhook resolves the\nselection into Members at admission.";
          type = (types.nullOr (types.listOf types.str));
        };
      };

      config = {
        "deadlineSeconds" = mkOverride 1002 null;
        "labels" = mkOverride 1002 null;
        "members" = mkOverride 1002 null;
        "volumeSelector" = mkOverride 1002 null;
        "volumes" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.SnapshotGroupSpecMembers" = {

      options = {
        "snapshotName" = mkOption {
          description = "";
          type = types.str;
        };
        "volumeName" = mkOption {
          description = "";
          type = types.str;
        };
      };

      config = { };

    };
    "longhorn.io.v1beta2.SnapshotGroupSpecVolumeSelector" = {

      options = {
        "matchExpressions" = mkOption {
          description = "matchExpressions is a list of label selector requirements. The requirements are ANDed.";
          type = (
            types.nullOr (
              types.listOf (submoduleOf "longhorn.io.v1beta2.SnapshotGroupSpecVolumeSelectorMatchExpressions")
            )
          );
        };
        "matchLabels" = mkOption {
          description = "matchLabels is a map of {key,value} pairs. A single {key,value} in the matchLabels\nmap is equivalent to an element of matchExpressions, whose key field is \"key\", the\noperator is \"In\", and the values array contains only \"value\". The requirements are ANDed.";
          type = (types.nullOr (types.attrsOf types.str));
        };
      };

      config = {
        "matchExpressions" = mkOverride 1002 null;
        "matchLabels" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.SnapshotGroupSpecVolumeSelectorMatchExpressions" = {

      options = {
        "key" = mkOption {
          description = "key is the label key that the selector applies to.";
          type = types.str;
        };
        "operator" = mkOption {
          description = "operator represents a key's relationship to a set of values.\nValid operators are In, NotIn, Exists and DoesNotExist.";
          type = types.str;
        };
        "values" = mkOption {
          description = "values is an array of string values. If the operator is In or NotIn,\nthe values array must be non-empty. If the operator is Exists or DoesNotExist,\nthe values array must be empty. This array is replaced during a strategic\nmerge patch.";
          type = (types.nullOr (types.listOf types.str));
        };
      };

      config = {
        "values" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.SnapshotGroupStatus" = {

      options = {
        "conditions" = mkOption {
          description = "Conditions holds the latest observations of the SnapshotGroup's state,\nsuch as Degraded.";
          type = (
            types.nullOr (types.listOf (submoduleOf "longhorn.io.v1beta2.SnapshotGroupStatusConditions"))
          );
        };
        "creationTime" = mkOption {
          description = "CreationTime is the latest member creation time, set when the group\nbecomes Ready.";
          type = (types.nullOr types.str);
        };
        "error" = mkOption {
          description = "Error is set when the group fails (deadline, name collision).";
          type = (types.nullOr types.str);
        };
        "members" = mkOption {
          description = "Members is the observed state of every member, one entry per spec\nmember. It is the primary debugging signal: each entry carries the\nmember's last error and creation time.";
          type = (types.nullOr (types.listOf (submoduleOf "longhorn.io.v1beta2.SnapshotGroupStatusMembers")));
        };
        "ownerID" = mkOption {
          description = "OwnerID is the ID of the node that owns this SnapshotGroup.";
          type = (types.nullOr types.str);
        };
        "phase" = mkOption {
          description = "Phase is the lifecycle phase: empty until the first reconcile, then\nInProgress -> Ready | Failed.";
          type = (
            types.nullOr (
              types.enum [
                "InProgress"
                "Ready"
                "Failed"
                ""
              ]
            )
          );
        };
        "readyToUse" = mkOption {
          description = "ReadyToUse is true when the group is Ready and every member snapshot\nis still individually ready: group readiness is the AND of member\nreadiness, following the Kubernetes VolumeGroupSnapshot convention. It\ndrops to false when a member is lost or unusable after Ready and\nrecovers once every member is whole again; the Degraded condition\ncarries the per-member detail. A failed, partial, or empty group is\nnever reported ready.";
          type = (types.nullOr types.bool);
        };
      };

      config = {
        "conditions" = mkOverride 1002 null;
        "creationTime" = mkOverride 1002 null;
        "error" = mkOverride 1002 null;
        "members" = mkOverride 1002 null;
        "ownerID" = mkOverride 1002 null;
        "phase" = mkOverride 1002 null;
        "readyToUse" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.SnapshotGroupStatusConditions" = {

      options = {
        "lastProbeTime" = mkOption {
          description = "Last time we probed the condition.";
          type = (types.nullOr types.str);
        };
        "lastTransitionTime" = mkOption {
          description = "Last time the condition transitioned from one status to another.";
          type = (types.nullOr types.str);
        };
        "message" = mkOption {
          description = "Human-readable message indicating details about last transition.";
          type = (types.nullOr types.str);
        };
        "reason" = mkOption {
          description = "Unique, one-word, CamelCase reason for the condition's last transition.";
          type = (types.nullOr types.str);
        };
        "status" = mkOption {
          description = "Status is the status of the condition.\nCan be True, False, Unknown.";
          type = (types.nullOr types.str);
        };
        "type" = mkOption {
          description = "Type is the type of the condition.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "lastProbeTime" = mkOverride 1002 null;
        "lastTransitionTime" = mkOverride 1002 null;
        "message" = mkOverride 1002 null;
        "reason" = mkOverride 1002 null;
        "status" = mkOverride 1002 null;
        "type" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.SnapshotGroupStatusMembers" = {

      options = {
        "creationTime" = mkOption {
          description = "CreationTime is the engine snapshot creation time, mirrored from the\nmember Snapshot. It is kept when the member is later lost.";
          type = (types.nullOr types.str);
        };
        "error" = mkOption {
          description = "Error is the last member error. A member Snapshot CR that disappeared\nafter the group became Ready is recorded with the synthetic error\n\"member snapshot deleted\"; an unusable member keeps its own mirrored\nerror.";
          type = (types.nullOr types.str);
        };
        "readyToUse" = mkOption {
          description = "ReadyToUse mirrors the member Snapshot while the group is InProgress.\nAfter the group is Ready, a member later deleted or unusable is recorded\nhere as false: member entries always tell the per-member truth.";
          type = (types.nullOr types.bool);
        };
        "snapshotName" = mkOption {
          description = "";
          type = types.str;
        };
        "volumeName" = mkOption {
          description = "";
          type = types.str;
        };
      };

      config = {
        "creationTime" = mkOverride 1002 null;
        "error" = mkOverride 1002 null;
        "readyToUse" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.SnapshotSpec" = {

      options = {
        "createSnapshot" = mkOption {
          description = "require creating a new snapshot";
          type = (types.nullOr types.bool);
        };
        "labels" = mkOption {
          description = "The labels of snapshot";
          type = (types.nullOr (types.attrsOf types.str));
        };
        "volume" = mkOption {
          description = "the volume that this snapshot belongs to.\nThis field is immutable after creation.";
          type = types.str;
        };
      };

      config = {
        "createSnapshot" = mkOverride 1002 null;
        "labels" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.SnapshotStatus" = {

      options = {
        "checksum" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "checksumCalculatedAt" = mkOption {
          description = "ChecksumCalculatedAt is the RFC3339 timestamp indicating when the checksum\nfor this snapshot was last calculated or updated.";
          type = (types.nullOr types.str);
        };
        "children" = mkOption {
          description = "";
          type = (types.nullOr (types.attrsOf types.bool));
        };
        "creationTime" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "error" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "labels" = mkOption {
          description = "";
          type = (types.nullOr (types.attrsOf types.str));
        };
        "markRemoved" = mkOption {
          description = "";
          type = (types.nullOr types.bool);
        };
        "ownerID" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "parent" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "readyToUse" = mkOption {
          description = "";
          type = (types.nullOr types.bool);
        };
        "requestedTime" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "restoreSize" = mkOption {
          description = "";
          type = (types.nullOr types.int);
        };
        "size" = mkOption {
          description = "";
          type = (types.nullOr types.int);
        };
        "userCreated" = mkOption {
          description = "";
          type = (types.nullOr types.bool);
        };
      };

      config = {
        "checksum" = mkOverride 1002 null;
        "checksumCalculatedAt" = mkOverride 1002 null;
        "children" = mkOverride 1002 null;
        "creationTime" = mkOverride 1002 null;
        "error" = mkOverride 1002 null;
        "labels" = mkOverride 1002 null;
        "markRemoved" = mkOverride 1002 null;
        "ownerID" = mkOverride 1002 null;
        "parent" = mkOverride 1002 null;
        "readyToUse" = mkOverride 1002 null;
        "requestedTime" = mkOverride 1002 null;
        "restoreSize" = mkOverride 1002 null;
        "size" = mkOverride 1002 null;
        "userCreated" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.SupportBundle" = {

      options = {
        "apiVersion" = mkOption {
          description = "APIVersion defines the versioned schema of this representation of an object.\nServers should convert recognized schemas to the latest internal value, and\nmay reject unrecognized values.\nMore info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#resources";
          type = (types.nullOr types.str);
        };
        "kind" = mkOption {
          description = "Kind is a string value representing the REST resource this object represents.\nServers may infer this from the endpoint the client submits requests to.\nCannot be updated.\nIn CamelCase.\nMore info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#types-kinds";
          type = (types.nullOr types.str);
        };
        "metadata" = mkOption {
          description = "Standard object's metadata. More info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#metadata";
          type = (types.nullOr (globalSubmoduleOf "io.k8s.apimachinery.pkg.apis.meta.v1.ObjectMeta"));
        };
        "spec" = mkOption {
          description = "SupportBundleSpec defines the desired state of the Longhorn SupportBundle";
          type = (types.nullOr (submoduleOf "longhorn.io.v1beta2.SupportBundleSpec"));
        };
        "status" = mkOption {
          description = "SupportBundleStatus defines the observed state of the Longhorn SupportBundle";
          type = (types.nullOr (submoduleOf "longhorn.io.v1beta2.SupportBundleStatus"));
        };
      };

      config = {
        "apiVersion" = mkOverride 1002 null;
        "kind" = mkOverride 1002 null;
        "metadata" = mkOverride 1002 null;
        "spec" = mkOverride 1002 null;
        "status" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.SupportBundleSpec" = {

      options = {
        "description" = mkOption {
          description = "A brief description of the issue";
          type = types.str;
        };
        "issueURL" = mkOption {
          description = "The issue URL";
          type = (types.nullOr types.str);
        };
        "nodeID" = mkOption {
          description = "The preferred responsible controller node ID.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "issueURL" = mkOverride 1002 null;
        "nodeID" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.SupportBundleStatus" = {

      options = {
        "conditions" = mkOption {
          description = "";
          type = (
            types.nullOr (types.listOf (submoduleOf "longhorn.io.v1beta2.SupportBundleStatusConditions"))
          );
        };
        "filename" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "filesize" = mkOption {
          description = "";
          type = (types.nullOr types.int);
        };
        "image" = mkOption {
          description = "The support bundle manager image";
          type = (types.nullOr types.str);
        };
        "managerIP" = mkOption {
          description = "The support bundle manager IP";
          type = (types.nullOr types.str);
        };
        "ownerID" = mkOption {
          description = "The current responsible controller node ID";
          type = (types.nullOr types.str);
        };
        "progress" = mkOption {
          description = "";
          type = (types.nullOr types.int);
        };
        "state" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "conditions" = mkOverride 1002 null;
        "filename" = mkOverride 1002 null;
        "filesize" = mkOverride 1002 null;
        "image" = mkOverride 1002 null;
        "managerIP" = mkOverride 1002 null;
        "ownerID" = mkOverride 1002 null;
        "progress" = mkOverride 1002 null;
        "state" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.SupportBundleStatusConditions" = {

      options = {
        "lastProbeTime" = mkOption {
          description = "Last time we probed the condition.";
          type = (types.nullOr types.str);
        };
        "lastTransitionTime" = mkOption {
          description = "Last time the condition transitioned from one status to another.";
          type = (types.nullOr types.str);
        };
        "message" = mkOption {
          description = "Human-readable message indicating details about last transition.";
          type = (types.nullOr types.str);
        };
        "reason" = mkOption {
          description = "Unique, one-word, CamelCase reason for the condition's last transition.";
          type = (types.nullOr types.str);
        };
        "status" = mkOption {
          description = "Status is the status of the condition.\nCan be True, False, Unknown.";
          type = (types.nullOr types.str);
        };
        "type" = mkOption {
          description = "Type is the type of the condition.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "lastProbeTime" = mkOverride 1002 null;
        "lastTransitionTime" = mkOverride 1002 null;
        "message" = mkOverride 1002 null;
        "reason" = mkOverride 1002 null;
        "status" = mkOverride 1002 null;
        "type" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.SystemBackup" = {

      options = {
        "apiVersion" = mkOption {
          description = "APIVersion defines the versioned schema of this representation of an object.\nServers should convert recognized schemas to the latest internal value, and\nmay reject unrecognized values.\nMore info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#resources";
          type = (types.nullOr types.str);
        };
        "kind" = mkOption {
          description = "Kind is a string value representing the REST resource this object represents.\nServers may infer this from the endpoint the client submits requests to.\nCannot be updated.\nIn CamelCase.\nMore info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#types-kinds";
          type = (types.nullOr types.str);
        };
        "metadata" = mkOption {
          description = "Standard object's metadata. More info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#metadata";
          type = (types.nullOr (globalSubmoduleOf "io.k8s.apimachinery.pkg.apis.meta.v1.ObjectMeta"));
        };
        "spec" = mkOption {
          description = "SystemBackupSpec defines the desired state of the Longhorn SystemBackup";
          type = (types.nullOr (submoduleOf "longhorn.io.v1beta2.SystemBackupSpec"));
        };
        "status" = mkOption {
          description = "SystemBackupStatus defines the observed state of the Longhorn SystemBackup";
          type = (types.nullOr (submoduleOf "longhorn.io.v1beta2.SystemBackupStatus"));
        };
      };

      config = {
        "apiVersion" = mkOverride 1002 null;
        "kind" = mkOverride 1002 null;
        "metadata" = mkOverride 1002 null;
        "spec" = mkOverride 1002 null;
        "status" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.SystemBackupSpec" = {

      options = {
        "volumeBackupPolicy" = mkOption {
          description = "The create volume backup policy\nCan be \"if-not-present\", \"always\" or \"disabled\"";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "volumeBackupPolicy" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.SystemBackupStatus" = {

      options = {
        "conditions" = mkOption {
          description = "";
          type = (
            types.nullOr (types.listOf (submoduleOf "longhorn.io.v1beta2.SystemBackupStatusConditions"))
          );
        };
        "createdAt" = mkOption {
          description = "The system backup creation time.";
          type = (types.nullOr types.str);
        };
        "gitCommit" = mkOption {
          description = "The saved Longhorn manager git commit.";
          type = (types.nullOr types.str);
        };
        "lastSyncedAt" = mkOption {
          description = "The last time that the system backup was synced into the cluster.";
          type = (types.nullOr types.str);
        };
        "managerImage" = mkOption {
          description = "The saved manager image.";
          type = (types.nullOr types.str);
        };
        "ownerID" = mkOption {
          description = "The node ID of the responsible controller to reconcile this SystemBackup.";
          type = (types.nullOr types.str);
        };
        "state" = mkOption {
          description = "The system backup state.";
          type = (types.nullOr types.str);
        };
        "version" = mkOption {
          description = "The saved Longhorn version.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "conditions" = mkOverride 1002 null;
        "createdAt" = mkOverride 1002 null;
        "gitCommit" = mkOverride 1002 null;
        "lastSyncedAt" = mkOverride 1002 null;
        "managerImage" = mkOverride 1002 null;
        "ownerID" = mkOverride 1002 null;
        "state" = mkOverride 1002 null;
        "version" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.SystemBackupStatusConditions" = {

      options = {
        "lastProbeTime" = mkOption {
          description = "Last time we probed the condition.";
          type = (types.nullOr types.str);
        };
        "lastTransitionTime" = mkOption {
          description = "Last time the condition transitioned from one status to another.";
          type = (types.nullOr types.str);
        };
        "message" = mkOption {
          description = "Human-readable message indicating details about last transition.";
          type = (types.nullOr types.str);
        };
        "reason" = mkOption {
          description = "Unique, one-word, CamelCase reason for the condition's last transition.";
          type = (types.nullOr types.str);
        };
        "status" = mkOption {
          description = "Status is the status of the condition.\nCan be True, False, Unknown.";
          type = (types.nullOr types.str);
        };
        "type" = mkOption {
          description = "Type is the type of the condition.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "lastProbeTime" = mkOverride 1002 null;
        "lastTransitionTime" = mkOverride 1002 null;
        "message" = mkOverride 1002 null;
        "reason" = mkOverride 1002 null;
        "status" = mkOverride 1002 null;
        "type" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.SystemRestore" = {

      options = {
        "apiVersion" = mkOption {
          description = "APIVersion defines the versioned schema of this representation of an object.\nServers should convert recognized schemas to the latest internal value, and\nmay reject unrecognized values.\nMore info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#resources";
          type = (types.nullOr types.str);
        };
        "kind" = mkOption {
          description = "Kind is a string value representing the REST resource this object represents.\nServers may infer this from the endpoint the client submits requests to.\nCannot be updated.\nIn CamelCase.\nMore info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#types-kinds";
          type = (types.nullOr types.str);
        };
        "metadata" = mkOption {
          description = "Standard object's metadata. More info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#metadata";
          type = (types.nullOr (globalSubmoduleOf "io.k8s.apimachinery.pkg.apis.meta.v1.ObjectMeta"));
        };
        "spec" = mkOption {
          description = "SystemRestoreSpec defines the desired state of the Longhorn SystemRestore";
          type = (types.nullOr (submoduleOf "longhorn.io.v1beta2.SystemRestoreSpec"));
        };
        "status" = mkOption {
          description = "SystemRestoreStatus defines the observed state of the Longhorn SystemRestore";
          type = (types.nullOr (submoduleOf "longhorn.io.v1beta2.SystemRestoreStatus"));
        };
      };

      config = {
        "apiVersion" = mkOverride 1002 null;
        "kind" = mkOverride 1002 null;
        "metadata" = mkOverride 1002 null;
        "spec" = mkOverride 1002 null;
        "status" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.SystemRestoreSpec" = {

      options = {
        "systemBackup" = mkOption {
          description = "The system backup name in the object store.";
          type = types.str;
        };
      };

      config = { };

    };
    "longhorn.io.v1beta2.SystemRestoreStatus" = {

      options = {
        "conditions" = mkOption {
          description = "";
          type = (
            types.nullOr (types.listOf (submoduleOf "longhorn.io.v1beta2.SystemRestoreStatusConditions"))
          );
        };
        "ownerID" = mkOption {
          description = "The node ID of the responsible controller to reconcile this SystemRestore.";
          type = (types.nullOr types.str);
        };
        "sourceURL" = mkOption {
          description = "The source system backup URL.";
          type = (types.nullOr types.str);
        };
        "state" = mkOption {
          description = "The system restore state.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "conditions" = mkOverride 1002 null;
        "ownerID" = mkOverride 1002 null;
        "sourceURL" = mkOverride 1002 null;
        "state" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.SystemRestoreStatusConditions" = {

      options = {
        "lastProbeTime" = mkOption {
          description = "Last time we probed the condition.";
          type = (types.nullOr types.str);
        };
        "lastTransitionTime" = mkOption {
          description = "Last time the condition transitioned from one status to another.";
          type = (types.nullOr types.str);
        };
        "message" = mkOption {
          description = "Human-readable message indicating details about last transition.";
          type = (types.nullOr types.str);
        };
        "reason" = mkOption {
          description = "Unique, one-word, CamelCase reason for the condition's last transition.";
          type = (types.nullOr types.str);
        };
        "status" = mkOption {
          description = "Status is the status of the condition.\nCan be True, False, Unknown.";
          type = (types.nullOr types.str);
        };
        "type" = mkOption {
          description = "Type is the type of the condition.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "lastProbeTime" = mkOverride 1002 null;
        "lastTransitionTime" = mkOverride 1002 null;
        "message" = mkOverride 1002 null;
        "reason" = mkOverride 1002 null;
        "status" = mkOverride 1002 null;
        "type" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.Volume" = {

      options = {
        "apiVersion" = mkOption {
          description = "APIVersion defines the versioned schema of this representation of an object.\nServers should convert recognized schemas to the latest internal value, and\nmay reject unrecognized values.\nMore info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#resources";
          type = (types.nullOr types.str);
        };
        "kind" = mkOption {
          description = "Kind is a string value representing the REST resource this object represents.\nServers may infer this from the endpoint the client submits requests to.\nCannot be updated.\nIn CamelCase.\nMore info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#types-kinds";
          type = (types.nullOr types.str);
        };
        "metadata" = mkOption {
          description = "Standard object's metadata. More info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#metadata";
          type = (types.nullOr (globalSubmoduleOf "io.k8s.apimachinery.pkg.apis.meta.v1.ObjectMeta"));
        };
        "spec" = mkOption {
          description = "VolumeSpec defines the desired state of the Longhorn volume";
          type = (types.nullOr (submoduleOf "longhorn.io.v1beta2.VolumeSpec"));
        };
        "status" = mkOption {
          description = "VolumeStatus defines the observed state of the Longhorn volume";
          type = (types.nullOr (submoduleOf "longhorn.io.v1beta2.VolumeStatus"));
        };
      };

      config = {
        "apiVersion" = mkOverride 1002 null;
        "kind" = mkOverride 1002 null;
        "metadata" = mkOverride 1002 null;
        "spec" = mkOverride 1002 null;
        "status" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.VolumeAttachment" = {

      options = {
        "apiVersion" = mkOption {
          description = "APIVersion defines the versioned schema of this representation of an object.\nServers should convert recognized schemas to the latest internal value, and\nmay reject unrecognized values.\nMore info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#resources";
          type = (types.nullOr types.str);
        };
        "kind" = mkOption {
          description = "Kind is a string value representing the REST resource this object represents.\nServers may infer this from the endpoint the client submits requests to.\nCannot be updated.\nIn CamelCase.\nMore info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#types-kinds";
          type = (types.nullOr types.str);
        };
        "metadata" = mkOption {
          description = "Standard object's metadata. More info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#metadata";
          type = (types.nullOr (globalSubmoduleOf "io.k8s.apimachinery.pkg.apis.meta.v1.ObjectMeta"));
        };
        "spec" = mkOption {
          description = "VolumeAttachmentSpec defines the desired state of Longhorn VolumeAttachment";
          type = (types.nullOr (submoduleOf "longhorn.io.v1beta2.VolumeAttachmentSpec"));
        };
        "status" = mkOption {
          description = "VolumeAttachmentStatus defines the observed state of Longhorn VolumeAttachment";
          type = (types.nullOr (submoduleOf "longhorn.io.v1beta2.VolumeAttachmentStatus"));
        };
      };

      config = {
        "apiVersion" = mkOverride 1002 null;
        "kind" = mkOverride 1002 null;
        "metadata" = mkOverride 1002 null;
        "spec" = mkOverride 1002 null;
        "status" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.VolumeAttachmentSpec" = {

      options = {
        "attachmentTickets" = mkOption {
          description = "";
          type = (types.nullOr (types.attrsOf types.attrs));
        };
        "volume" = mkOption {
          description = "The name of Longhorn volume of this VolumeAttachment";
          type = types.str;
        };
      };

      config = {
        "attachmentTickets" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.VolumeAttachmentStatus" = {

      options = {
        "attachmentTicketStatuses" = mkOption {
          description = "";
          type = (types.nullOr (types.attrsOf types.attrs));
        };
      };

      config = {
        "attachmentTicketStatuses" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.VolumeSpec" = {

      options = {
        "Standby" = mkOption {
          description = "";
          type = (types.nullOr types.bool);
        };
        "accessMode" = mkOption {
          description = "";
          type = (
            types.nullOr (
              types.enum [
                "rwo"
                "rwop"
                "rwx"
              ]
            )
          );
        };
        "backingImage" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "backupBlockSize" = mkOption {
          description = "BackupBlockSize indicate the block size to create backups. The block size is immutable.";
          type = (
            types.nullOr (
              types.enum [
                "2097152"
                "16777216"
              ]
            )
          );
        };
        "backupCompressionMethod" = mkOption {
          description = "";
          type = (
            types.nullOr (
              types.enum [
                "none"
                "lz4"
                "gzip"
              ]
            )
          );
        };
        "backupTargetName" = mkOption {
          description = "The backup target name that the volume will be backed up to or is synced.";
          type = (types.nullOr types.str);
        };
        "cloneMode" = mkOption {
          description = "";
          type = (
            types.nullOr (
              types.enum [
                ""
                "full-copy"
                "linked-clone"
              ]
            )
          );
        };
        "dataEngine" = mkOption {
          description = "";
          type = (
            types.nullOr (
              types.enum [
                "v1"
                "v2"
              ]
            )
          );
        };
        "dataLayout" = mkOption {
          description = "DataLayout declares the user's intended data layout (topology type, protection mode, and EC parameters).\nThe entire struct is immutable after creation.";
          type = (types.nullOr (submoduleOf "longhorn.io.v1beta2.VolumeSpecDataLayout"));
        };
        "dataLocality" = mkOption {
          description = "";
          type = (
            types.nullOr (
              types.enum [
                "disabled"
                "best-effort"
                "strict-local"
              ]
            )
          );
        };
        "dataSource" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "disableFrontend" = mkOption {
          description = "";
          type = (types.nullOr types.bool);
        };
        "diskSelector" = mkOption {
          description = "";
          type = (types.nullOr (types.listOf types.str));
        };
        "encrypted" = mkOption {
          description = "";
          type = (types.nullOr types.bool);
        };
        "engineNodeID" = mkOption {
          description = "engineNodeID defines the node where the backend engine (target) runs.\nIf empty, falls back to NodeID.";
          type = (types.nullOr types.str);
        };
        "freezeFilesystemForSnapshot" = mkOption {
          description = "Setting that freezes the filesystem on the root partition before a snapshot is created.";
          type = (
            types.nullOr (
              types.enum [
                "ignored"
                "enabled"
                "disabled"
              ]
            )
          );
        };
        "fromBackup" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "frontend" = mkOption {
          description = "";
          type = (
            types.nullOr (
              types.enum [
                "blockdev"
                "iscsi"
                "nvmf"
                "ublk"
                ""
              ]
            )
          );
        };
        "image" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "lastAttachedBy" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "migratable" = mkOption {
          description = "";
          type = (types.nullOr types.bool);
        };
        "migrationNodeID" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "nodeID" = mkOption {
          description = "nodeID defines the node where the volume is attached (where the frontend initiator runs).";
          type = (types.nullOr types.str);
        };
        "nodeSelector" = mkOption {
          description = "";
          type = (types.nullOr (types.listOf types.str));
        };
        "numberOfReplicas" = mkOption {
          description = "";
          type = (types.nullOr types.int);
        };
        "nvmeTcpNrIoQueues" = mkOption {
          description = "nvmeTcpNrIoQueues limits the number of I/O queues the kernel initiator\ncreates when connecting the blockdev frontend over NVMe-TCP.\n0 means inheriting the global setting default-nvme-tcp-nr-io-queues.\nTakes effect on (re)attach.";
          type = (types.nullOr types.int);
        };
        "offlineRebuilding" = mkOption {
          description = "Specifies whether Longhorn should rebuild replicas while the detached volume is degraded.\n- ignored: Use the global setting for offline replica rebuilding.\n- enabled: Enable offline rebuilding for this volume, regardless of the global setting.\n- disabled: Disable offline rebuilding for this volume, regardless of the global setting";
          type = (
            types.nullOr (
              types.enum [
                "ignored"
                "disabled"
                "enabled"
              ]
            )
          );
        };
        "rebuildConcurrentSyncLimit" = mkOption {
          description = "RebuildConcurrentSyncLimit controls the maximum number of file synchronization operations that can run\nconcurrently during a single replica rebuild.\nWhen set to 0, it means following the global setting.";
          type = (types.nullOr (types.withMaximum 5 (types.withMinimum 0 types.int)));
        };
        "replicaAutoBalance" = mkOption {
          description = "";
          type = (
            types.nullOr (
              types.enum [
                "ignored"
                "disabled"
                "least-effort"
                "best-effort"
              ]
            )
          );
        };
        "replicaDiskSoftAntiAffinity" = mkOption {
          description = "Replica disk soft anti affinity of the volume. Set enabled to allow replicas to be scheduled in the same disk.";
          type = (
            types.nullOr (
              types.enum [
                "ignored"
                "enabled"
                "disabled"
              ]
            )
          );
        };
        "replicaRebuildingBandwidthLimit" = mkOption {
          description = "ReplicaRebuildingBandwidthLimit controls the maximum write bandwidth (in megabytes per second) allowed on the destination replica during the rebuilding process. Set this value to 0 to disable bandwidth limiting.";
          type = (types.nullOr (types.withMinimum 0 types.int));
        };
        "replicaSoftAntiAffinity" = mkOption {
          description = "Replica soft anti affinity of the volume. Set enabled to allow replicas to be scheduled on the same node.";
          type = (
            types.nullOr (
              types.enum [
                "ignored"
                "enabled"
                "disabled"
              ]
            )
          );
        };
        "replicaZoneSoftAntiAffinity" = mkOption {
          description = "Replica zone soft anti affinity of the volume. Set enabled to allow replicas to be scheduled in the same zone.";
          type = (
            types.nullOr (
              types.enum [
                "ignored"
                "enabled"
                "disabled"
              ]
            )
          );
        };
        "restoreVolumeRecurringJob" = mkOption {
          description = "";
          type = (
            types.nullOr (
              types.enum [
                "ignored"
                "enabled"
                "disabled"
              ]
            )
          );
        };
        "revisionCounterDisabled" = mkOption {
          description = "";
          type = (types.nullOr types.bool);
        };
        "size" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "snapshotDataIntegrity" = mkOption {
          description = "";
          type = (
            types.nullOr (
              types.enum [
                "ignored"
                "disabled"
                "enabled"
                "fast-check"
              ]
            )
          );
        };
        "snapshotHashingRequestedAt" = mkOption {
          description = "SnapshotHashingRequestedAt is the RFC3339 timestamp (e.g., \"2026-03-16T10:30:00Z\") when an on-demand snapshot checksum calculation is requested.\nWhen this value is set and is later than LastOnDemandSnapshotHashingCompleteAt, the system will calculate checksums\nfor all user snapshots.\n\nIf SnapshotHashingRequestedAt differs from LastOnDemandSnapshotHashingCompleteAt, it indicates that a hashing request\nis still in progress, and a new request will be rejected.";
          type = (types.nullOr types.str);
        };
        "snapshotMaxCount" = mkOption {
          description = "";
          type = (types.nullOr types.int);
        };
        "snapshotMaxSize" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "staleReplicaTimeout" = mkOption {
          description = "";
          type = (types.nullOr types.int);
        };
        "topologyRequirement" = mkOption {
          description = "TopologyRequirement lists the failure domains the volume's replicas must\nbe scheduled in, derived from the CSI accessible topology at creation -\nthe same failure domains as the PV nodeAffinity terms (a node must match\nat least one term). Empty means unconstrained.";
          type = (
            types.nullOr (types.listOf (submoduleOf "longhorn.io.v1beta2.VolumeSpecTopologyRequirement"))
          );
        };
        "ublkNumberOfQueue" = mkOption {
          description = "ublkNumberOfQueue controls the number of queues for ublk frontend.";
          type = (types.nullOr types.int);
        };
        "ublkQueueDepth" = mkOption {
          description = "ublkQueueDepth controls the depth of each queue for ublk frontend.";
          type = (types.nullOr types.int);
        };
        "unmapMarkSnapChainRemoved" = mkOption {
          description = "";
          type = (
            types.nullOr (
              types.enum [
                "ignored"
                "disabled"
                "enabled"
              ]
            )
          );
        };
      };

      config = {
        "Standby" = mkOverride 1002 null;
        "accessMode" = mkOverride 1002 null;
        "backingImage" = mkOverride 1002 null;
        "backupBlockSize" = mkOverride 1002 null;
        "backupCompressionMethod" = mkOverride 1002 null;
        "backupTargetName" = mkOverride 1002 null;
        "cloneMode" = mkOverride 1002 null;
        "dataEngine" = mkOverride 1002 null;
        "dataLayout" = mkOverride 1002 null;
        "dataLocality" = mkOverride 1002 null;
        "dataSource" = mkOverride 1002 null;
        "disableFrontend" = mkOverride 1002 null;
        "diskSelector" = mkOverride 1002 null;
        "encrypted" = mkOverride 1002 null;
        "engineNodeID" = mkOverride 1002 null;
        "freezeFilesystemForSnapshot" = mkOverride 1002 null;
        "fromBackup" = mkOverride 1002 null;
        "frontend" = mkOverride 1002 null;
        "image" = mkOverride 1002 null;
        "lastAttachedBy" = mkOverride 1002 null;
        "migratable" = mkOverride 1002 null;
        "migrationNodeID" = mkOverride 1002 null;
        "nodeID" = mkOverride 1002 null;
        "nodeSelector" = mkOverride 1002 null;
        "numberOfReplicas" = mkOverride 1002 null;
        "nvmeTcpNrIoQueues" = mkOverride 1002 null;
        "offlineRebuilding" = mkOverride 1002 null;
        "rebuildConcurrentSyncLimit" = mkOverride 1002 null;
        "replicaAutoBalance" = mkOverride 1002 null;
        "replicaDiskSoftAntiAffinity" = mkOverride 1002 null;
        "replicaRebuildingBandwidthLimit" = mkOverride 1002 null;
        "replicaSoftAntiAffinity" = mkOverride 1002 null;
        "replicaZoneSoftAntiAffinity" = mkOverride 1002 null;
        "restoreVolumeRecurringJob" = mkOverride 1002 null;
        "revisionCounterDisabled" = mkOverride 1002 null;
        "size" = mkOverride 1002 null;
        "snapshotDataIntegrity" = mkOverride 1002 null;
        "snapshotHashingRequestedAt" = mkOverride 1002 null;
        "snapshotMaxCount" = mkOverride 1002 null;
        "snapshotMaxSize" = mkOverride 1002 null;
        "staleReplicaTimeout" = mkOverride 1002 null;
        "topologyRequirement" = mkOverride 1002 null;
        "ublkNumberOfQueue" = mkOverride 1002 null;
        "ublkQueueDepth" = mkOverride 1002 null;
        "unmapMarkSnapChainRemoved" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.VolumeSpecDataLayout" = {

      options = {
        "dataChunks" = mkOption {
          description = "DataChunks is the number of data chunks (k) in the EC array.\nRequired when Type is sharded; must be 0 for replicated volumes.";
          type = (types.nullOr (types.withMinimum 0 types.int));
        };
        "mode" = mkOption {
          description = "Mode describes the specific data protection mechanism in use.\nEmpty for V1 volumes where no SPDK-level mode applies.";
          type = (
            types.nullOr (
              types.enum [
                "raid1"
                "erasureCoding"
                ""
              ]
            )
          );
        };
        "parityChunks" = mkOption {
          description = "ParityChunks is the number of parity chunks (m) in the EC array.\nThe volume tolerates up to m simultaneous disk failures.\nRequired when Type is sharded; must be 0 for replicated volumes.";
          type = (types.nullOr (types.withMinimum 0 types.int));
        };
        "stripSizeKB" = mkOption {
          description = "StripSizeKB is the chunk size in KiB used by the EC bdev.\nMust be a power of two in the range [4, 1024].\nRequired when Type is sharded; must be 0 for replicated volumes.";
          type = (types.nullOr (types.withMinimum 0 types.int));
        };
        "type" = mkOption {
          description = "Type describes how volume data is distributed across nodes.";
          type = (
            types.nullOr (
              types.enum [
                "replicated"
                "sharded"
                ""
              ]
            )
          );
        };
      };

      config = {
        "dataChunks" = mkOverride 1002 null;
        "mode" = mkOverride 1002 null;
        "parityChunks" = mkOverride 1002 null;
        "stripSizeKB" = mkOverride 1002 null;
        "type" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.VolumeSpecTopologyRequirement" = {

      options = {
        "region" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "zone" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "region" = mkOverride 1002 null;
        "zone" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.VolumeStatus" = {

      options = {
        "actualSize" = mkOption {
          description = "";
          type = (types.nullOr types.int);
        };
        "cloneStatus" = mkOption {
          description = "";
          type = (types.nullOr (submoduleOf "longhorn.io.v1beta2.VolumeStatusCloneStatus"));
        };
        "conditions" = mkOption {
          description = "";
          type = (types.nullOr (types.listOf (submoduleOf "longhorn.io.v1beta2.VolumeStatusConditions")));
        };
        "currentEngineNodeID" = mkOption {
          description = "the node that the engine (target) is currently running on.";
          type = (types.nullOr types.str);
        };
        "currentImage" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "currentMigrationNodeID" = mkOption {
          description = "the node that this volume is currently migrating to";
          type = (types.nullOr types.str);
        };
        "currentNodeID" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "expansionRequired" = mkOption {
          description = "";
          type = (types.nullOr types.bool);
        };
        "frontendDisabled" = mkOption {
          description = "";
          type = (types.nullOr types.bool);
        };
        "isStandby" = mkOption {
          description = "";
          type = (types.nullOr types.bool);
        };
        "kubernetesStatus" = mkOption {
          description = "";
          type = (types.nullOr (submoduleOf "longhorn.io.v1beta2.VolumeStatusKubernetesStatus"));
        };
        "lastAutoSalvagedAt" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "lastBackup" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "lastBackupAt" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "lastDegradedAt" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "lastOnDemandSnapshotHashingCompleteAt" = mkOption {
          description = "LastOnDemandSnapshotHashingCompleteAt is the RFC3339 timestamp (e.g., \"2026-03-16T10:30:00Z\") when the\nmost recent on-demand snapshot checksum calculation completed.\nWhen this value matches SnapshotHashingRequestedAt, the requested on-demand checksum calculation is considered complete.";
          type = (types.nullOr types.str);
        };
        "ownerID" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "remountRequestedAt" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "restoreInitiated" = mkOption {
          description = "";
          type = (types.nullOr types.bool);
        };
        "restoreRequired" = mkOption {
          description = "";
          type = (types.nullOr types.bool);
        };
        "robustness" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "shareEndpoint" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "shareState" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "state" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "switchoverState" = mkOption {
          description = "SwitchoverState describes the current progress of a v2 engine live switchover.\nEmpty when no switchover is in progress.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "actualSize" = mkOverride 1002 null;
        "cloneStatus" = mkOverride 1002 null;
        "conditions" = mkOverride 1002 null;
        "currentEngineNodeID" = mkOverride 1002 null;
        "currentImage" = mkOverride 1002 null;
        "currentMigrationNodeID" = mkOverride 1002 null;
        "currentNodeID" = mkOverride 1002 null;
        "expansionRequired" = mkOverride 1002 null;
        "frontendDisabled" = mkOverride 1002 null;
        "isStandby" = mkOverride 1002 null;
        "kubernetesStatus" = mkOverride 1002 null;
        "lastAutoSalvagedAt" = mkOverride 1002 null;
        "lastBackup" = mkOverride 1002 null;
        "lastBackupAt" = mkOverride 1002 null;
        "lastDegradedAt" = mkOverride 1002 null;
        "lastOnDemandSnapshotHashingCompleteAt" = mkOverride 1002 null;
        "ownerID" = mkOverride 1002 null;
        "remountRequestedAt" = mkOverride 1002 null;
        "restoreInitiated" = mkOverride 1002 null;
        "restoreRequired" = mkOverride 1002 null;
        "robustness" = mkOverride 1002 null;
        "shareEndpoint" = mkOverride 1002 null;
        "shareState" = mkOverride 1002 null;
        "state" = mkOverride 1002 null;
        "switchoverState" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.VolumeStatusCloneStatus" = {

      options = {
        "attemptCount" = mkOption {
          description = "";
          type = (types.nullOr types.int);
        };
        "nextAllowedAttemptAt" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "snapshot" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "sourceVolume" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "state" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "attemptCount" = mkOverride 1002 null;
        "nextAllowedAttemptAt" = mkOverride 1002 null;
        "snapshot" = mkOverride 1002 null;
        "sourceVolume" = mkOverride 1002 null;
        "state" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.VolumeStatusConditions" = {

      options = {
        "lastProbeTime" = mkOption {
          description = "Last time we probed the condition.";
          type = (types.nullOr types.str);
        };
        "lastTransitionTime" = mkOption {
          description = "Last time the condition transitioned from one status to another.";
          type = (types.nullOr types.str);
        };
        "message" = mkOption {
          description = "Human-readable message indicating details about last transition.";
          type = (types.nullOr types.str);
        };
        "reason" = mkOption {
          description = "Unique, one-word, CamelCase reason for the condition's last transition.";
          type = (types.nullOr types.str);
        };
        "status" = mkOption {
          description = "Status is the status of the condition.\nCan be True, False, Unknown.";
          type = (types.nullOr types.str);
        };
        "type" = mkOption {
          description = "Type is the type of the condition.";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "lastProbeTime" = mkOverride 1002 null;
        "lastTransitionTime" = mkOverride 1002 null;
        "message" = mkOverride 1002 null;
        "reason" = mkOverride 1002 null;
        "status" = mkOverride 1002 null;
        "type" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.VolumeStatusKubernetesStatus" = {

      options = {
        "lastPVCRefAt" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "lastPodRefAt" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "namespace" = mkOption {
          description = "determine if PVC/Namespace is history or not";
          type = (types.nullOr types.str);
        };
        "pvName" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "pvStatus" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "pvcName" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "workloadsStatus" = mkOption {
          description = "determine if Pod/Workload is history or not";
          type = (
            types.nullOr (
              types.listOf (submoduleOf "longhorn.io.v1beta2.VolumeStatusKubernetesStatusWorkloadsStatus")
            )
          );
        };
      };

      config = {
        "lastPVCRefAt" = mkOverride 1002 null;
        "lastPodRefAt" = mkOverride 1002 null;
        "namespace" = mkOverride 1002 null;
        "pvName" = mkOverride 1002 null;
        "pvStatus" = mkOverride 1002 null;
        "pvcName" = mkOverride 1002 null;
        "workloadsStatus" = mkOverride 1002 null;
      };

    };
    "longhorn.io.v1beta2.VolumeStatusKubernetesStatusWorkloadsStatus" = {

      options = {
        "podName" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "podStatus" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "workloadName" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
        "workloadType" = mkOption {
          description = "";
          type = (types.nullOr types.str);
        };
      };

      config = {
        "podName" = mkOverride 1002 null;
        "podStatus" = mkOverride 1002 null;
        "workloadName" = mkOverride 1002 null;
        "workloadType" = mkOverride 1002 null;
      };

    };

  };
in
{
  # all resource versions
  options = {
    resources = {
      "longhorn.io"."v1beta2"."BackingImage" = mkOption {
        description = "BackingImage is where Longhorn stores backing image object.";
        type = (
          types.attrsOf (
            submoduleForDefinition "longhorn.io.v1beta2.BackingImage" "backingimages" "BackingImage"
              "longhorn.io"
              "v1beta2"
          )
        );
        default = { };
      };
      "longhorn.io"."v1beta2"."BackingImageDataSource" = mkOption {
        description = "BackingImageDataSource is where Longhorn stores backing image data source object.";
        type = (
          types.attrsOf (
            submoduleForDefinition "longhorn.io.v1beta2.BackingImageDataSource" "backingimagedatasources"
              "BackingImageDataSource"
              "longhorn.io"
              "v1beta2"
          )
        );
        default = { };
      };
      "longhorn.io"."v1beta2"."BackingImageManager" = mkOption {
        description = "BackingImageManager is where Longhorn stores backing image manager object.";
        type = (
          types.attrsOf (
            submoduleForDefinition "longhorn.io.v1beta2.BackingImageManager" "backingimagemanagers"
              "BackingImageManager"
              "longhorn.io"
              "v1beta2"
          )
        );
        default = { };
      };
      "longhorn.io"."v1beta2"."Backup" = mkOption {
        description = "Backup is where Longhorn stores backup object.";
        type = (
          types.attrsOf (
            submoduleForDefinition "longhorn.io.v1beta2.Backup" "backups" "Backup" "longhorn.io" "v1beta2"
          )
        );
        default = { };
      };
      "longhorn.io"."v1beta2"."BackupBackingImage" = mkOption {
        description = "BackupBackingImage is where Longhorn stores backing image backup object.";
        type = (
          types.attrsOf (
            submoduleForDefinition "longhorn.io.v1beta2.BackupBackingImage" "backupbackingimages"
              "BackupBackingImage"
              "longhorn.io"
              "v1beta2"
          )
        );
        default = { };
      };
      "longhorn.io"."v1beta2"."BackupTarget" = mkOption {
        description = "BackupTarget is where Longhorn stores backup target object.";
        type = (
          types.attrsOf (
            submoduleForDefinition "longhorn.io.v1beta2.BackupTarget" "backuptargets" "BackupTarget"
              "longhorn.io"
              "v1beta2"
          )
        );
        default = { };
      };
      "longhorn.io"."v1beta2"."BackupVolume" = mkOption {
        description = "BackupVolume is where Longhorn stores backup volume object.";
        type = (
          types.attrsOf (
            submoduleForDefinition "longhorn.io.v1beta2.BackupVolume" "backupvolumes" "BackupVolume"
              "longhorn.io"
              "v1beta2"
          )
        );
        default = { };
      };
      "longhorn.io"."v1beta2"."Engine" = mkOption {
        description = "Engine is where Longhorn stores engine object.";
        type = (
          types.attrsOf (
            submoduleForDefinition "longhorn.io.v1beta2.Engine" "engines" "Engine" "longhorn.io" "v1beta2"
          )
        );
        default = { };
      };
      "longhorn.io"."v1beta2"."EngineFrontend" = mkOption {
        description = "EngineFrontend is where Longhorn stores engine frontend object for v2 data engine initiator.";
        type = (
          types.attrsOf (
            submoduleForDefinition "longhorn.io.v1beta2.EngineFrontend" "enginefrontends" "EngineFrontend"
              "longhorn.io"
              "v1beta2"
          )
        );
        default = { };
      };
      "longhorn.io"."v1beta2"."EngineImage" = mkOption {
        description = "EngineImage is where Longhorn stores engine image object.";
        type = (
          types.attrsOf (
            submoduleForDefinition "longhorn.io.v1beta2.EngineImage" "engineimages" "EngineImage" "longhorn.io"
              "v1beta2"
          )
        );
        default = { };
      };
      "longhorn.io"."v1beta2"."InstanceManager" = mkOption {
        description = "InstanceManager is where Longhorn stores instance manager object.";
        type = (
          types.attrsOf (
            submoduleForDefinition "longhorn.io.v1beta2.InstanceManager" "instancemanagers" "InstanceManager"
              "longhorn.io"
              "v1beta2"
          )
        );
        default = { };
      };
      "longhorn.io"."v1beta2"."InstanceManagerUpgrade" = mkOption {
        description = "InstanceManagerUpgrade is the Longhorn CR that tracks the live upgrade of a\nv2 instance manager.";
        type = (
          types.attrsOf (
            submoduleForDefinition "longhorn.io.v1beta2.InstanceManagerUpgrade" "instancemanagerupgrades"
              "InstanceManagerUpgrade"
              "longhorn.io"
              "v1beta2"
          )
        );
        default = { };
      };
      "longhorn.io"."v1beta2"."InstanceManagerUpgradeControl" = mkOption {
        description = "InstanceManagerUpgradeControl is the singleton Longhorn CR that orchestrates\nrolling live upgrades of v2 instance managers across all cluster nodes.";
        type = (
          types.attrsOf (
            submoduleForDefinition "longhorn.io.v1beta2.InstanceManagerUpgradeControl"
              "instancemanagerupgradecontrols"
              "InstanceManagerUpgradeControl"
              "longhorn.io"
              "v1beta2"
          )
        );
        default = { };
      };
      "longhorn.io"."v1beta2"."Node" = mkOption {
        description = "Node is where Longhorn stores Longhorn node object.";
        type = (
          types.attrsOf (
            submoduleForDefinition "longhorn.io.v1beta2.Node" "nodes" "Node" "longhorn.io" "v1beta2"
          )
        );
        default = { };
      };
      "longhorn.io"."v1beta2"."Orphan" = mkOption {
        description = "Orphan is where Longhorn stores orphan object.";
        type = (
          types.attrsOf (
            submoduleForDefinition "longhorn.io.v1beta2.Orphan" "orphans" "Orphan" "longhorn.io" "v1beta2"
          )
        );
        default = { };
      };
      "longhorn.io"."v1beta2"."RecurringJob" = mkOption {
        description = "RecurringJob is where Longhorn stores recurring job object.";
        type = (
          types.attrsOf (
            submoduleForDefinition "longhorn.io.v1beta2.RecurringJob" "recurringjobs" "RecurringJob"
              "longhorn.io"
              "v1beta2"
          )
        );
        default = { };
      };
      "longhorn.io"."v1beta2"."Replica" = mkOption {
        description = "Replica is where Longhorn stores replica object.";
        type = (
          types.attrsOf (
            submoduleForDefinition "longhorn.io.v1beta2.Replica" "replicas" "Replica" "longhorn.io" "v1beta2"
          )
        );
        default = { };
      };
      "longhorn.io"."v1beta2"."Setting" = mkOption {
        description = "Setting is where Longhorn stores setting object.";
        type = (
          types.attrsOf (
            submoduleForDefinition "longhorn.io.v1beta2.Setting" "settings" "Setting" "longhorn.io" "v1beta2"
          )
        );
        default = { };
      };
      "longhorn.io"."v1beta2"."Shard" = mkOption {
        description = "Shard is where Longhorn stores Shard object.";
        type = (
          types.attrsOf (
            submoduleForDefinition "longhorn.io.v1beta2.Shard" "shards" "Shard" "longhorn.io" "v1beta2"
          )
        );
        default = { };
      };
      "longhorn.io"."v1beta2"."ShardGroup" = mkOption {
        description = "ShardGroup is where Longhorn stores ShardGroup object.";
        type = (
          types.attrsOf (
            submoduleForDefinition "longhorn.io.v1beta2.ShardGroup" "shardgroups" "ShardGroup" "longhorn.io"
              "v1beta2"
          )
        );
        default = { };
      };
      "longhorn.io"."v1beta2"."ShareManager" = mkOption {
        description = "ShareManager is where Longhorn stores share manager object.";
        type = (
          types.attrsOf (
            submoduleForDefinition "longhorn.io.v1beta2.ShareManager" "sharemanagers" "ShareManager"
              "longhorn.io"
              "v1beta2"
          )
        );
        default = { };
      };
      "longhorn.io"."v1beta2"."Snapshot" = mkOption {
        description = "Snapshot is the Schema for the snapshots API";
        type = (
          types.attrsOf (
            submoduleForDefinition "longhorn.io.v1beta2.Snapshot" "snapshots" "Snapshot" "longhorn.io" "v1beta2"
          )
        );
        default = { };
      };
      "longhorn.io"."v1beta2"."SnapshotGroup" = mkOption {
        description = "SnapshotGroup is the Schema for the snapshotgroups API";
        type = (
          types.attrsOf (
            submoduleForDefinition "longhorn.io.v1beta2.SnapshotGroup" "snapshotgroups" "SnapshotGroup"
              "longhorn.io"
              "v1beta2"
          )
        );
        default = { };
      };
      "longhorn.io"."v1beta2"."SupportBundle" = mkOption {
        description = "SupportBundle is where Longhorn stores support bundle object";
        type = (
          types.attrsOf (
            submoduleForDefinition "longhorn.io.v1beta2.SupportBundle" "supportbundles" "SupportBundle"
              "longhorn.io"
              "v1beta2"
          )
        );
        default = { };
      };
      "longhorn.io"."v1beta2"."SystemBackup" = mkOption {
        description = "SystemBackup is where Longhorn stores system backup object";
        type = (
          types.attrsOf (
            submoduleForDefinition "longhorn.io.v1beta2.SystemBackup" "systembackups" "SystemBackup"
              "longhorn.io"
              "v1beta2"
          )
        );
        default = { };
      };
      "longhorn.io"."v1beta2"."SystemRestore" = mkOption {
        description = "SystemRestore is where Longhorn stores system restore object";
        type = (
          types.attrsOf (
            submoduleForDefinition "longhorn.io.v1beta2.SystemRestore" "systemrestores" "SystemRestore"
              "longhorn.io"
              "v1beta2"
          )
        );
        default = { };
      };
      "longhorn.io"."v1beta2"."Volume" = mkOption {
        description = "Volume is where Longhorn stores volume object.";
        type = (
          types.attrsOf (
            submoduleForDefinition "longhorn.io.v1beta2.Volume" "volumes" "Volume" "longhorn.io" "v1beta2"
          )
        );
        default = { };
      };
      "longhorn.io"."v1beta2"."VolumeAttachment" = mkOption {
        description = "VolumeAttachment stores attachment information of a Longhorn volume";
        type = (
          types.attrsOf (
            submoduleForDefinition "longhorn.io.v1beta2.VolumeAttachment" "volumeattachments" "VolumeAttachment"
              "longhorn.io"
              "v1beta2"
          )
        );
        default = { };
      };

    }
    // {
      "longhornBackingImages" = mkOption {
        description = "BackingImage is where Longhorn stores backing image object.";
        type = (
          types.attrsOf (
            submoduleForDefinition "longhorn.io.v1beta2.BackingImage" "backingimages" "BackingImage"
              "longhorn.io"
              "v1beta2"
          )
        );
        default = { };
      };
      "longhornBackingImageDataSources" = mkOption {
        description = "BackingImageDataSource is where Longhorn stores backing image data source object.";
        type = (
          types.attrsOf (
            submoduleForDefinition "longhorn.io.v1beta2.BackingImageDataSource" "backingimagedatasources"
              "BackingImageDataSource"
              "longhorn.io"
              "v1beta2"
          )
        );
        default = { };
      };
      "longhornBackingImageManagers" = mkOption {
        description = "BackingImageManager is where Longhorn stores backing image manager object.";
        type = (
          types.attrsOf (
            submoduleForDefinition "longhorn.io.v1beta2.BackingImageManager" "backingimagemanagers"
              "BackingImageManager"
              "longhorn.io"
              "v1beta2"
          )
        );
        default = { };
      };
      "longhornBackups" = mkOption {
        description = "Backup is where Longhorn stores backup object.";
        type = (
          types.attrsOf (
            submoduleForDefinition "longhorn.io.v1beta2.Backup" "backups" "Backup" "longhorn.io" "v1beta2"
          )
        );
        default = { };
      };
      "longhornBackupBackingImages" = mkOption {
        description = "BackupBackingImage is where Longhorn stores backing image backup object.";
        type = (
          types.attrsOf (
            submoduleForDefinition "longhorn.io.v1beta2.BackupBackingImage" "backupbackingimages"
              "BackupBackingImage"
              "longhorn.io"
              "v1beta2"
          )
        );
        default = { };
      };
      "longhornBackupTargets" = mkOption {
        description = "BackupTarget is where Longhorn stores backup target object.";
        type = (
          types.attrsOf (
            submoduleForDefinition "longhorn.io.v1beta2.BackupTarget" "backuptargets" "BackupTarget"
              "longhorn.io"
              "v1beta2"
          )
        );
        default = { };
      };
      "longhornBackupVolumes" = mkOption {
        description = "BackupVolume is where Longhorn stores backup volume object.";
        type = (
          types.attrsOf (
            submoduleForDefinition "longhorn.io.v1beta2.BackupVolume" "backupvolumes" "BackupVolume"
              "longhorn.io"
              "v1beta2"
          )
        );
        default = { };
      };
      "longhornEngines" = mkOption {
        description = "Engine is where Longhorn stores engine object.";
        type = (
          types.attrsOf (
            submoduleForDefinition "longhorn.io.v1beta2.Engine" "engines" "Engine" "longhorn.io" "v1beta2"
          )
        );
        default = { };
      };
      "longhornEngineFrontends" = mkOption {
        description = "EngineFrontend is where Longhorn stores engine frontend object for v2 data engine initiator.";
        type = (
          types.attrsOf (
            submoduleForDefinition "longhorn.io.v1beta2.EngineFrontend" "enginefrontends" "EngineFrontend"
              "longhorn.io"
              "v1beta2"
          )
        );
        default = { };
      };
      "longhornEngineImages" = mkOption {
        description = "EngineImage is where Longhorn stores engine image object.";
        type = (
          types.attrsOf (
            submoduleForDefinition "longhorn.io.v1beta2.EngineImage" "engineimages" "EngineImage" "longhorn.io"
              "v1beta2"
          )
        );
        default = { };
      };
      "longhornInstanceManagers" = mkOption {
        description = "InstanceManager is where Longhorn stores instance manager object.";
        type = (
          types.attrsOf (
            submoduleForDefinition "longhorn.io.v1beta2.InstanceManager" "instancemanagers" "InstanceManager"
              "longhorn.io"
              "v1beta2"
          )
        );
        default = { };
      };
      "longhornInstanceManagerUpgrades" = mkOption {
        description = "InstanceManagerUpgrade is the Longhorn CR that tracks the live upgrade of a\nv2 instance manager.";
        type = (
          types.attrsOf (
            submoduleForDefinition "longhorn.io.v1beta2.InstanceManagerUpgrade" "instancemanagerupgrades"
              "InstanceManagerUpgrade"
              "longhorn.io"
              "v1beta2"
          )
        );
        default = { };
      };
      "longhornInstanceManagerUpgradeControls" = mkOption {
        description = "InstanceManagerUpgradeControl is the singleton Longhorn CR that orchestrates\nrolling live upgrades of v2 instance managers across all cluster nodes.";
        type = (
          types.attrsOf (
            submoduleForDefinition "longhorn.io.v1beta2.InstanceManagerUpgradeControl"
              "instancemanagerupgradecontrols"
              "InstanceManagerUpgradeControl"
              "longhorn.io"
              "v1beta2"
          )
        );
        default = { };
      };
      "longhornNodes" = mkOption {
        description = "Node is where Longhorn stores Longhorn node object.";
        type = (
          types.attrsOf (
            submoduleForDefinition "longhorn.io.v1beta2.Node" "nodes" "Node" "longhorn.io" "v1beta2"
          )
        );
        default = { };
      };
      "longhornOrphans" = mkOption {
        description = "Orphan is where Longhorn stores orphan object.";
        type = (
          types.attrsOf (
            submoduleForDefinition "longhorn.io.v1beta2.Orphan" "orphans" "Orphan" "longhorn.io" "v1beta2"
          )
        );
        default = { };
      };
      "longhornRecurringJobs" = mkOption {
        description = "RecurringJob is where Longhorn stores recurring job object.";
        type = (
          types.attrsOf (
            submoduleForDefinition "longhorn.io.v1beta2.RecurringJob" "recurringjobs" "RecurringJob"
              "longhorn.io"
              "v1beta2"
          )
        );
        default = { };
      };
      "longhornReplicas" = mkOption {
        description = "Replica is where Longhorn stores replica object.";
        type = (
          types.attrsOf (
            submoduleForDefinition "longhorn.io.v1beta2.Replica" "replicas" "Replica" "longhorn.io" "v1beta2"
          )
        );
        default = { };
      };
      "longhornSettings" = mkOption {
        description = "Setting is where Longhorn stores setting object.";
        type = (
          types.attrsOf (
            submoduleForDefinition "longhorn.io.v1beta2.Setting" "settings" "Setting" "longhorn.io" "v1beta2"
          )
        );
        default = { };
      };
      "longhornShards" = mkOption {
        description = "Shard is where Longhorn stores Shard object.";
        type = (
          types.attrsOf (
            submoduleForDefinition "longhorn.io.v1beta2.Shard" "shards" "Shard" "longhorn.io" "v1beta2"
          )
        );
        default = { };
      };
      "longhornShardGroups" = mkOption {
        description = "ShardGroup is where Longhorn stores ShardGroup object.";
        type = (
          types.attrsOf (
            submoduleForDefinition "longhorn.io.v1beta2.ShardGroup" "shardgroups" "ShardGroup" "longhorn.io"
              "v1beta2"
          )
        );
        default = { };
      };
      "longhornShareManagers" = mkOption {
        description = "ShareManager is where Longhorn stores share manager object.";
        type = (
          types.attrsOf (
            submoduleForDefinition "longhorn.io.v1beta2.ShareManager" "sharemanagers" "ShareManager"
              "longhorn.io"
              "v1beta2"
          )
        );
        default = { };
      };
      "longhornSnapshots" = mkOption {
        description = "Snapshot is the Schema for the snapshots API";
        type = (
          types.attrsOf (
            submoduleForDefinition "longhorn.io.v1beta2.Snapshot" "snapshots" "Snapshot" "longhorn.io" "v1beta2"
          )
        );
        default = { };
      };
      "longhornSnapshotGroups" = mkOption {
        description = "SnapshotGroup is the Schema for the snapshotgroups API";
        type = (
          types.attrsOf (
            submoduleForDefinition "longhorn.io.v1beta2.SnapshotGroup" "snapshotgroups" "SnapshotGroup"
              "longhorn.io"
              "v1beta2"
          )
        );
        default = { };
      };
      "longhornSupportBundles" = mkOption {
        description = "SupportBundle is where Longhorn stores support bundle object";
        type = (
          types.attrsOf (
            submoduleForDefinition "longhorn.io.v1beta2.SupportBundle" "supportbundles" "SupportBundle"
              "longhorn.io"
              "v1beta2"
          )
        );
        default = { };
      };
      "longhornSystemBackups" = mkOption {
        description = "SystemBackup is where Longhorn stores system backup object";
        type = (
          types.attrsOf (
            submoduleForDefinition "longhorn.io.v1beta2.SystemBackup" "systembackups" "SystemBackup"
              "longhorn.io"
              "v1beta2"
          )
        );
        default = { };
      };
      "longhornSystemRestores" = mkOption {
        description = "SystemRestore is where Longhorn stores system restore object";
        type = (
          types.attrsOf (
            submoduleForDefinition "longhorn.io.v1beta2.SystemRestore" "systemrestores" "SystemRestore"
              "longhorn.io"
              "v1beta2"
          )
        );
        default = { };
      };
      "longhornVolumes" = mkOption {
        description = "Volume is where Longhorn stores volume object.";
        type = (
          types.attrsOf (
            submoduleForDefinition "longhorn.io.v1beta2.Volume" "volumes" "Volume" "longhorn.io" "v1beta2"
          )
        );
        default = { };
      };
      "longhornVolumeAttachments" = mkOption {
        description = "VolumeAttachment stores attachment information of a Longhorn volume";
        type = (
          types.attrsOf (
            submoduleForDefinition "longhorn.io.v1beta2.VolumeAttachment" "volumeattachments" "VolumeAttachment"
              "longhorn.io"
              "v1beta2"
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
        name = "backingimages";
        group = "longhorn.io";
        version = "v1beta2";
        kind = "BackingImage";
        attrName = "longhornBackingImages";
      }
      {
        name = "backingimagedatasources";
        group = "longhorn.io";
        version = "v1beta2";
        kind = "BackingImageDataSource";
        attrName = "longhornBackingImageDataSources";
      }
      {
        name = "backingimagemanagers";
        group = "longhorn.io";
        version = "v1beta2";
        kind = "BackingImageManager";
        attrName = "longhornBackingImageManagers";
      }
      {
        name = "backups";
        group = "longhorn.io";
        version = "v1beta2";
        kind = "Backup";
        attrName = "longhornBackups";
      }
      {
        name = "backupbackingimages";
        group = "longhorn.io";
        version = "v1beta2";
        kind = "BackupBackingImage";
        attrName = "longhornBackupBackingImages";
      }
      {
        name = "backuptargets";
        group = "longhorn.io";
        version = "v1beta2";
        kind = "BackupTarget";
        attrName = "longhornBackupTargets";
      }
      {
        name = "backupvolumes";
        group = "longhorn.io";
        version = "v1beta2";
        kind = "BackupVolume";
        attrName = "longhornBackupVolumes";
      }
      {
        name = "engines";
        group = "longhorn.io";
        version = "v1beta2";
        kind = "Engine";
        attrName = "longhornEngines";
      }
      {
        name = "enginefrontends";
        group = "longhorn.io";
        version = "v1beta2";
        kind = "EngineFrontend";
        attrName = "longhornEngineFrontends";
      }
      {
        name = "engineimages";
        group = "longhorn.io";
        version = "v1beta2";
        kind = "EngineImage";
        attrName = "longhornEngineImages";
      }
      {
        name = "instancemanagers";
        group = "longhorn.io";
        version = "v1beta2";
        kind = "InstanceManager";
        attrName = "longhornInstanceManagers";
      }
      {
        name = "instancemanagerupgrades";
        group = "longhorn.io";
        version = "v1beta2";
        kind = "InstanceManagerUpgrade";
        attrName = "longhornInstanceManagerUpgrades";
      }
      {
        name = "instancemanagerupgradecontrols";
        group = "longhorn.io";
        version = "v1beta2";
        kind = "InstanceManagerUpgradeControl";
        attrName = "longhornInstanceManagerUpgradeControls";
      }
      {
        name = "nodes";
        group = "longhorn.io";
        version = "v1beta2";
        kind = "Node";
        attrName = "longhornNodes";
      }
      {
        name = "orphans";
        group = "longhorn.io";
        version = "v1beta2";
        kind = "Orphan";
        attrName = "longhornOrphans";
      }
      {
        name = "recurringjobs";
        group = "longhorn.io";
        version = "v1beta2";
        kind = "RecurringJob";
        attrName = "longhornRecurringJobs";
      }
      {
        name = "replicas";
        group = "longhorn.io";
        version = "v1beta2";
        kind = "Replica";
        attrName = "longhornReplicas";
      }
      {
        name = "settings";
        group = "longhorn.io";
        version = "v1beta2";
        kind = "Setting";
        attrName = "longhornSettings";
      }
      {
        name = "shards";
        group = "longhorn.io";
        version = "v1beta2";
        kind = "Shard";
        attrName = "longhornShards";
      }
      {
        name = "shardgroups";
        group = "longhorn.io";
        version = "v1beta2";
        kind = "ShardGroup";
        attrName = "longhornShardGroups";
      }
      {
        name = "sharemanagers";
        group = "longhorn.io";
        version = "v1beta2";
        kind = "ShareManager";
        attrName = "longhornShareManagers";
      }
      {
        name = "snapshots";
        group = "longhorn.io";
        version = "v1beta2";
        kind = "Snapshot";
        attrName = "longhornSnapshots";
      }
      {
        name = "snapshotgroups";
        group = "longhorn.io";
        version = "v1beta2";
        kind = "SnapshotGroup";
        attrName = "longhornSnapshotGroups";
      }
      {
        name = "supportbundles";
        group = "longhorn.io";
        version = "v1beta2";
        kind = "SupportBundle";
        attrName = "longhornSupportBundles";
      }
      {
        name = "systembackups";
        group = "longhorn.io";
        version = "v1beta2";
        kind = "SystemBackup";
        attrName = "longhornSystemBackups";
      }
      {
        name = "systemrestores";
        group = "longhorn.io";
        version = "v1beta2";
        kind = "SystemRestore";
        attrName = "longhornSystemRestores";
      }
      {
        name = "volumes";
        group = "longhorn.io";
        version = "v1beta2";
        kind = "Volume";
        attrName = "longhornVolumes";
      }
      {
        name = "volumeattachments";
        group = "longhorn.io";
        version = "v1beta2";
        kind = "VolumeAttachment";
        attrName = "longhornVolumeAttachments";
      }
    ];

    resources = {
      "longhorn.io"."v1beta2"."BackingImage" =
        mkAliasDefinitions
          options.resources."longhornBackingImages";
      "longhorn.io"."v1beta2"."BackingImageDataSource" =
        mkAliasDefinitions
          options.resources."longhornBackingImageDataSources";
      "longhorn.io"."v1beta2"."BackingImageManager" =
        mkAliasDefinitions
          options.resources."longhornBackingImageManagers";
      "longhorn.io"."v1beta2"."Backup" = mkAliasDefinitions options.resources."longhornBackups";
      "longhorn.io"."v1beta2"."BackupBackingImage" =
        mkAliasDefinitions
          options.resources."longhornBackupBackingImages";
      "longhorn.io"."v1beta2"."BackupTarget" =
        mkAliasDefinitions
          options.resources."longhornBackupTargets";
      "longhorn.io"."v1beta2"."BackupVolume" =
        mkAliasDefinitions
          options.resources."longhornBackupVolumes";
      "longhorn.io"."v1beta2"."Engine" = mkAliasDefinitions options.resources."longhornEngines";
      "longhorn.io"."v1beta2"."EngineFrontend" =
        mkAliasDefinitions
          options.resources."longhornEngineFrontends";
      "longhorn.io"."v1beta2"."EngineImage" = mkAliasDefinitions options.resources."longhornEngineImages";
      "longhorn.io"."v1beta2"."InstanceManager" =
        mkAliasDefinitions
          options.resources."longhornInstanceManagers";
      "longhorn.io"."v1beta2"."InstanceManagerUpgrade" =
        mkAliasDefinitions
          options.resources."longhornInstanceManagerUpgrades";
      "longhorn.io"."v1beta2"."InstanceManagerUpgradeControl" =
        mkAliasDefinitions
          options.resources."longhornInstanceManagerUpgradeControls";
      "longhorn.io"."v1beta2"."Node" = mkAliasDefinitions options.resources."longhornNodes";
      "longhorn.io"."v1beta2"."Orphan" = mkAliasDefinitions options.resources."longhornOrphans";
      "longhorn.io"."v1beta2"."RecurringJob" =
        mkAliasDefinitions
          options.resources."longhornRecurringJobs";
      "longhorn.io"."v1beta2"."Replica" = mkAliasDefinitions options.resources."longhornReplicas";
      "longhorn.io"."v1beta2"."Setting" = mkAliasDefinitions options.resources."longhornSettings";
      "longhorn.io"."v1beta2"."Shard" = mkAliasDefinitions options.resources."longhornShards";
      "longhorn.io"."v1beta2"."ShardGroup" = mkAliasDefinitions options.resources."longhornShardGroups";
      "longhorn.io"."v1beta2"."ShareManager" =
        mkAliasDefinitions
          options.resources."longhornShareManagers";
      "longhorn.io"."v1beta2"."Snapshot" = mkAliasDefinitions options.resources."longhornSnapshots";
      "longhorn.io"."v1beta2"."SnapshotGroup" =
        mkAliasDefinitions
          options.resources."longhornSnapshotGroups";
      "longhorn.io"."v1beta2"."SupportBundle" =
        mkAliasDefinitions
          options.resources."longhornSupportBundles";
      "longhorn.io"."v1beta2"."SystemBackup" =
        mkAliasDefinitions
          options.resources."longhornSystemBackups";
      "longhorn.io"."v1beta2"."SystemRestore" =
        mkAliasDefinitions
          options.resources."longhornSystemRestores";
      "longhorn.io"."v1beta2"."Volume" = mkAliasDefinitions options.resources."longhornVolumes";
      "longhorn.io"."v1beta2"."VolumeAttachment" =
        mkAliasDefinitions
          options.resources."longhornVolumeAttachments";

    };

    # make all namespaced resources default to the
    # application's namespace
    defaults = [
      {
        group = "longhorn.io";
        version = "v1beta2";
        kind = "BackingImage";
        default.metadata.namespace = lib.mkDefault config.namespace;
      }
      {
        group = "longhorn.io";
        version = "v1beta2";
        kind = "BackingImageDataSource";
        default.metadata.namespace = lib.mkDefault config.namespace;
      }
      {
        group = "longhorn.io";
        version = "v1beta2";
        kind = "BackingImageManager";
        default.metadata.namespace = lib.mkDefault config.namespace;
      }
      {
        group = "longhorn.io";
        version = "v1beta2";
        kind = "Backup";
        default.metadata.namespace = lib.mkDefault config.namespace;
      }
      {
        group = "longhorn.io";
        version = "v1beta2";
        kind = "BackupBackingImage";
        default.metadata.namespace = lib.mkDefault config.namespace;
      }
      {
        group = "longhorn.io";
        version = "v1beta2";
        kind = "BackupTarget";
        default.metadata.namespace = lib.mkDefault config.namespace;
      }
      {
        group = "longhorn.io";
        version = "v1beta2";
        kind = "BackupVolume";
        default.metadata.namespace = lib.mkDefault config.namespace;
      }
      {
        group = "longhorn.io";
        version = "v1beta2";
        kind = "Engine";
        default.metadata.namespace = lib.mkDefault config.namespace;
      }
      {
        group = "longhorn.io";
        version = "v1beta2";
        kind = "EngineFrontend";
        default.metadata.namespace = lib.mkDefault config.namespace;
      }
      {
        group = "longhorn.io";
        version = "v1beta2";
        kind = "EngineImage";
        default.metadata.namespace = lib.mkDefault config.namespace;
      }
      {
        group = "longhorn.io";
        version = "v1beta2";
        kind = "InstanceManager";
        default.metadata.namespace = lib.mkDefault config.namespace;
      }
      {
        group = "longhorn.io";
        version = "v1beta2";
        kind = "InstanceManagerUpgrade";
        default.metadata.namespace = lib.mkDefault config.namespace;
      }
      {
        group = "longhorn.io";
        version = "v1beta2";
        kind = "InstanceManagerUpgradeControl";
        default.metadata.namespace = lib.mkDefault config.namespace;
      }
      {
        group = "longhorn.io";
        version = "v1beta2";
        kind = "Node";
        default.metadata.namespace = lib.mkDefault config.namespace;
      }
      {
        group = "longhorn.io";
        version = "v1beta2";
        kind = "Orphan";
        default.metadata.namespace = lib.mkDefault config.namespace;
      }
      {
        group = "longhorn.io";
        version = "v1beta2";
        kind = "RecurringJob";
        default.metadata.namespace = lib.mkDefault config.namespace;
      }
      {
        group = "longhorn.io";
        version = "v1beta2";
        kind = "Replica";
        default.metadata.namespace = lib.mkDefault config.namespace;
      }
      {
        group = "longhorn.io";
        version = "v1beta2";
        kind = "Setting";
        default.metadata.namespace = lib.mkDefault config.namespace;
      }
      {
        group = "longhorn.io";
        version = "v1beta2";
        kind = "Shard";
        default.metadata.namespace = lib.mkDefault config.namespace;
      }
      {
        group = "longhorn.io";
        version = "v1beta2";
        kind = "ShardGroup";
        default.metadata.namespace = lib.mkDefault config.namespace;
      }
      {
        group = "longhorn.io";
        version = "v1beta2";
        kind = "ShareManager";
        default.metadata.namespace = lib.mkDefault config.namespace;
      }
      {
        group = "longhorn.io";
        version = "v1beta2";
        kind = "Snapshot";
        default.metadata.namespace = lib.mkDefault config.namespace;
      }
      {
        group = "longhorn.io";
        version = "v1beta2";
        kind = "SnapshotGroup";
        default.metadata.namespace = lib.mkDefault config.namespace;
      }
      {
        group = "longhorn.io";
        version = "v1beta2";
        kind = "SupportBundle";
        default.metadata.namespace = lib.mkDefault config.namespace;
      }
      {
        group = "longhorn.io";
        version = "v1beta2";
        kind = "SystemBackup";
        default.metadata.namespace = lib.mkDefault config.namespace;
      }
      {
        group = "longhorn.io";
        version = "v1beta2";
        kind = "SystemRestore";
        default.metadata.namespace = lib.mkDefault config.namespace;
      }
      {
        group = "longhorn.io";
        version = "v1beta2";
        kind = "Volume";
        default.metadata.namespace = lib.mkDefault config.namespace;
      }
      {
        group = "longhorn.io";
        version = "v1beta2";
        kind = "VolumeAttachment";
        default.metadata.namespace = lib.mkDefault config.namespace;
      }
    ];
  };
}
