# Small helpers the evaluation pipeline shares: instance keys
# (`<namespace>/<instance>`), store path keys and deduplication, closure walks,
# and `mergeCollide`, which reports a name both sets define through the
# caller's `fail`.

{ lib }:

rec {
  # The built-in kinds Kubernetes serves cluster-scoped. helm.nix renders
  # these without a namespace, and validate.nix resolves references to them
  # through the cluster-scoped bucket.
  builtInClusterScopedKinds = [
    "APIService"
    "CertificateSigningRequest"
    "ClusterRole"
    "ClusterRoleBinding"
    "CSIDriver"
    "CSINode"
    "CustomResourceDefinition"
    "IngressClass"
    "MutatingWebhookConfiguration"
    "Namespace"
    "Node"
    "PersistentVolume"
    "PriorityClass"
    "RuntimeClass"
    "StorageClass"
    "ValidatingAdmissionPolicy"
    "ValidatingAdmissionPolicyBinding"
    "ValidatingWebhookConfiguration"
    "VolumeAttachment"
  ];

  # Return the key `<namespace>/<instance>` that names an instance in
  # indexes, in a resource's `_build.builtBy`, and in messages.
  instKey = ns: inst: "${ns}/${inst}";

  # Return the key of an evaluated instance, read from its `_meta`.
  instKeyOf = inst: instKey (inst._meta.namespaceName or "?") (inst._meta.instanceName or "?");

  # Return the namespace and instance name of a key `instKey` built, as
  # `{ ns; inst; }`.
  parseInstKey =
    key:
    let
      parts = lib.splitString "/" key;
    in
    {
      ns = builtins.elemAt parts 0;
      inst = builtins.elemAt parts 1;
    };

  # Return an error for each key of `entries`, the value of instance option
  # `option`, that is not in `keys`, the `"<Kind>/<name>"` keys of the
  # workloads of `kinds` the instance has.
  strayEntries =
    {
      namespaceName,
      instanceName,
      option,
      kinds,
      keys,
      entries,
    }:
    let
      path = "instances.${namespaceName}.${instanceName}.${option}";
      kindText = lib.concatStringsSep " or " kinds;
    in
    map (key: {
      instance = instKey namespaceName instanceName;
      id = "K7981";
      message = "${path} sets \"${key}\", which does not match any ${kindText} in this instance.";
      fix =
        if keys == [ ] then
          "Remove \"${key}\" from ${path}; this instance has no ${kindText} workloads."
        else
          "Change \"${key}\" to one of this instance's workloads (${
            lib.concatMapStringsSep ", " (k: "\"${k}\"") keys
          }) in `<Kind>/<name>` format, or remove the entry.";
    }) (builtins.filter (key: !(builtins.elem key keys)) (builtins.attrNames entries));

  # Return a resource's store path without string context, for use as an
  # attribute name.
  pathKey = r: builtins.unsafeDiscardStringContext (toString r.outPath);

  # Return `rs` with only the first resource of each store path. Keep every
  # entry that has no store path.
  dedupeByPath =
    rs:
    let
      step =
        acc: r:
        let
          key = if r ? outPath then pathKey r else null;
        in
        if key == null then
          acc // { list = acc.list ++ [ r ]; }
        else if acc.seen ? ${key} then
          acc
        else
          {
            seen = acc.seen // {
              ${key} = true;
            };
            list = acc.list ++ [ r ];
          };
    in
    (builtins.foldl' step {
      seen = { };
      list = [ ];
    } rs).list;

  # Return `roots` and every value `next` reaches from them, once per `key`,
  # in breadth-first order.
  closure =
    { key, next }:
    roots:
    let
      wrap = value: {
        key = key value;
        inherit value;
      };
    in
    map (e: e.value) (
      builtins.genericClosure {
        startSet = map wrap roots;
        operator = e: map wrap (next e.value);
      }
    );

  # Return the error for two `build` entries that define the same parts,
  # given their names as text.
  duplicatePartsError = names: {
    message = "Multiple `build` entries define the same part (${names}), and Kix does not allow one `build` entry to overwrite another.";
    fix = "If two `kix.expose` calls build these parts, set `route` on the second one, such as `route = \"admin\";`. If two `kix.monitor` calls build them, set `monitorPart`, `rulesPart`, and `name` on one. Otherwise, rename one of the parts. To change an existing part instead, use `partsOverlays` on the instance.";
  };

  # Return `a // b`, or report the names both sets define through `fail`.
  # `error` takes those names as text and returns the record `fail` takes,
  # so the caller's `fail` names the instance and its package.
  mergeCollide =
    { fail, error }:
    a: b:
    let
      collisions = builtins.attrNames (builtins.intersectAttrs a b);
    in
    if collisions == [ ] then a // b else fail (error (builtins.concatStringsSep ", " collisions));

  # Return the values with a `_type` in `attrs`, in nested sets down to
  # `maxDepth`, and in lists at any of those levels. Leave out the keys in
  # `excludeKeys` at every level.
  collectTypedAttrs =
    {
      excludeKeys ? [ ],
      maxDepth ? 3,
    }:
    attrs:
    let
      go =
        depth: a:
        builtins.concatMap (n: visit depth a.${n}) (builtins.attrNames (removeAttrs a excludeKeys));
      visit =
        depth: v:
        if builtins.isList v then
          builtins.concatMap (visit depth) v
        else if !(builtins.isAttrs v) then
          [ ]
        else if v ? _type then
          [ v ]
        else if depth >= maxDepth then
          [ ]
        else
          go (depth + 1) v;
    in
    go 0 attrs;

  # Return the resources rendered from an instance's parts, excluding its
  # PackageInstance and hook resources. Both view shapes keep the parts
  # under `raw`, which is empty for an import. Exclude `root` because it
  # aliases a named part.
  instancePartResources =
    inst:
    builtins.filter (v: (v._type or "") == "k8s-resource") (
      collectTypedAttrs {
        excludeKeys = [
          "root"
          "meta"
        ];
      } inst.raw
    );

  knownFolders = {
    secrets = {
      expectedTypes = [ "k8s-resource" ];
    };
    crds = {
      expectedTypes = [ "k8s-resource" ];
    };
  };
}
