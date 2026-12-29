# Seal Kubernetes manifests into store files (`mkResource`), with what sealing
# needs: the `out` surface, the two hashes, the dependency record, typed facts
# at the seal, and import markers.
#
# A resource's identity is the store path of its sealed manifest. Its
# dependencies are the resource store paths in the manifest's string context,
# plus its `requires` and `extraDeps`. `kix.run/depends-on` records each one as
# a bare hash (found in the context), `requires:`, `controller:` (a custom
# resource's controller), or `extra:`. The CLI orders on every entry alike. A
# network policy drops the context of its `spec`, because the pods it selects
# depend on the policy, and the deploy orders them after it.
#
# `out.identityHash` changes when the object or anything it depends on
# changes, and orders the deploy. `out.contentHash` (`contentHashOf`) hashes the
# manifest without string context and without the `kix.run/*` keys other than
# `contentKeys`, so a pod template checksum moves only when the data a pod
# reads moves. `kix.run/rerun-hash` (`rerunHashOf`) folds a Job's content hash
# with those of the Kix-built Secrets and ConfigMaps its pod reads.
#
# Address fields of `out` mint endpoint facts. A conducting resource forwards
# the facts it absorbed, and every fact token is stripped before
# `builtins.toFile`, so facts never enter the store graph.
#
# This file is in Ring 0 and imports only `core/`. Its annotations and the
# `depends-on` format are read by the CLI, so coordinate a change with `cli/`.

{ lib }:

let
  inherit (import ./error.nix { inherit lib; }) fail ownWarnings;
  kixAnnotations = import ./annotations.nix;
  kixKeys = kixAnnotations.keys;
in
rec {

  # Return the resource that an entry of a `requires` or `extraDeps` list
  # stands for. A dependency's view stands for the resource its dependents
  # order after. Every other entry stands for itself.
  orderTarget =
    dep: if builtins.isAttrs dep && (dep._type or "") == "k8s-instance" then dep._deployRoot else dep;

  # Return the resources that the entries of `deps` stand for. `list` names
  # the list in errors, such as "`requires` of Job 'migrate'". An entry may be
  # null, for a part that the package leaves out.
  resourcesIn =
    { fail, list }:
    deps:
    map (
      dep:
      if builtins.isAttrs dep && dep ? outPath then
        dep
      else
        fail {
          id = "K1631";
          message = "${list} contains a ${
            if builtins.isAttrs dep then "set that is not a resource" else builtins.typeOf dep
          }.";
          fix = "List resources and dependencies, such as `self.deployment`. An entry can also be null.";
        }
    ) (builtins.filter (dep: dep != null) (map orderTarget deps));

  facts = import ./facts.nix { inherit lib; };

  markers = import ./markers.nix { inherit lib; };

  normalize = import ./normalize.nix { inherit lib; };

  podSpecReader = import ./pod-spec.nix { inherit lib; };
  workloadKinds = import ./workload-kinds.nix { inherit lib; };
  kindFacts = import ./kind-facts.nix { inherit lib; };
  util = import ./util.nix { inherit lib; };

  # Return the name of the store file that holds a resource's sealed
  # manifest. `podReadContentHashes` finds a Kix-built object by this name in
  # the string context of a reference to it.
  identityFilePrefix = kind: "k8s-${kind}-";
  identityFileName =
    kind: nsKey: name:
    "${identityFilePrefix kind}${nsKey}-${name}";

  clusterScoped = {
    _type = "k8s-cluster-scoped";
    __toString = _: "";
    name = null;
  };

  validKixKeys = [
    "namespace"
    "source"
    "reflected"
    "serviceAccountNamespace"
  ];

  stripKixMeta =
    value:
    if builtins.isAttrs value then
      let
        _kixCheck =
          if value ? _kix then
            let
              unknown = builtins.filter (k: !(builtins.elem k validKixKeys)) (builtins.attrNames value._kix);
            in
            if unknown != [ ] then
              fail {
                message = "resource manifest contains an internal `_kix` attribute with unknown key(s): ${builtins.concatStringsSep ", " unknown} (expected only: ${builtins.concatStringsSep ", " validKixKeys}).";
                fix = "Remove `_kix` from your manifest data, or if you are constructing a reference helper fragment, use only the keys above.";
              }
            else
              null
          else
            null;
      in
      builtins.seq _kixCheck (lib.mapAttrs (_: stripKixMeta) (removeAttrs value [ "_kix" ]))
    else if builtins.isList value then
      map stripKixMeta value
    else
      value;

  # Return whether `apiVersion` and `kind` name a network policy kind.
  isNetworkPolicy =
    { apiVersion, kind }: builtins.elem "${util.groupOf apiVersion}/${kind}" networkPolicyKindIds;

  # List the network policy kinds Kix knows, as "<group>/<Kind>".
  networkPolicyKindIds = [
    "networking.k8s.io/NetworkPolicy"
    "cilium.io/CiliumNetworkPolicy"
    "cilium.io/CiliumClusterwideNetworkPolicy"
  ];

  inherit (util) discardContextDeep;

  # Attach `ctx` to every string in `value`. A number or a boolean cannot
  # carry string context, so a consumer that reads one from `.manifest`
  # gets no dependency on the resource.
  attachCtxDeep =
    ctx: value:
    if value == null then
      null
    else if builtins.isString value then
      builtins.appendContext value ctx
    else if builtins.isAttrs value then
      lib.mapAttrs (_: attachCtxDeep ctx) value
    else if builtins.isList value then
      map (attachCtxDeep ctx) value
    else
      value;

  extractStoreHash =
    path: builtins.substring 11 32 (builtins.unsafeDiscardStringContext (toString path));

  # Return the SHA-256 of a manifest's own content, which `out.contentHash`
  # carries. It leaves out every `kix.run/*` annotation and label except
  # `kixAnnotations.contentKeys`, and drops the string context that records
  # dependencies. A change below the resource in the graph, or a new Kix
  # annotation, therefore leaves the hash unchanged.
  contentHashOf =
    manifest:
    let
      isKixKey =
        k: lib.hasPrefix "${kixAnnotations.domain}/" k && !(builtins.elem k kixAnnotations.contentKeys);
      ownEntries = attrs: lib.filterAttrs (k: _: !(isKixKey k)) attrs;
      metadata = manifest.metadata or { };
      ownMetadata =
        removeAttrs metadata [
          "annotations"
          "labels"
        ]
        // lib.optionalAttrs (ownEntries (metadata.annotations or { }) != { }) {
          annotations = ownEntries metadata.annotations;
        }
        // lib.optionalAttrs (ownEntries (metadata.labels or { }) != { }) {
          labels = ownEntries metadata.labels;
        };
    in
    builtins.hashString "sha256" (
      builtins.unsafeDiscardStringContext (builtins.toJSON (manifest // { metadata = ownMetadata; }))
    );

  # Return the own content hash of each Kix-built Secret and ConfigMap that
  # `podSpec` reads, keyed by `<kind>/<name>`. A reference names a Kix-built
  # object when its string context carries that object's identity file, which
  # holds the object's sealed manifest. A Secret from `mkSecretRef` carries an
  # import marker instead, and a plain string carries no context, so Kix does
  # not know their content and leaves them out.
  podReadContentHashes =
    podSpec:
    builtins.listToAttrs (
      builtins.concatMap (
        read:
        let
          plainName = builtins.unsafeDiscardStringContext read.name;
          files = builtins.filter (p: lib.hasPrefix (identityFilePrefix read.kind) (markers.pathName p)) (
            builtins.attrNames (builtins.getContext read.name)
          );
          manifests = builtins.filter (
            m:
            (m.apiVersion or null) == "v1"
            && (m.kind or null) == read.kind
            && (m.metadata.name or null) == plainName
          ) (map (p: builtins.fromJSON (builtins.unsafeDiscardStringContext (builtins.readFile p))) files);
        in
        map (m: lib.nameValuePair "${read.kind}/${plainName}" (contentHashOf m)) manifests
      ) (builtins.filter (read: builtins.isString read.name) (podSpecReader.reads podSpec))
    );

  # Return the `kix.run/rerun-hash` of a manifest. It is the manifest's own
  # content hash, folded with the content hashes of the Kix-built Secrets and
  # ConfigMaps its pod reads, so a Job reruns when any of them changes. A
  # manifest whose pod reads none of them keeps its own content hash.
  rerunHashOf =
    manifest:
    let
      own = contentHashOf manifest;
      reads = podReadContentHashes (podSpecReader.podSpecOf manifest);
    in
    if reads == { } then own else builtins.hashString "sha256" (builtins.toJSON { inherit own reads; });

  # Return whether `v` has the form a deploy can compare: numbers separated
  # by dots, and an optional suffix such as `-IV2`. Every version that
  # `kix.image.version` returns has it.
  isDataVersion =
    v: builtins.isString v && builtins.match "[0-9]+([.][0-9]+)*(-[0-9A-Za-z.-]+)?" v != null;

  # Return whether a manifest holds data, as `kix.run/holds-data` records it:
  # `declared` (the kind's `holdsData`) when it is set, and otherwise what
  # `kindFacts.holdsData` says about a built-in kind.
  holdsDataOf =
    declared: manifest: if declared != null then declared else kindFacts.holdsData manifest;

  mkImportResource =
    {
      name,
      namespace,
      apiVersion ? "",
      kind ? "",
      spec ? { },
      data ? { },
      stringData ? { },
      labels ? { },
      annotations ? { },
      outputs ? { },
      requires ? [ ],
      extraDeps ? [ ],
      extra ? { },
      clusterDomain ? "cluster.local",
    }:
    let
      isClusterScoped = builtins.isAttrs namespace && (namespace._type or "") == "k8s-cluster-scoped";
      isNsResource = builtins.isAttrs namespace && namespace ? outPath;
      nsKey =
        if isClusterScoped then
          "_cluster_"
        else if isNsResource then
          namespace.name or "ns"
        else
          namespace;

      autoSelector =
        if spec ? selector.matchLabels then
          spec.selector.matchLabels
        else if labels != { } then
          labels
        else
          null;

      # Imported Services with selectors supply endpoint facts for network
      # policy derivation even though Kix does not seal or deploy them.
      # `imported` tells the netpol plugin that Kix does not deploy the pods.
      _importFactCtx =
        if kind == "Service" && (spec.selector or { }) != { } then
          facts.mkFact "endpoint" {
            inherit name;
            imported = true;
            namespace = toString nsKey;
            selector = spec.selector;
            ports = spec.ports or [ ];
          }
        else
          { };

      attachFactCtx = value: builtins.appendContext (toString value) _importFactCtx;

      autoOut = {
        inherit name;
        fqdn = attachFactCtx (if isClusterScoped then name else "${name}.${nsKey}.svc.${clusterDomain}");
      }
      // lib.optionalAttrs (autoSelector != null) {
        selector = autoSelector;
      };

      userOut = lib.mapAttrs (
        _: v:
        if facts.isStructural v then
          facts.refOnly (attachFactCtx (toString v.value))
        else
          attachFactCtx (toString v)
      ) outputs;
    in
    {
      _type = "k8s-resource-ref";
      inherit
        name
        namespace
        kind
        apiVersion
        ;
      out = autoOut // userOut;
      factTokens = lib.optionalAttrs (_importFactCtx != { }) { endpoint = _importFactCtx; };
      requires = [ ];
    };

  mkResource =
    {
      apiVersion,
      kind,
      name,
      namespace,
      spec ? { },
      data ? { },
      stringData ? { },
      labels ? { },
      annotations ? { },
      outputs ? { },
      requires ? [ ],
      extraDeps ? [ ],
      # Store paths referenced by the sealed manifest without adding a
      # `kix.run/depends-on` entry (such as `kix-packages.json` on Activation).
      storeReferences ? [ ],
      extra ? { },
      clusterDomain ? "cluster.local",
      # Endpoint fact behavior of this object, which replaces the one in
      # `_crd`. Null falls back to `_crd`, then to `facts.conducts`.
      factBehavior ? null,
      # Function `cr: { <ResourceQuota key> = <quantity>; }`, which replaces
      # the one in `_crd`, or null. `buildCluster` calls it on the rendered
      # manifest to check namespace ResourceQuotas.
      usesAtLeast ? null,
      # The kind record (`crdRecordOf`), set only by the typed CRD builders
      # (`cr` and `mkCR`) and by `importChart` for the kinds it declares, not
      # by packages: `{ declaredBy; holdsData; controllers; replaceOnChange;
      # factBehavior; usesAtLeast; }`. It holds the declaration the kind
      # comes from, its `holdsData` (a boolean, a function of the manifest,
      # or null), the workloads that handle it, the fields whose change makes
      # a deploy replace the object (`validateReplaceOnChange`), and the
      # kind's endpoint fact behavior and least quota use. `holdsData` is
      # written as `kix.run/holds-data` (see `holdsDataOf`), and each
      # controller as a `controller:` entry of `kix.run/depends-on`.
      _crd ? null,
      # Field paths (`ownership.cede = [ "spec.versions" "webhooks[*].rules" ]`)
      # that another controller takes over after creation. When a subsequent
      # apply hits a field-ownership conflict limited to these paths, deploy
      # retries without them.
      ownership ? { },
      # "keep" to leave the object on the cluster when it leaves the build,
      # for an object that outlives the package, such as configuration
      # another tool merges into a component the cluster cannot run without.
      whenRemoved ? null,
      # The version the data of this object belongs to, such as "9.2", for
      # software that cannot open data a newer version of it has written, or
      # null when that is not so or the version is not known. Give only the
      # part of the version from which an older one refuses the data. A deploy
      # stops before it applies an older version than the live object has.
      dataVersion ? null,
    }@args:
    let
      requires = map orderTarget (args.requires or [ ]);
      extraDeps = map orderTarget (args.extraDeps or [ ]);

      # A spec the caller passes is rendered even when empty, because some
      # kinds require the field (StackGres SGPoolingConfig, SGScript). A
      # caller that has no spec leaves the argument out.
      hasSpec = args ? spec;
      kindHoldsData = if _crd == null then null else _crd.holdsData;
      behavior = if factBehavior != null then factBehavior else _crd.factBehavior or null;
      leastUse = if usesAtLeast != null then usesAtLeast else _crd.usesAtLeast or null;
      # A kind may answer per object, with a function of the manifest.
      holdsData =
        if !builtins.isFunction kindHoldsData then
          kindHoldsData
        else
          let
            answer = kindHoldsData rawManifest;
          in
          if builtins.isBool answer then
            answer
          else
            fail {
              message = "${kind} '${name}': the holdsData function on ${_crd.declaredBy} returned ${builtins.toJSON answer} instead of true or false.";
              fix = "Change the holdsData function to return true when deleting the resource loses data, or false when it does not.";
            };
      cede = ownership.cede or [ ];
      _removalAndOwnershipCheck =
        if whenRemoved != null && whenRemoved != "keep" then
          fail {
            message = "${kind} '${name}' sets `whenRemoved` to ${builtins.toJSON whenRemoved}; `whenRemoved` must be `\"keep\"` or `null`.";
            fix = "Set `whenRemoved = \"keep\";` to keep this resource on the cluster if it is removed from the build, or remove `whenRemoved` so `kix deploy --prune` and `kix gc` can delete it.";
          }
        else if dataVersion != null && !(isDataVersion dataVersion) then
          fail {
            message = "${kind} '${name}' sets `dataVersion` to ${builtins.toJSON dataVersion}, which is not a version Kix can compare.";
            fix = "Set `dataVersion` to a string of numbers separated by dots, with an optional suffix of letters, digits, dots, and hyphens after a `-` (such as `\"9.2\"` or `\"4.4-IV2\"`), or to `null` when the version is not known.";
          }
        else if builtins.attrNames ownership != (if ownership == { } then [ ] else [ "cede" ]) then
          fail {
            message = "${kind} '${name}' sets `ownership` keys ${builtins.toJSON (builtins.attrNames ownership)}; `ownership` accepts only `cede`.";
            fix = "Use only `cede` inside `ownership` (for example, `ownership.cede = [ \"spec.replicas\" ];`), and remove any other keys.";
          }
        else if !(builtins.isList cede) || !(builtins.all builtins.isString cede) then
          fail {
            message = "${kind} '${name}' sets `ownership.cede` to a value other than a list of strings.";
            fix = "Set `ownership.cede` to a list of field path strings, such as `[ \"spec.versions\" ]`.";
          }
        else if kindHoldsData != null && !(facts.isForeignGroup apiVersion) then
          fail {
            message = "${kind} '${name}': ${_crd.declaredBy} sets holdsData for ${apiVersion}, which is not accepted. Kix already determines whether these resources hold data.";
            fix = "Remove holdsData from that declaration.";
          }
        else
          null;
      cedeAnnotations = lib.optionalAttrs (cede != [ ]) {
        ${kixAnnotations.keys.cedeFields} = builtins.concatStringsSep "," cede;
      };
      allAnnotations = annotations // cedeAnnotations;

      isClusterScoped = builtins.isAttrs namespace && (namespace._type or "") == "k8s-cluster-scoped";
      isNsResource = builtins.isAttrs namespace && namespace ? outPath;

      nsName =
        if isClusterScoped then
          null
        else if isNsResource then
          builtins.appendContext namespace.name (builtins.getContext "${namespace}")
        else
          namespace;
      nsKey =
        if isClusterScoped then
          "_cluster_"
        else if isNsResource then
          namespace.name or "ns"
        else
          namespace;

      _managedPaths = [
        [ "apiVersion" ]
        [ "kind" ]
        [
          "metadata"
          "name"
        ]
        [
          "metadata"
          "namespace"
        ]
      ]
      ++ lib.optional (spec != { }) [ "spec" ]
      ++ lib.optional (data != { }) [ "data" ]
      ++ lib.optional (stringData != { }) [ "stringData" ];

      _hasPath =
        attrs: path:
        if path == [ ] then
          true
        else if !(builtins.isAttrs attrs) then
          false
        else
          let
            h = builtins.head path;
            t = builtins.tail path;
          in
          (attrs ? ${h}) && (t == [ ] || _hasPath attrs.${h} t);

      _shadowedPaths = builtins.filter (p: _hasPath extra p) _managedPaths;

      _extraShadowCheck =
        if _shadowedPaths != [ ] then
          let
            topArgs = builtins.concatStringsSep ", " (lib.unique (map (p: builtins.head p) _shadowedPaths));
          in
          fail {
            message = "${kind} '${name}': extra sets ${
              builtins.concatStringsSep ", " (map (p: "extra.${builtins.concatStringsSep "." p}") _shadowedPaths)
            }, which conflicts with the top-level ${topArgs} argument on this builder call.";
            fix = "Move those fields into the top-level ${topArgs} argument (for example, `spec = { ... };` instead of `extra.spec = { ... };`), and use `extra` only for top-level manifest fields that have no dedicated builder argument.";
          }
        else
          null;

      # A network policy's spec only names pods by label: the pods it
      # governs and the peers it admits. Those pods need the policy in place
      # while they run, and a peer need not exist for a rule to name it, so
      # the policy depends on none of them. Drop the string context of the
      # spec, which a package fills from workloads' `out.selector`. The
      # deploy orders each workload after the policies that select its pods,
      # and deletes them after it. A dependency the policy really has, such
      # as its CustomResourceDefinition, comes through `requires` or
      # `extraDeps`, which this keeps.
      withoutSpecDependencies =
        manifest:
        if !(isNetworkPolicy { inherit apiVersion kind; }) || !(manifest ? spec) then
          manifest
        else
          manifest // { spec = discardContextDeep manifest.spec; };

      # resolveKeeps runs here so rawManifest (and the identity JSON derived
      # from it) never carries the _kixKeep marker, and so rawManifest
      # consumers see keep-built containers the way they will render.
      rawManifest = builtins.seq _removalAndOwnershipCheck (
        builtins.seq _extraShadowCheck (
          withoutSpecDependencies (
            normalize.resolveKeeps (
              stripKixMeta (
                lib.recursiveUpdate (
                  {
                    inherit apiVersion kind;
                    metadata = {
                      inherit name;
                    }
                    // lib.optionalAttrs (nsName != null) { namespace = nsName; }
                    // lib.optionalAttrs (labels != { }) { inherit labels; }
                    // lib.optionalAttrs (allAnnotations != { }) { annotations = allAnnotations; };
                  }
                  // lib.optionalAttrs hasSpec { inherit spec; }
                  // lib.optionalAttrs (data != { }) { inherit data; }
                  // lib.optionalAttrs (stringData != { }) { inherit stringData; }
                ) extra
              )
            )
          )
        )
      );

      manifestJson = builtins.toJSON rawManifest;

      # Exclude fact tokens and markers from `kix.run/depends-on` because their
      # store hashes do not correspond to deployable manifests.
      implicitCtxPaths = builtins.filter (
        p: lib.hasPrefix "/nix/store/" p && !facts.isFactPath p && !markers.isMarkerPath p
      ) (builtins.attrNames (builtins.getContext manifestJson));
      implicitEntries = map extractStoreHash implicitCtxPaths;

      listed =
        argument:
        resourcesIn {
          inherit fail;
          list = "`${argument}` of ${kind} '${name}'";
        };

      # A custom resource's controllers are in `requires` too. Their entries
      # say `controller:` instead of `requires:`, so the deploy can name the
      # controller when the resource's delete does not finish.
      controllerHashes = map extractStoreHash (
        listed "controllers" (if _crd == null then [ ] else _crd.controllers or [ ])
      );
      controllerEntries = map (hash: "controller:${hash}") controllerHashes;
      requiresResources = listed "requires" requires;
      requiresEntries = map (hash: "requires:${hash}") (
        builtins.filter (hash: !(builtins.elem hash controllerHashes)) (
          map extractStoreHash requiresResources
        )
      );

      extraResources = listed "extraDeps" extraDeps;
      extraEntries = map (dep: "extra:${extractStoreHash dep}") extraResources;

      depEntries = implicitEntries ++ requiresEntries ++ controllerEntries ++ extraEntries;

      untrackedMarkers = builtins.filter markers.isUntrackedRefPath (
        builtins.attrNames (builtins.getContext manifestJson)
      );

      # A `by = "self"` reference claims this resource creates the object.
      _selfCreatedCheck =
        let
          selfCreated = builtins.filter markers.isSelfCreated untrackedMarkers;
        in
        if selfCreated != [ ] && markers.isPassiveKind { inherit apiVersion kind; } then
          fail {
            message = "kix.untrackedRef (${(markers.readMarker (builtins.head selfCreated)).name}): `by = \"self\"` is used in ${kind} '${name}', a built-in kind that creates no object a manifest refers to by name.";
            fix = "Name the resource that creates it with `by`, or use the string form.";
          }
        else
          null;

      # A pod does not start until every object its spec names without
      # `optional = true` exists, so a workload cannot require an object it
      # creates itself. Names passed as args or env values are not checked.
      _selfRequiredCheck =
        let
          refs = map (ref: ref.name) (
            builtins.filter (ref: !ref.optional) (
              podSpecReader.references (podSpecReader.podSpecOf rawManifest)
            )
          );
          selfRequired = builtins.concatMap markers.selfCreatedNames (builtins.filter builtins.isString refs);
        in
        if !(workloadKinds.isPodKind { inherit apiVersion kind; }) || selfRequired == [ ] then
          null
        else
          fail {
            message = "kix.untrackedRef (${builtins.head selfRequired}): `by = \"self\"` is used in ${kind} '${name}' where the pod requires the object, and the pod cannot start to create it.";
            fix = "Set `optional = true` on the reference if this ${kind} creates it; otherwise name the resource that creates it with `by`.";
          };

      # External objects declared via `kix.untrackedRef` with a `kind`, which
      # deploy waits for before applying this resource.
      expectations = builtins.seq _selfCreatedCheck (
        builtins.seq _selfRequiredCheck (
          builtins.filter (e: e != null) (map markers.readExpectation untrackedMarkers)
        )
      );
      expectEntries = lib.unique (map (e: "${e.apiVersion}|${e.kind}|${e.name}") expectations);

      holdsDataMark = holdsDataOf holdsData rawManifest;
      replaceOnChange = if _crd == null then [ ] else _crd.replaceOnChange or [ ];
      fixedFields =
        if replaceOnChange == [ ] then
          kindFacts.fixedFieldsOf rawManifest
        else
          kindFacts.declaredFixedFieldsOf {
            paths = replaceOnChange;
            inherit holdsData;
          } rawManifest;

      stampedAnnotations =
        lib.optionalAttrs (holdsDataMark != null) {
          ${kixKeys.holdsData} = lib.boolToString holdsDataMark;
        }
        // lib.optionalAttrs (fixedFields != null) {
          ${kixKeys.fixedFields} = builtins.toJSON fixedFields;
        }
        // lib.optionalAttrs (whenRemoved != null) {
          ${kixKeys.whenRemoved} = whenRemoved;
        }
        // lib.optionalAttrs (dataVersion != null) {
          ${kixKeys.dataVersion} = dataVersion;
        }
        // lib.optionalAttrs (depEntries != [ ]) {
          ${kixKeys.dependsOn} = builtins.concatStringsSep "," depEntries;
        }
        // lib.optionalAttrs (expectEntries != [ ]) {
          ${kixKeys.expects} = builtins.concatStringsSep "," expectEntries;
        }
        // lib.optionalAttrs ((rawManifest.metadata.annotations or { }) ? ${kixKeys.rerun}) {
          ${kixKeys.rerunHash} = rerunHashOf rawManifest;
        };

      rawManifestStamped =
        if stampedAnnotations == { } then
          rawManifest
        else
          lib.recursiveUpdate rawManifest { metadata.annotations = stampedAnnotations; };

      manifestJsonStamped = builtins.toJSON rawManifestStamped;

      allDeps = requires ++ extraDeps;
      depContexts = builtins.foldl' (
        acc: dep: if builtins.isAttrs dep && dep ? outPath then acc // builtins.getContext "${dep}" else acc
      ) { } allDeps;

      storeReferenceContexts = builtins.foldl' (
        acc: file: acc // builtins.getContext "${file}"
      ) { } storeReferences;

      manifestJsonWithDeps = builtins.appendContext manifestJsonStamped (
        depContexts // storeReferenceContexts
      );

      # Forward facts from manifest values through out.* for conducting
      # resources. manifestJsonSealed removes fact tokens from store references
      # while retaining resource identity context for deployment ordering.
      #
      # Read manifestJson here, before adding requires/extraDeps context.
      # Reading manifestJsonWithDeps would force explicit dependencies' seals
      # when an output is accessed. That can recurse when a Service's name
      # appears in a webhook config and the Service requires its consumer.
      _conducts =
        if behavior != null then (behavior.endpoint or "conduct") == "conduct" else facts.conducts kind;

      _forwardedFactCtx =
        if _conducts then (facts.partitionCtx (builtins.getContext manifestJson)).facts else { };

      # The netpol instance processor uses these endpoint payloads to build
      # policies for pods selected by a terminating CR's podSelector.
      # Keep this lazy until the processor reads it.
      _absorbedEndpointFacts =
        if behavior != null && (behavior.endpoint or "") == "terminate" then
          facts.factsOfKind "endpoint" manifestJson
        else
          [ ];

      # Without factBehavior, a custom kind forwards endpoint facts by default.
      # Warn when it absorbs an endpoint so the author can declare whether its
      # controller's pods connect to it.
      _undeclaredCrWarning =
        if
          behavior == null
          && facts.isForeignGroup apiVersion
          && facts.factsOfKind "endpoint" manifestJson != [ ]
        then
          {
            rule = "library.undeclaredFactBehavior";
            object = { inherit kind name; };
            message =
              "${kind}/${name} (${apiVersion}) references a Service address without declaring whether pods for this resource connect to that Service (`factBehavior`). "
              + "Kix assumed this resource only passes the address on (`endpoint = \"conduct\"`). "
              + "When network policies are enabled, Kix does not allow pods for this resource to connect to that Service.";
            fix =
              "Set `cluster.factBehavior.\"<group>/${kind}\"` in the cluster definition (for Helm charts or raw manifests), or set `factBehavior` on `scope.mkCRD` or `scope.mkCRDRef` and build the resource with `scope.mkCR <owner>.out.crds.<kind>`. "
              + "Use `{ endpoint = \"terminate\"; podSelector = cr: "
              + "{ ... }; }` if pods for this resource connect to the Service, or `{ endpoint = \"conduct\"; }` if the resource only passes the address on.";
          }
        else
          null;

      # RBAC source markers only tell the cluster check where a rule came
      # from (`eval/validate-rbac.nix`), so they stay out of the identity.
      manifestJsonSealed =
        builtins.appendContext (builtins.unsafeDiscardStringContext manifestJsonWithDeps)
          (
            lib.filterAttrs (p: _: !markers.isRbacSourcePath p)
              (facts.partitionCtx (builtins.getContext manifestJsonWithDeps)).rest
          );

      # toFile requires a context-free filename. Retain dependency context in
      # the file content, and replace colons that Nix store names cannot contain.
      sanitizedName = builtins.unsafeDiscardStringContext (builtins.replaceStrings [ ":" ] [ "_" ] name);
      sanitizedNsKey = builtins.unsafeDiscardStringContext (toString nsKey);

      _identityPath = builtins.toFile (identityFileName kind sanitizedNsKey
        sanitizedName
      ) manifestJsonSealed;

      _identityPathPlain = builtins.unsafeDiscardStringContext _identityPath;

      _identityCtx = builtins.getContext "${_identityPath}";

      # A selector-based Service supplies endpoint facts for its backend pods.
      # ExternalName Services do not select pods.
      _isEndpointProducer =
        kind == "Service"
        && (rawManifest.spec.selector or { }) != { }
        && (rawManifest.spec.type or "ClusterIP") != "ExternalName";

      _ownFactCtx =
        if _isEndpointProducer then
          facts.mkFact "endpoint" {
            name = builtins.unsafeDiscardStringContext name;
            namespace = builtins.unsafeDiscardStringContext (toString nsKey);
            selector = rawManifest.spec.selector;
            ports = rawManifest.spec.ports or [ ];
          }
        else
          { };

      # Both helpers attach resource identity and forwarded facts.
      # attachConnectCtx also attaches this Service's endpoint fact to address
      # outputs (fqdn, url, and unmarked user outputs). Names and selectors use
      # attachCtx. Callers can use facts.refOnly for a non-address use, or
      # producers can mark such outputs with facts.structural.
      attachCtx = value: builtins.appendContext (toString value) (_identityCtx // _forwardedFactCtx);
      attachConnectCtx =
        value: builtins.appendContext (toString value) (_identityCtx // _forwardedFactCtx // _ownFactCtx);

      autoSelector =
        if rawManifest ? spec.selector.matchLabels then
          lib.mapAttrs (_: v: attachCtx (toString v)) rawManifest.spec.selector.matchLabels
        else if rawManifest ? metadata.labels then
          lib.mapAttrs (_: v: attachCtx (toString v)) rawManifest.metadata.labels
        else
          null;

      autoOut = {
        name = attachCtx name;
        fqdn =
          if isClusterScoped then
            attachConnectCtx name
          else
            attachConnectCtx "${name}.${nsKey}.svc.${clusterDomain}";
        identityHash = attachCtx (extractStoreHash _identityPathPlain);
        # Carries the same dependency as identityHash, so a pod template
        # annotation built from it still orders the workload after this
        # resource.
        contentHash = attachCtx (contentHashOf rawManifest);
      }
      // lib.optionalAttrs (autoSelector != null) {
        selector = autoSelector;
      }
      // lib.optionalAttrs (kind == "Service" && rawManifest ? spec.ports) {
        ports = rawManifest.spec.ports;

        url =
          {
            scheme ? "http",
            port ? null,
          }:
          let
            firstPort =
              if rawManifest.spec.ports != [ ] then (builtins.head rawManifest.spec.ports).port or null else null;
            effectivePort = if port != null then port else firstPort;
            portSuffix = if effectivePort != null then ":${toString effectivePort}" else "";
          in
          attachConnectCtx "${scheme}://${name}.${nsKey}.svc.${clusterDomain}${portSuffix}";
      };

      userOut = lib.mapAttrs (
        _: v:
        if v == null then
          null
        else if facts.isStructural v then
          # Retain ordering context without declaring an endpoint connection.
          facts.refOnly (attachConnectCtx (toString v.value))
        else
          attachConnectCtx (toString v)
      ) outputs;

      mergedOut =
        let
          combined = autoOut // userOut;
        in
        lib.filterAttrs (_: v: v != null) combined;

      self = {
        _type = "k8s-resource";
        inherit
          apiVersion
          kind
          name
          namespace
          requires
          extraDeps
          ;

        outPath = _identityPath;

        # Warnings about this resource, which `eval/instance.nix` adds to the
        # instance's diagnostics. The scope's builders append their own.
        _warnings = ownWarnings (lib.optional (_undeclaredCrWarning != null) _undeclaredCrWarning);

        out = mergedOut;

        # Endpoint context available to callers of facts.connect.
        factTokens = lib.optionalAttrs _isEndpointProducer { endpoint = _ownFactCtx; };

        # What the build knows about this object beyond its manifest. Packages
        # do not read it. The scope's builders add their own fields, and
        # `architecture.md` lists them all.
        _build.kind = {
          # The netpol instance processor uses podSelector and absorbed
          # endpoint facts to derive policies for pods created by custom
          # controllers.
          factBehavior = behavior;
          usesAtLeast = leastUse;
          absorbedFacts = _absorbedEndpointFacts;
          # The `holdsData` this object was built with (the kind's
          # declaration, or null) and the declaration it came from (null when
          # the object was not built through `cr` or `mkCR`). `buildCluster`
          # refuses a stateful package's custom resources that have no
          # `holdsData` and names the declaration to change.
          inherit holdsData;
          declaredBy = if _crd == null then null else _crd.declaredBy;
        };

        rawManifest = rawManifestStamped;

        manifest = attachCtxDeep (_identityCtx // _forwardedFactCtx) rawManifestStamped;
      };
    in
    self;

  mkSecretHelpers =
    {
      name,
      keys,
      type,
      attachCtx,
      namespace,
      reflected ? false,
    }:
    let
      ctxName = attachCtx name;
      kixMeta = {
        _kix = {
          inherit namespace;
          source = "secret";
        }
        // lib.optionalAttrs reflected { reflected = true; };
      };
      helpers = {
        inherit keys type;

        keyRef =
          key:
          if !(builtins.elem key keys) then
            fail "secret \"${name}\" does not declare key \"${key}\"\n  declared keys: ${builtins.concatStringsSep ", " keys}"
          else
            {
              valueFrom.secretKeyRef = {
                name = ctxName;
                inherit key;
              };
            }
            // kixMeta;

        mkEnv =
          mapping:
          lib.mapAttrsToList (envName: secretKey: (helpers.keyRef secretKey) // { name = envName; }) mapping;

        envFrom = {
          secretRef = {
            name = ctxName;
          };
        }
        // kixMeta;

        volume =
          volName:
          {
            name = volName;
            secret = {
              secretName = ctxName;
            };
          }
          // kixMeta;
      };
    in
    helpers;

  nsOf =
    r:
    if r.namespace or null == null then
      "_cluster_"
    else if builtins.isAttrs r.namespace then
      if (r.namespace._type or "") == "k8s-cluster-scoped" then
        "_cluster_"
      else
        r.namespace.name or "_cluster_"
    else
      r.namespace;

  # Names of the arguments `mkResource` takes, read from the function itself.
  mkResourceArguments = builtins.attrNames (builtins.functionArgs mkResource);

  # Call `mkResource` with `args`, or fail naming the arguments in `args`
  # that it does not take. `builder` is the builder the package called, such
  # as `scope.mkDeployment`, and `fail` is the calling scope's `fail`. Only
  # the names of `args` are read before the call.
  mkResourceFor =
    { builder, fail }:
    args:
    let
      unknown = builtins.attrNames (removeAttrs args mkResourceArguments);
      quoted = builtins.concatStringsSep ", " (map (n: "`${n}`") unknown);
    in
    if unknown == [ ] then
      mkResource args
    else
      fail {
        message = "${builder} for ${args.kind or "?"} '${args.name or "?"}' does not accept ${quoted}.";
        fix = "Check the spelling of ${quoted} against the arguments on the \"Resources and out\" reference page. Put fields of the manifest `spec` under `spec`. Use `extra.${builtins.head unknown} = ...;` only if `${builtins.head unknown}` is a top-level Kubernetes manifest field.";
      };

  # Build an import-mode `PackageInstance` marker that deploy waits for without
  # creating the underlying object.
  mkImportMarker =
    { mkResource, namespaceName }:
    {
      markerName,
      importKind,
      importApiVersion,
      importName,
      extraAnnotations ? { },
      extraRequires ? [ ],
    }:
    mkResource {
      apiVersion = kixAnnotations.apiVersion;
      kind = "PackageInstance";
      name = markerName;
      annotations = {
        ${kixKeys.mode} = "import";
        ${kixKeys.importKind} = importKind;
        ${kixKeys.importApiVersion} = importApiVersion;
        ${kixKeys.importName} = importName;
      }
      // extraAnnotations;
      requires = extraRequires;
      extra.spec = {
        instanceName = markerName;
        namespaceName = namespaceName;
        mode = "import";
      };
    };
}
