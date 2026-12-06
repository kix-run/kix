# What Kix knows about built-in Kubernetes kinds that a manifest does not
# say: which fields cannot change on a live object, what a replace does to
# the objects the kind owns, and whether an object holds data.
#
# Kubernetes refuses a change to a fixed field with free text, so a deploy
# cannot learn it from the server's answer. `fixedFieldsOf` records the
# value of each fixed field in the build. The deploy compares that record
# with the one it stored for the object it last applied, and replaces the
# object when a value differs.
#
# Before a replace deletes the old object, the deploy asks Kubernetes, in a
# dry run under a temporary name, whether it accepts the new one. Some
# fields name something only one object may hold at a time, such as a
# Service's node port. The old object still holds it during that check, so
# Kubernetes would refuse the new object for it. `held` lists those fields,
# and the record names the ones the build sets, so the check leaves them out.

{ lib }:

let
  # Describe one fixed field.
  #
  # - `path` is the list of keys from the top of the manifest.
  # - `owned` says what a replace for this field does to the pods and
  #   volume claims the object owns. "none" is for a kind that owns neither.
  #   "deleted" removes them before the new object is created. "kept"
  #   leaves them for the new object to take over.
  # - `default` is the value Kubernetes stores when the manifest leaves the
  #   field out. A manifest that leaves it out and one that states the
  #   default then record the same value.
  # - `blankIsUnset` marks a field for which Kubernetes reads an empty
  #   string as a field left out.
  # - `claimsUnchanged` marks a field that describes the volume claims of
  #   new pods only. A replace for it changes no claim that exists.
  # - `assignedWhenUnset` marks a field the cluster fills in with a value
  #   the build cannot know, such as a claim's storage class. The record
  #   leaves the field out when the manifest does, so adding or removing it
  #   never counts as a change.
  field = path: {
    inherit path;
    owned = "none";
    default = null;
    assignedWhenUnset = false;
    blankIsUnset = false;
    claimsUnchanged = false;
  };
  deleting = f: f // { owned = "deleted"; };
  keeping = f: f // { owned = "kept"; };
  blankUnset = f: f // { blankIsUnset = true; };
  defaulting = default: f: f // { inherit default; };
  assigned = f: f // { assignedWhenUnset = true; };

  selector = deleting (field [
    "spec"
    "selector"
  ]);

  roleRef = [
    (field [
      "roleRef"
      "kind"
    ])
    (field [
      "roleRef"
      "name"
    ])
    (defaulting "rbac.authorization.k8s.io" (field [
      "roleRef"
      "apiGroup"
    ]))
  ];

  claimTemplates = manifest: manifest.spec.volumeClaimTemplates or [ ];

  # Keyed `<apiVersion>/<kind>`. Every row was checked against a Kubernetes
  # 1.37 API server: the server refuses a server-side apply that changes
  # the field.
  kinds = {
    # A Service whose build drops `clusterIP: None` stays headless with no
    # error, so an unset `clusterIP` is recorded as a value of its own.
    "v1/Service" = {
      fixed = [
        (blankUnset (field [
          "spec"
          "clusterIP"
        ]))
      ];
      held = [
        [
          "spec"
          "ports"
          "*"
          "nodePort"
        ]
        [
          "spec"
          "healthCheckNodePort"
        ]
      ];
    };

    "apps/v1/Deployment".fixed = [ selector ];
    "apps/v1/DaemonSet".fixed = [ selector ];
    "apps/v1/ReplicaSet".fixed = [ selector ];

    "apps/v1/StatefulSet" = {
      # The new StatefulSet takes over the pods and claims the old one
      # left, except after a selector change, when it would not select
      # them.
      fixed = [
        selector
        (keeping (field [
          "spec"
          "serviceName"
        ]))
        (keeping (
          defaulting "OrderedReady" (field [
            "spec"
            "podManagementPolicy"
          ])
        ))
        (keeping (
          (field [
            "spec"
            "volumeClaimTemplates"
          ])
          // {
            claimsUnchanged = true;
          }
        ))
      ];
      holdsData = manifest: claimTemplates manifest != [ ];
      # Kubernetes deletes the claims with the StatefulSet only under this
      # retention policy.
      dataGoesWithObject =
        manifest:
        claimTemplates manifest != [ ]
        && (manifest.spec.persistentVolumeClaimRetentionPolicy.whenDeleted or "Retain") == "Delete";
    };

    # Only one PriorityClass may be the cluster's default.
    "scheduling.k8s.io/v1/PriorityClass" = {
      fixed = [
        (field [ "value" ])
        (defaulting "PreemptLowerPriority" (field [ "preemptionPolicy" ]))
      ];
      held = [ [ "globalDefault" ] ];
    };

    "rbac.authorization.k8s.io/v1/RoleBinding".fixed = roleRef;
    "rbac.authorization.k8s.io/v1/ClusterRoleBinding".fixed = roleRef;

    "storage.k8s.io/v1/StorageClass".fixed = [
      (field [ "provisioner" ])
      (field [ "parameters" ])
      (defaulting "Delete" (field [ "reclaimPolicy" ]))
      (defaulting "Immediate" (field [ "volumeBindingMode" ]))
    ];

    # Kubernetes fixes all of a claim's `spec` except `resources.requests`
    # and `volumeAttributesClassName`.
    "v1/PersistentVolumeClaim" = {
      fixed = [
        (assigned (field [
          "spec"
          "storageClassName"
        ]))
        (assigned (field [
          "spec"
          "volumeName"
        ]))
        (assigned (field [
          "spec"
          "dataSource"
        ]))
        (assigned (field [
          "spec"
          "dataSourceRef"
        ]))
        (field [
          "spec"
          "accessModes"
        ])
        (field [
          "spec"
          "selector"
        ])
        (defaulting "Filesystem" (field [
          "spec"
          "volumeMode"
        ]))
      ];
      holdsData = _: true;
      dataGoesWithObject = _: true;
    };

    "v1/PersistentVolume" = {
      holdsData = _: true;
    };

    # A snapshot's source cannot change once it is created. Deleting a
    # VolumeSnapshot deletes the snapshot when its class's `deletionPolicy`
    # is `Delete`. The class is not part of the manifest, so Kix counts the
    # data as going with the object.
    "snapshot.storage.k8s.io/v1/VolumeSnapshot" = {
      fixed = [
        (field [
          "spec"
          "source"
        ])
      ];
      holdsData = _: true;
      dataGoesWithObject = _: true;
    };
    "snapshot.storage.k8s.io/v1/VolumeSnapshotContent" = {
      fixed = [
        (field [
          "spec"
          "source"
        ])
      ];
      holdsData = _: true;
      dataGoesWithObject = manifest: (manifest.spec.deletionPolicy or null) == "Delete";
    };
  };

  factsOf =
    manifest:
    {
      fixed = [ ];
      held = [ ];
      holdsData = _: null;
      dataGoesWithObject = _: false;
    }
    // (kinds."${manifest.apiVersion or ""}/${manifest.kind or ""}" or { });

  # Return `value` without the parts Kubernetes reads as absent: a null, an
  # empty list, and an empty attribute set, at any depth. Two manifests that
  # differ only in such parts describe the same object, and Kubernetes
  # accepts a change from one to the other.
  clean =
    value:
    if builtins.isAttrs value then
      lib.filterAttrs (_: v: !(isAbsent v)) (builtins.mapAttrs (_: clean) value)
    else if builtins.isList value then
      map clean value
    else
      value;
  isAbsent = v: v == null || v == [ ] || v == { };

  valueHash = value: builtins.substring 0 16 (builtins.hashString "sha256" (builtins.toJSON value));

  # Return the values at `path` in `value`. A `*` key stands for every
  # element of a list.
  valuesAt =
    path: value:
    if path == [ ] then
      [ value ]
    else
      let
        key = builtins.head path;
        rest = builtins.tail path;
      in
      if key == "*" then
        if builtins.isList value then builtins.concatMap (valuesAt rest) value else [ ]
      else if builtins.isAttrs value && value ? ${key} then
        valuesAt rest value.${key}
      else
        [ ];

  # Return whether a value sets a held field: anything but absent or false.
  setsHeld = v: !(isAbsent v) && v != false;

  # Return the record of the fixed fields `facts.fixed` of `manifest`, or
  # null when there are none.
  recordOf =
    facts: manifest:
    let
      entry =
        f:
        let
          given = clean (lib.attrByPath f.path null manifest);
          stated = if isAbsent given || (f.blankIsUnset && given == "") then null else given;
          value = if stated == null then f.default else stated;
        in
        lib.optional (!(f.assignedWhenUnset && stated == null)) {
          name = builtins.concatStringsSep "." f.path;
          value = {
            hash = valueHash value;
            inherit (f) owned;
          }
          // lib.optionalAttrs f.claimsUnchanged { claimsUnchanged = true; };
        };
      fields = builtins.listToAttrs (builtins.concatMap entry facts.fixed);
      held = map (builtins.concatStringsSep ".") (
        builtins.filter (path: builtins.any setsHeld (valuesAt path manifest)) facts.held
      );
    in
    if facts.fixed == [ ] then
      null
    else
      {
        inherit version fields;
      }
      // lib.optionalAttrs (facts.dataGoesWithObject manifest) { losesData = true; }
      // lib.optionalAttrs (held != [ ]) { inherit held; };

  # The version of the record. Raise it when a row hashes a value another
  # way, so that hashes made under two versions are never compared.
  version = 1;
in
{
  # Return whether a built-in object holds data: true, or null when Kix
  # does not count the object as holding data. A false answer is not
  # returned, because the mark it would write changes every object's
  # identity hash and the CLI already reads an unmarked built-in object as
  # holding none.
  holdsData =
    manifest:
    let
      answer = (factsOf manifest).holdsData manifest;
    in
    if answer == true then true else null;

  # Return the record of the fixed fields of `manifest`, or null for a kind
  # with none. `fields` maps each field's dotted path to a hash of its
  # value and to what a replace does to owned objects. `losesData` is true
  # when deleting the object deletes the data it holds. `held` lists the
  # dotted paths of the held fields the manifest sets, with `*` for every
  # element of a list. A deploy compares two records only when their
  # `version` is the same.
  fixedFieldsOf = manifest: recordOf (factsOf manifest) manifest;

  # Return the record of the fixed fields of a custom resource whose kind
  # declares them (`replaceOnChange` on `scope.mkCRD`, `scope.mkCRDRef`, or
  # an `importChart` kind), or null when it declares none. `paths` is the
  # list of fields, each a list of keys. A replace deletes the objects the
  # custom resource owns through the delete's foreground propagation, and
  # it loses data when `holdsData` is true.
  declaredFixedFieldsOf =
    { paths, holdsData }:
    manifest:
    recordOf {
      fixed = map field paths;
      held = [ ];
      dataGoesWithObject = _: holdsData == true;
    } manifest;
}
