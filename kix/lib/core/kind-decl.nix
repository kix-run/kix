# Declare a custom kind once and make the builders for its custom resources.
# `declareKind` validates what a package says about a kind (readiness,
# holdsData, controllers, and the rest) and returns the declaration record.
# `scope.mkCRD`, `scope.mkCRDRef`, `kix.mkImport { crds }`, and the CRDs a
# Helm chart ships all go through it, and `mkCRDBuilders` reads the record
# without validating it again.
{ lib }:

let
  inherit (import ./error.nix { inherit lib; }) fail;
  inherit (import ./resource.nix { inherit lib; }) mkImportMarker;
  kixKeys = (import ./annotations.nix).keys;
  facts = import ./facts.nix { inherit lib; };
  workloadKinds = import ./workload-kinds.nix { inherit lib; };
in
rec {

  # Validate a readiness declaration, allowing null to omit it. The ready
  # rule is { path; equals; }, { path; notEquals; }, { path; present = true; },
  # { condition; }, or { everyCondition; }. The last is for a status that holds
  # a list whose entries each have `conditions` of their own, such as the
  # `status.ancestors` of a Gateway API policy. Four optional keys sit beside
  # the rule:
  # - `failed` lists the states that mean the custom resource will not become
  #   ready until its spec changes, so `kix deploy` stops waiting as soon as
  #   one matches.
  # - `observedGeneration` is the JSON pointer of the status field where the
  #   controller reports the generation it has acted on, or false when the
  #   kind reports none. The deploy reads `/status/observedGeneration` when it
  #   is absent.
  # - `pendingRestart` names the state in which the controller has accepted
  #   the spec and the running workload still runs the previous one. The
  #   deploy then reports the resource as ready with a restart pending.
  # - `dependentsWaitFor = "existence"` lets the objects that require the
  #   custom resource deploy once it is applied. It is for a kind whose
  #   controller judges a resource only once such an object exists, as a
  #   Gateway API policy is judged only once its Gateway exists. Waiting for
  #   readiness would then never end. The deploy waits for the readiness
  #   once those objects are deployed.
  validateReadiness =
    fail: context: groupKind: readiness:
    let
      extraKeys = [
        "dependentsWaitFor"
        "failed"
        "observedGeneration"
        "pendingRestart"
      ];
      ready = if builtins.isAttrs readiness then removeAttrs readiness extraKeys else readiness;
      failed = if builtins.isAttrs readiness then readiness.failed or null else null;
      observedGeneration =
        if builtins.isAttrs readiness then readiness.observedGeneration or null else null;
      pendingRestart = if builtins.isAttrs readiness then readiness.pendingRestart or null else null;
      dependentsWaitFor =
        if builtins.isAttrs readiness then readiness.dependentsWaitFor or null else null;
      isPointer = p: builtins.isString p && lib.hasPrefix "/" p;
      isPathForm =
        builtins.isAttrs ready
        &&
          builtins.attrNames ready == [
            "equals"
            "path"
          ]
        && isPointer ready.path
        && builtins.isString ready.equals;
      isPathNotForm =
        builtins.isAttrs ready
        &&
          builtins.attrNames ready == [
            "notEquals"
            "path"
          ]
        && isPointer ready.path
        && builtins.isString ready.notEquals;
      isPresentForm =
        builtins.isAttrs ready
        &&
          builtins.attrNames ready == [
            "path"
            "present"
          ]
        && isPointer ready.path
        && ready.present == true;
      isConditionForm =
        builtins.isAttrs ready
        && builtins.attrNames ready == [ "condition" ]
        && builtins.isAttrs ready.condition
        &&
          builtins.attrNames ready.condition == [
            "status"
            "type"
          ]
        && builtins.isString ready.condition.type
        && builtins.isString ready.condition.status;
      isEveryConditionForm =
        builtins.isAttrs ready
        && builtins.attrNames ready == [ "everyCondition" ]
        && isListedCondition ready.everyCondition
        && !(ready.everyCondition ? reason);

      # A failed entry is a condition with an optional reason, the same
      # condition in any entry of a list (`anyCondition`), or a path value.
      # The condition's status is required: a controller reports a
      # rejection as `Valid=False` or `Accepted=False`, and the status says
      # which side of the condition the rejection is. An `anyCondition` or
      # path entry may add `hint` with what to do next. A path entry may also
      # add `rejected = true` when the state is the controller's verdict on
      # the spec, and `message`, one JSON pointer or a list of them, whose
      # values the failure message quotes.
      isConditionMatch =
        c:
        builtins.isAttrs c
        && builtins.elem (builtins.attrNames c) [
          [
            "status"
            "type"
          ]
          [
            "reason"
            "status"
            "type"
          ]
        ]
        && builtins.isString c.type
        && builtins.isString c.status
        && (c.reason or null == null || builtins.isString c.reason);
      isListedCondition =
        c: builtins.isAttrs c && isPointer (c.path or null) && isConditionMatch (removeAttrs c [ "path" ]);
      isFailedCondition =
        e: builtins.isAttrs e && builtins.attrNames e == [ "condition" ] && isConditionMatch e.condition;
      isFailedAnyCondition =
        e:
        builtins.isAttrs e
        && builtins.attrNames (removeAttrs e [ "hint" ]) == [ "anyCondition" ]
        && isListedCondition e.anyCondition
        && isOptionalString (e.hint or null);
      pathEntryKeys = [
        "equals"
        "hint"
        "message"
        "path"
        "rejected"
      ];
      isPointerList = v: builtins.isList v && v != [ ] && builtins.all isPointer v;
      isFailedPath =
        e:
        builtins.isAttrs e
        && e ? path
        && e ? equals
        && builtins.all (k: builtins.elem k pathEntryKeys) (builtins.attrNames e)
        && isPointer e.path
        && builtins.isString e.equals
        && (e.rejected or null == null || builtins.isBool e.rejected)
        && isOptionalString (e.hint or null)
        && (e.message or null == null || isPointer e.message || isPointerList e.message);
      failedOk =
        failed == null
        || (
          builtins.isList failed
          && builtins.all (e: isFailedCondition e || isFailedAnyCondition e || isFailedPath e) failed
        );
      # `false` says the kind reports no generation. Null means "not set"
      # elsewhere in the library, so it cannot carry that meaning here.
      observedGenerationOk =
        observedGeneration == null || observedGeneration == false || isPointer observedGeneration;
      # A pending-restart state is a condition or a path value, as a failed
      # entry is. Either may add `hint` with how to restart the workload, and
      # the path form `message` pointers whose values the deploy quotes.
      isOptionalString = v: v == null || builtins.isString v;
      isPendingCondition =
        e:
        builtins.isAttrs e
        && e ? condition
        && builtins.all (
          k:
          builtins.elem k [
            "condition"
            "hint"
          ]
        ) (builtins.attrNames e)
        && isFailedCondition { inherit (e) condition; }
        && isOptionalString (e.hint or null);
      isPendingPath = e: isFailedPath e && !(e ? rejected);
      pendingRestartOk =
        pendingRestart == null || isPendingCondition pendingRestart || isPendingPath pendingRestart;
      # Drop a null reason, hint, or message, a false `rejected`, and wrap a
      # single message pointer in a list, so the annotation carries only the
      # keys the deploy reads.
      normalizeFailed =
        e:
        if e ? condition then
          { condition = lib.filterAttrs (_: v: v != null) e.condition; }
        else if e ? anyCondition then
          lib.filterAttrs (_: v: v != null) (
            e // { anyCondition = lib.filterAttrs (_: v: v != null) e.anyCondition; }
          )
        else
          lib.filterAttrs (k: v: v != null && (k != "rejected" || v)) (
            e // lib.optionalAttrs (builtins.isString (e.message or null)) { message = [ e.message ]; }
          );
      normalizedFailed = map normalizeFailed failed;
      normalizedPendingRestart =
        if pendingRestart ? condition then
          normalizeFailed { inherit (pendingRestart) condition; }
          // lib.optionalAttrs (pendingRestart.hint or null != null) { inherit (pendingRestart) hint; }
        else
          normalizeFailed pendingRestart;
    in
    if readiness == null then
      null
    else if
      !(isPathForm || isPathNotForm || isPresentForm || isConditionForm || isEveryConditionForm)
    then
      fail ''
        ${context}: readiness declaration for ${groupKind} must be one of
          { path = "/status/..."; equals = "<value>"; }
          { path = "/status/..."; notEquals = "<value>"; }
          { path = "/status/..."; present = true; }
          { condition = { type = "<Type>"; status = "True"; }; }
          { everyCondition = { path = "/status/..."; type = "<Type>"; status = "True"; }; }
        (path: a JSON pointer string starting with "/"; every value a string,
        and equals = "true" or "3" also matches a JSON true or 3 at the path;
        notEquals is ready while the path is absent or holds another value;
        present is ready once the path holds a value that is not null or empty;
        everyCondition is ready once the list at the path is not empty and every
        item in it has the condition in its own `conditions`;
        no other keys except the optional `failed`, `observedGeneration`,
        `pendingRestart`, and `dependentsWaitFor`)
      ''
    else if !failedOk then
      fail ''
        ${context}: readiness.failed for ${groupKind} must be a list whose entries are
          { condition = { type = "<Type>"; status = "False"; reason = "<Reason>"; }; }
          { anyCondition = { path = "/status/..."; type = "<Type>"; status = "False"; reason = "<Reason>"; }; hint = "<text>"; }
          { path = "/status/..."; equals = "<value>"; rejected = <bool>; hint = "<text>"; message = "/status/..."; }
        (reason is optional and matches any reason when omitted; anyCondition
        matches once one item in the list at the path has the condition in its own
        `conditions`; hint is optional and says what to do next; rejected and
        message are optional keys of a path entry: rejected = true says the state is
        the controller's verdict on the spec, and message is a JSON pointer, or a
        list of them, whose values the failure quotes; no other keys). Each entry names a state
        the controller does not leave on its own.
        Got: ${builtins.toJSON failed}
      ''
    else if !observedGenerationOk then
      fail ''
        ${context}: readiness.observedGeneration for ${groupKind} must be a JSON
        pointer string starting with "/", such as "/status/desiredGeneration", that
        names the status field where the controller reports the generation it has
        acted on. Set it to false when the kind reports no such field, and leave it
        out when the field is "/status/observedGeneration".
        Got: ${builtins.toJSON observedGeneration}
      ''
    else if !pendingRestartOk then
      fail ''
        ${context}: readiness.pendingRestart for ${groupKind} must be one of
          { condition = { type = "<Type>"; status = "True"; reason = "<Reason>"; }; hint = "<text>"; }
          { path = "/status/..."; equals = "<value>"; hint = "<text>"; message = "/status/..."; }
        (reason, hint, and message are optional: hint says how to restart the
        workload, and message is a JSON pointer, or a list of them, whose values
        the deploy quotes; no other keys). It names the state in which the
        controller has accepted the spec and the running workload still runs the
        previous one.
        Got: ${builtins.toJSON pendingRestart}
      ''
    else if dependentsWaitFor != null && dependentsWaitFor != "existence" then
      fail ''
        ${context}: readiness.dependentsWaitFor for ${groupKind} takes only
        "existence", which lets the objects that require the resource deploy once
        Kix has applied it. To make them wait until the resource is ready, remove
        dependentsWaitFor.
        Got: ${builtins.toJSON dependentsWaitFor}
      ''
    else
      ready
      // lib.optionalAttrs (failed != null && failed != [ ]) { failed = normalizedFailed; }
      // lib.optionalAttrs (observedGeneration != null) { inherit observedGeneration; }
      // lib.optionalAttrs (pendingRestart != null) { pendingRestart = normalizedPendingRestart; }
      // lib.optionalAttrs (dependentsWaitFor != null) { inherit dependentsWaitFor; };

  # Return `crRequires` when it is a list, and stop the build otherwise.
  validateCrRequires =
    fail: declaredBy: groupKind: crRequires:
    if builtins.isList crRequires then
      crRequires
    else
      fail {
        message = "${declaredBy}: crRequires for ${groupKind} must be a list of resources (got ${builtins.typeOf crRequires}).";
        fix = "Set crRequires to a list of resources, such as [ self.webhookCheck ].";
      };

  # Arguments `scope.mkCRD` and `scope.mkCRDRef` accept. `scope.mkCRDRef`
  # takes the CRD's identity as arguments and `scope.mkCRD` reads it from
  # `spec`.
  crdSharedArguments = [
    "factBehavior"
    "readiness"
    "usesAtLeast"
    "holdsData"
    "replaceOnChange"
    "crRequires"
    "controller"
  ];
  mkCRDArguments = [
    "spec"
    "labels"
    "annotations"
    "ownership"
  ]
  ++ crdSharedArguments;
  mkCRDRefArguments = [
    "group"
    "kind"
    "plural"
    "version"
    "servedVersions"
    "crdScope"
    "installedBy"
    "definition"
  ]
  ++ crdSharedArguments;

  # Return `null` when every name in `args` is in `accepted`, or fail naming
  # the unknown ones. `site` is the builder, such as `scope.mkCRD`, and
  # `declares` names the kind being declared.
  refuseUnknownCrdArguments =
    {
      fail,
      site,
      declares,
      accepted,
      args,
    }:
    let
      unknown = builtins.filter (n: !(builtins.elem n accepted)) (builtins.attrNames args);
      list = names: builtins.concatStringsSep ", " names;
    in
    if unknown == [ ] then
      null
    else
      fail {
        id = "K9267";
        message = "${site} for ${declares} received unknown argument(s): ${list unknown}.";
        fix = "Rename or remove the unknown argument(s). Accepted arguments: ${list accepted}.";
      };

  # Return `holdsData` for the kind `group`/`kind`, and stop the build when
  # it is neither a boolean nor a function from a custom resource's manifest
  # to a boolean. A kind in a group whose kinds Kix knows takes no
  # `holdsData`, because Kix decides from each object's shape. With
  # `required`, any other kind must set it.
  validateHoldsData =
    {
      fail,
      declaredBy,
      group,
      kind,
      required,
    }:
    holdsData:
    let
      isCustom = facts.isForeignGroup "${group}/v1";
    in
    if holdsData == null then
      if required && isCustom then
        fail {
          id = "K0951";
          message = "${declaredBy} does not set holdsData for ${group}/${kind}. Kix uses holdsData to flag resources that store data before deleting or replacing them.";
          fix = "Add holdsData = true when deleting a ${kind} loses data stored nowhere else, such as a database, volume, storage pool, or message queue. Add holdsData = false when it does not, such as monitoring rules, certificates, policies, routes, or configuration. If the answer depends on the resource spec, set holdsData to a function (cr: ...) that returns true or false.";
        }
      else
        null
    else if !builtins.isBool holdsData && !builtins.isFunction holdsData then
      fail {
        message = "${declaredBy}: holdsData for ${group}/${kind} must be true, false, or a function, got ${builtins.toJSON holdsData}.";
        fix = "Set holdsData to true when deleting a ${kind} loses data (such as a database or storage pool), or false when it does not. If the answer depends on the resource spec, set holdsData to a function (cr: ...) that returns true or false.";
      }
    else if !isCustom then
      fail {
        message = "${declaredBy}: holdsData is not accepted for ${group}/${kind}. Kix already determines whether resources in ${group} hold data.";
        fix = "Remove holdsData from this declaration.";
      }
    else
      holdsData;

  # Return `replaceOnChange` as a list of field paths, each a list of keys,
  # and stop the build when it is anything else. An entry is a dotted path
  # (`"spec"`, `"spec.storage.storageClass"`) or a list of keys, which names
  # a key with a dot in it (`[ "metadata" "labels" "app.kubernetes.io/version" ]`).
  # A kind in a group whose kinds Kix knows takes none, because Kix keeps
  # its own list of those kinds' fixed fields.
  validateReplaceOnChange =
    {
      fail,
      declaredBy,
      group,
      kind,
    }:
    replaceOnChange:
    let
      listed = if replaceOnChange == null then [ ] else replaceOnChange;
      pathOf =
        entry:
        if builtins.isString entry then
          lib.splitString "." entry
        else if builtins.isList entry then
          entry
        else
          [ ];
      valid =
        entry:
        let
          keys = pathOf entry;
        in
        keys != [ ] && builtins.all (k: builtins.isString k && k != "") keys;
      wrong = builtins.filter (e: !(valid e)) listed;
    in
    if !builtins.isList listed then
      fail {
        message = "${declaredBy}: replaceOnChange for ${group}/${kind} must be a list of field paths, got ${builtins.typeOf listed}.";
        fix = "Set replaceOnChange to a list of field paths, such as [ \"spec\" ]. When a field or label name contains a dot, write that path as a list of strings, such as [ [ \"metadata\" \"labels\" \"app.kubernetes.io/version\" ] ].";
      }
    else if wrong != [ ] then
      fail {
        message = "${declaredBy}: replaceOnChange for ${group}/${kind} contains an invalid field path: ${builtins.toJSON (builtins.head wrong)}.";
        fix = "Write each path as a non-empty dotted string (such as \"spec.source\", with no leading, trailing, or consecutive dots), or as a non-empty list of strings when a name contains a dot (such as [ \"metadata\" \"labels\" \"app.kubernetes.io/version\" ]).";
      }
    else if listed != [ ] && !(facts.isForeignGroup "${group}/v1") then
      fail {
        message = "${declaredBy}: replaceOnChange is not accepted for ${group}/${kind}. Kix already tracks immutable fields for kinds in ${group}.";
        fix = "Remove replaceOnChange from this declaration.";
      }
    else
      map pathOf listed;

  # Return `controller` as a list of workloads, and stop the build when it is
  # anything other than null, a workload, or a list of workloads. A workload
  # is a Deployment, StatefulSet, or DaemonSet, or an import marker for one
  # that runs outside Kix.
  validateController =
    fail: declaredBy: groupKind: controller:
    let
      listed =
        if controller == null then
          [ ]
        else if builtins.isList controller then
          controller
        else
          [ controller ];
      isWorkload =
        r:
        builtins.isAttrs r
        && r ? outPath
        && (
          builtins.elem (r.kind or null) workloadKinds.servingKinds || (r.kind or null) == "PackageInstance"
        );
      wrong = builtins.filter (r: !(isWorkload r)) listed;
      describe =
        r:
        if builtins.isAttrs r && r ? kind then
          "${r.kind} ${builtins.toJSON (r.name or null)}"
        else
          "type ${builtins.typeOf r}";
    in
    if wrong == [ ] then
      listed
    else
      fail {
        message = "${declaredBy}: controller for ${groupKind} must be a workload or list of workloads (got ${describe (builtins.head wrong)}).";
        fix = "Set controller to the Deployment, StatefulSet, or DaemonSet that reconciles or reads ${groupKind} objects (such as self.operator), a workload imported with kix.mkImport, or a list of them. Set controller to null when no workload in the cluster handles this kind, or when another package runs the controller and cannot be referenced here.";
      };

  # Stop the build for a `scope.mkCRD` or `scope.mkCRDRef` that does not set
  # `controller`. A missing answer and `null` mean different things: `null`
  # says that nothing in the cluster reconciles the kind.
  missingController =
    fail: declaredBy: groupKind:
    fail {
      id = "K2788";
      message = "${declaredBy} does not set controller for ${groupKind}. Kix creates custom resources after their controller is ready and deletes them before it, so the controller can remove their finalizers.";
      fix = "Set controller to the Deployment, StatefulSet, or DaemonSet that reconciles or reads ${groupKind} objects (such as controller = self.operator;), a workload imported with kix.mkImport, or a list of them. Set controller = null; when no workload in the cluster handles this kind, or when another package runs the controller and cannot be referenced here.";
    };

  # Validate what a package declares about the custom kind `group`/`kind`
  # and return the declaration record that `mkCRDBuilders` reads:
  #
  # - `declaredBy` names the declaration in errors, such as
  #   "scope.mkCRDRef in ns/instance".
  # - `factBehavior` is the endpoint handling of the kind's controller,
  #   which each custom resource seal reads.
  # - `readiness` is the rule stamped as `kix.run/readiness` on each custom
  #   resource, for operators that do not use standard `Ready` or
  #   `Available` conditions (`validateReadiness`). A custom resource's own
  #   `readiness` argument replaces it.
  # - `usesAtLeast` is a function `cr: { <ResourceQuota key> = <quantity>; }`
  #   returning the least the operator always uses for a custom resource,
  #   keyed like a ResourceQuota's `spec.hard`. `buildCluster` checks
  #   namespace ResourceQuotas with it.
  # - `holdsData` says whether each custom resource holds data that removing
  #   it can lose, as a boolean or a function `cr: bool`. It is written on
  #   each custom resource as `kix.run/holds-data`.
  # - `replaceOnChange` lists the fields whose change makes a deploy delete
  #   a custom resource and create it again, because its operator refuses
  #   or undoes a change to them. It is written in each custom resource's
  #   `kix.run/fixed-fields` record.
  # - `crRequires` lists resources every custom resource requires, such as
  #   a Job that checks the operator's admission webhook serves.
  # - `controllers` lists the workloads that handle custom resources of the
  #   kind. Every custom resource requires them, so a deploy creates it
  #   after its controller and deletes it before.
  #
  # Every error goes through the caller's `fail`, so it names the declaring
  # instance. Forcing the record runs every check except the one on
  # `factBehavior`, which runs when a custom resource reads it. The front
  # ends force the record when the package is evaluated, so a wrong
  # declaration fails even when no custom resource of the kind is built.
  #
  # `accepted` lists the argument names the front end takes, and `site`
  # names the front end when another name is given. Null skips that check.
  # `requireController` and `requireHoldsData` say whether `args` must set
  # `controller` and, for a kind in a custom group, `holdsData`.
  declareKind =
    {
      fail,
      declaredBy,
      group,
      kind,
      site ? null,
      accepted ? null,
      requireController ? true,
      requireHoldsData ? true,
    }:
    args:
    let
      groupKind = "${group}/${kind}";
      declaration = {
        _type = "kix-kind-declaration";
        inherit group kind declaredBy;
        factBehavior =
          if args.factBehavior or null == null then
            null
          else
            facts.validateBehavior fail declaredBy groupKind args.factBehavior;
        readiness = validateReadiness fail declaredBy groupKind (args.readiness or null);
        usesAtLeast = args.usesAtLeast or null;
        holdsData = validateHoldsData {
          inherit
            fail
            declaredBy
            group
            kind
            ;
          required = requireHoldsData;
        } (args.holdsData or null);
        replaceOnChange = validateReplaceOnChange {
          inherit
            fail
            declaredBy
            group
            kind
            ;
        } (args.replaceOnChange or null);
        crRequires = validateCrRequires fail declaredBy groupKind (args.crRequires or [ ]);
        controllers =
          if requireController && !(args ? controller) then
            missingController fail declaredBy groupKind
          else
            validateController fail declaredBy groupKind (args.controller or null);
      };
      unknownArguments =
        if accepted == null then
          null
        else
          refuseUnknownCrdArguments {
            inherit
              fail
              site
              accepted
              args
              ;
            declares = groupKind;
          };
    in
    # The first wrong argument in this list is the one reported.
    builtins.foldl' (checked: v: builtins.seq v checked) declaration [
      unknownArguments
      declaration.replaceOnChange
      declaration.holdsData
      declaration.readiness
      declaration.crRequires
      declaration.controllers
    ];

  # Return the kind record that each custom resource of the kind passes to
  # `mkResource` as `_crd`: the facts of `declaration` that the resource
  # reads.
  crdRecordOf = declaration: {
    inherit (declaration)
      declaredBy
      controllers
      holdsData
      replaceOnChange
      factBehavior
      usesAtLeast
      ;
  };

  # Return `{ version; servedVersions; crdScope; }` of a CustomResourceDefinition
  # `spec`, as `mkCRDBuilders` takes them. `version` is the storage version,
  # because the served versions are not necessarily listed in stability
  # order. A spec that marks no version as storage gives its first version,
  # and a spec with no versions gives null.
  crdVersionsOf =
    spec:
    let
      versions = spec.versions or [ ];
      storage = builtins.filter (v: v.storage or false) versions;
    in
    {
      version =
        if storage != [ ] then
          (builtins.head storage).name
        else if versions != [ ] then
          (builtins.head versions).name
        else
          null;
      servedVersions = map (v: v.name) (builtins.filter (v: v.served or true) versions);
      crdScope = spec.scope or "Namespaced";
    };

  # Return `{ cr, mkCR }`, the builders for custom resources of the kind
  # that `declaration` (from `declareKind`) describes. `crdOrRef` is the
  # CustomResourceDefinition, or the import marker that stands for one
  # installed outside Kix.
  mkCRDBuilders =
    {
      crdOrRef,
      declaration,
      # Default API version for custom resources of the kind, normally the
      # CRD's storage version.
      version,
      # Versions the CRD serves. `cr` refuses any other, so a wrong version
      # fails the build instead of every apply of the custom resource.
      servedVersions,
      crdScope,
      # What lists the served versions, named in the unserved-version error.
      servedBy ? declaration.declaredBy,
      # Appended to the unserved-version message when the declaration, not
      # the custom resource, may be what is wrong. Null when the served
      # versions come from a CustomResourceDefinition spec.
      unservedFix ? null,
      # Appended to every CR's `requires` after the CRD (a chart's workloads,
      # any of which can be the CRD's webhook).
      extraRequires ? [ ],
    }:
    let
      inherit (declaration) group kind;

      # A CR can override the default version, normally the CRD's storage
      # version, with another served one. `consumer` is "ns/instance" when
      # the CR is built through mkCR, null when through `cr` directly.
      checkServed =
        consumer: args: v:
        if builtins.elem v servedVersions then
          v
        else
          fail {
            instance = consumer;
            message =
              "${kind} ${
                builtins.toJSON (args.name or null)
              }: version \"${v}\" is not one that ${servedBy} lists as served for ${group}/${kind} ("
              + builtins.concatStringsSep ", " servedVersions
              + ").";
            fix =
              "Set version on the custom resource to one of these, or leave it unset for ${version}."
              + lib.optionalString (unservedFix != null) " ${unservedFix}";
          };

      # A custom resource may pass its own `readiness`, which replaces the
      # kind's rule for that resource. A kind whose ready state depends on the
      # resource's spec, such as a VirtualMachine that should run or stay
      # stopped, needs one. It goes through the same validation as the kind's,
      # and its errors go through `failHere`, which names the instance that
      # builds the resource.
      readinessFor =
        failHere: args:
        if args.readiness or null == null then
          declaration.readiness
        else
          validateReadiness failHere "${kind} ${
            builtins.toJSON (args.name or null)
          }" "${group}/${kind}" args.readiness;

      # Build a custom resource for `consumer`, "ns/instance" or null, whose
      # errors go through `failHere`.
      crFor =
        consumer: failHere: args:
        let
          readiness = readinessFor failHere args;
        in
        removeAttrs args [
          "version"
          "readiness"
        ]
        // {
          apiVersion = "${group}/${checkServed consumer args (args.version or version)}";
          inherit kind;
          requires =
            (args.requires or [ ])
            ++ declaration.crRequires
            ++ declaration.controllers
            ++ [ crdOrRef ]
            ++ extraRequires;
        }
        // {
          _crd = crdRecordOf declaration;
        }
        // lib.optionalAttrs (readiness != null) {
          annotations = (args.annotations or { }) // {
            ${kixKeys.readiness} = builtins.toJSON readiness;
          };
        };

      cr = crFor null fail;

      mkCR =
        consumerScope: args:
        let
          consumer =
            if consumerScope ? namespaceName && consumerScope ? instanceName then
              "${consumerScope.namespaceName}/${consumerScope.instanceName}"
            else
              null;
          # Name scope.mkCR, the builder the package called, in errors.
          enriched = crFor consumer (consumerScope.fail or fail) args // {
            _builder = "scope.mkCR";
          };
        in
        if crdScope == "Cluster" then
          consumerScope.mkClusterResource enriched
        else
          consumerScope.mkResource enriched;
    in
    {
      inherit cr mkCR;
    };

  # Build an import marker and `{ cr, mkCR }` builders for a CRD installed
  # outside Kix. Used by `scope.mkCRDRef` and `kix.mkImport { crds }`. `args`
  # gives the CRD's identity and the `declareKind` arguments.
  mkCRDRefHandle =
    {
      mkResource,
      instanceName,
      namespaceName,
      site ? "scope.mkCRDRef",
      # The caller's `fail`, which puts the instance on the error record.
      fail,
      # Whether the declaration must set `controller`. `kix.mkImport` `crds`
      # entries need not, because the import stands for the external system
      # that installs and reconciles them.
      requireController ? true,
    }:
    args@{
      group,
      kind,
      plural,
      # Default API version for custom resources of this kind (required).
      version ? null,
      # Every API version the CRD serves for this kind that custom resources
      # may name. Must include `version`. Defaults to `[ version ]`.
      servedVersions ? null,
      crdScope ? "Namespaced",
      installedBy ? null,
      # The CustomResourceDefinition itself, whose schemas the build checks
      # custom resources against. Kix does not deploy it.
      definition ? null,
      ...
    }:
    let
      declaredBy = "${site} in ${namespaceName}/${instanceName}";
      who = "${site} ${group}/${kind}";
      isApiVersion = v: builtins.isString v && builtins.match "[a-z]([-a-z0-9]*[a-z0-9])?" v != null;
      _validatedVersion =
        if version == null then
          fail {
            message = "${who}: version is not set. Kix does not install this CRD, so it cannot read the version, and a wrong one fails every apply of this kind.";
            fix = "Set version to the API version the CustomResourceDefinition serves for this kind (for example \"v1\" or \"v1beta1\").";
          }
        else if !(isApiVersion version) then
          fail "${who}: version ${builtins.toJSON version} is not an API version. Kubernetes API versions are lowercase RFC 1035 labels, such as \"v1\" or \"v1beta1\"."
        else
          version;
      _validatedServed =
        let
          listed = if servedVersions == null then [ _validatedVersion ] else servedVersions;
          invalid = builtins.filter (v: !(isApiVersion v)) listed;
        in
        if !(builtins.isList listed) then
          fail {
            message = "${who}: servedVersions is a ${builtins.typeOf listed}.";
            fix = "Set servedVersions to a list of API versions, such as [ \"v1\" \"v1beta1\" ].";
          }
        else if invalid != [ ] then
          fail "${who}: servedVersions entries ${builtins.toJSON invalid} are not API versions. Kubernetes API versions are lowercase RFC 1035 labels, such as \"v1\" or \"v1beta1\"."
        else if !(builtins.elem _validatedVersion listed) then
          fail {
            message = "${who}: servedVersions ${builtins.toJSON listed} does not include version \"${_validatedVersion}\".";
            fix = "Add it, or set version to one of the listed versions.";
          }
        else
          lib.unique listed;
      _validatedScope =
        if crdScope == "Namespaced" || crdScope == "Cluster" then
          crdScope
        else
          fail {
            message = "${who}: crdScope is ${builtins.toJSON crdScope}.";
            fix = "Use \"Namespaced\" or \"Cluster\", as the CustomResourceDefinition's spec.scope says.";
          };

      _validatedDefinition =
        let
          spec = definition.spec or { };
          names = map (v: v.name) (spec.versions or [ ]);
          absent = lib.subtractLists names _validatedServed;
        in
        if definition == null then
          null
        else if (definition.kind or null) != "CustomResourceDefinition" then
          fail {
            message = "${who}: definition is not a CustomResourceDefinition.";
            fix = "Set definition to the manifest of the CRD, such as `builtins.fromJSON (builtins.readFile ./${plural}.json)`.";
          }
        else if (spec.group or null) != group || (spec.names.kind or null) != kind then
          fail {
            message = "${who}: definition is the CustomResourceDefinition of ${spec.group or "?"}/${spec.names.kind or "?"}.";
            fix = "Pass the CustomResourceDefinition of ${group}/${kind}.";
          }
        else if absent != [ ] then
          fail {
            message = "${who}: definition has no version ${lib.concatStringsSep ", " absent}. It has ${lib.concatStringsSep ", " names}.";
            fix = "Pass the CustomResourceDefinition of the release that runs in the cluster, or correct version and servedVersions.";
          }
        else
          definition;

      declaration = declareKind {
        inherit
          fail
          site
          declaredBy
          group
          kind
          requireController
          ;
        accepted = mkCRDRefArguments;
      } args;

      crdName = "${plural}.${group}";
      groupSlug = builtins.replaceStrings [ "." ] [ "-" ] group;
      # Scope the marker name to the declaring instance so two instances in the
      # same namespace do not collide.
      markerName = "crd-ref-${instanceName}-${plural}-${groupSlug}";

      installedByList =
        if installedBy == null then
          [ ]
        else if builtins.isList installedBy then
          installedBy
        else
          [ installedBy ];

      marker = builtins.seq declaration (
        builtins.seq _validatedServed (
          builtins.seq _validatedScope (
            mkImportMarker { inherit mkResource namespaceName; } {
              inherit markerName;
              importKind = "CustomResourceDefinition";
              importApiVersion = "apiextensions.k8s.io/v1";
              importName = crdName;
              extraAnnotations = {
                ${kixKeys.crdKind} = kind;
                ${kixKeys.crdVersion} = _validatedVersion;
                ${kixKeys.crdScope} = _validatedScope;
                ${kixKeys.crdServedVersions} = builtins.concatStringsSep "," _validatedServed;
              };
              extraRequires = installedByList;
            }
          )
        )
      );

      crdBuilders = mkCRDBuilders {
        crdOrRef = marker;
        inherit declaration;
        version = _validatedVersion;
        servedVersions = _validatedServed;
        crdScope = _validatedScope;
        unservedFix = "If the CustomResourceDefinition serves it, add it to that declaration's servedVersions.";
      };
    in
    marker
    // {
      out = marker.out // crdBuilders;
      _crdDefinition = _validatedDefinition;
    };
}
