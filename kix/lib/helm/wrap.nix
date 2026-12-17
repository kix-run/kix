# Turn one object a chart rendered into a Kix resource. Every chart object
# goes through `wrapChartObject`, whichever entry point rendered it.

{ lib }:

let
  inherit (import ../core/error.nix { inherit lib; }) fail;
  markers = import ../core/markers.nix { inherit lib; };
  helmDag = import ../helm-dag.nix { inherit lib; };

  helpers = import ../eval/helpers.nix { inherit lib; };

  # Return true when kind is cluster-scoped and rendered with no namespace.
  isClusterScopedKind = kind: builtins.elem kind helpers.builtInClusterScopedKinds;

  helmAnnotationPrefixes = [
    "meta.helm.sh/"
    "helm.sh/"
    "checksum/"
  ];
  helmLabelKeys = [
    "app.kubernetes.io/managed-by" # Replaced with "kix" by Kix resource builders.
    "helm.sh/chart"
  ];

  isHelmAnnotation = key: builtins.any (prefix: lib.hasPrefix prefix key) helmAnnotationPrefixes;

  stripHelmLabels = labels: lib.filterAttrs (k: _: !(builtins.elem k helmLabelKeys)) labels;

  # Filter pod template annotations through `stripAnnotations`, and drop
  # server-default rollout strategies that Kubernetes does not persist when
  # `stripStrategy` is true.
  cleanSpec =
    { stripAnnotations, stripStrategy }:
    spec:
    let
      tmpl = spec.template or null;
      tmplMeta = if tmpl != null then (tmpl.metadata or { }) else { };
      rawTmplAnnotations = tmplMeta.annotations or { };
      tmplAnnotations = if rawTmplAnnotations == null then { } else rawTmplAnnotations;
      cleanedTmplAnnotations = stripAnnotations tmplAnnotations;
      cleanedTmplMeta =
        if tmplAnnotations == { } then
          tmplMeta
        else if cleanedTmplAnnotations == { } then
          builtins.removeAttrs tmplMeta [ "annotations" ]
        else
          tmplMeta // { annotations = cleanedTmplAnnotations; };
      cleanedTmpl =
        if tmpl == null then
          null
        else if cleanedTmplMeta == { } then
          builtins.removeAttrs tmpl [ "metadata" ]
        else
          tmpl // { metadata = cleanedTmplMeta; };

      defaultStrategy = {
        type = "RollingUpdate";
      };
      defaultUpdateStrategy = {
        rollingUpdate = {
          partition = 0;
        };
      };
      specAfterTemplate = if tmpl == null then spec else spec // { template = cleanedTmpl; };
      specAfterStrategy =
        if stripStrategy && (specAfterTemplate.strategy or null) == defaultStrategy then
          builtins.removeAttrs specAfterTemplate [ "strategy" ]
        else
          specAfterTemplate;
      specAfterUpdateStrategy =
        if stripStrategy && (specAfterStrategy.updateStrategy or null) == defaultUpdateStrategy then
          builtins.removeAttrs specAfterStrategy [ "updateStrategy" ]
        else
          specAfterStrategy;
    in
    specAfterUpdateStrategy;

  # A Job that Kubernetes deletes after it finishes looks missing to every
  # comparison with the live cluster, which would run it again. A chart's
  # TTL serves Helm's hook lifecycle, which Kix does not run: a finished Job
  # stays until a later build drops it.
  stripJobTtl =
    kind: spec: if kind == "Job" then builtins.removeAttrs spec [ "ttlSecondsAfterFinished" ] else spec;

  standardFields = [
    "apiVersion"
    "kind"
    "metadata"
    "spec"
    "data"
    "stringData"
  ];

  # Return the `extra` a chart resource needs on top of the fields the
  # wrapper passes by name: the fields other than `metadata`, and the
  # metadata fields such as `finalizers` that the builders take no argument
  # for. Fields the API server sets are dropped, and a Secret without a
  # `type` gets "Opaque", the server default. `ownerReferences` is dropped
  # too. Kix renders a chart offline, where `lookup` returns nothing, so the
  # chart cannot know an owner's uid. An entry without a uid fails at apply,
  # and an entry with a fixed uid names an owner this cluster lacks, so the
  # garbage collector deletes the object. Kix tracks these objects itself.
  chartExtra =
    kind: resource:
    let
      rest = lib.filterAttrs (k: _: !(builtins.elem k standardFields)) resource;
      metadata = lib.filterAttrs (
        k: v:
        v != null
        && !(builtins.elem k [
          "name"
          "namespace"
          "labels"
          "annotations"
          "uid"
          "resourceVersion"
          "generation"
          "creationTimestamp"
          "deletionTimestamp"
          "deletionGracePeriodSeconds"
          "managedFields"
          "selfLink"
          "ownerReferences"
        ])
      ) (resource.metadata or { });
    in
    rest
    // lib.optionalAttrs (kind == "Secret" && !(rest ? type)) { type = "Opaque"; }
    // lib.optionalAttrs (metadata != { }) { inherit metadata; };

in

{
  inherit isClusterScopedKind;

  # Return a function that wraps one chart object, `{ resource; requires ? [ ]; }`,
  # with the builder for its kind: `scope.mkClusterResource` for a built-in
  # cluster-scoped kind, `scope.mkHelmWorkload` for a kind a package builds
  # with a typed workload builder (`scope.mkResource` refuses those), and
  # `scope.mkResource` otherwise. An object in a namespace other than the
  # scope's keeps it.
  wrapChartObject =
    {
      scope,
      # Which Helm bookkeeping to drop, as `importChart` takes it.
      strip ? { },
      # Helm annotation prefixes to keep although `strip` drops the others.
      preserveAnnotationPrefixes ? [ ],
      # Context-carrying values the chart's workloads connect to. Edge
      # analysis reads them in place of the address facts Helm drops.
      networkDeps ? [ ],
      # Return the further builder arguments of an object, such as its
      # `accept` and `needs` entries.
      argsOf ? _: { },
    }:
    let
      doStripAnnotations = strip.helmAnnotations or true;
      doStripLabels = strip.helmLabels or true;
      doStripStrategy = strip.defaultStrategy or true;

      effectiveStripAnnotations =
        annotations:
        if !doStripAnnotations then
          annotations
        else
          lib.filterAttrs (
            k: _:
            !(isHelmAnnotation k) || builtins.any (prefix: lib.hasPrefix prefix k) preserveAnnotationPrefixes
          ) annotations;

      effectiveStripLabels = labels: if !doStripLabels then labels else stripHelmLabels labels;

      effectiveCleanSpec = cleanSpec {
        stripAnnotations = effectiveStripAnnotations;
        stripStrategy = doStripStrategy;
      };
    in
    {
      resource,
      requires ? [ ],
    }:
    let
      kind = resource.kind or (fail "helm resource missing 'kind'");
      apiVersion = resource.apiVersion or (fail "helm resource missing 'apiVersion'");
      meta = resource.metadata or { };
      name = meta.name or (fail "helm resource missing 'metadata.name'");
      resourceNs = meta.namespace or null;

      rawAnnotations =
        let
          a = meta.annotations or { };
        in
        if a == null then { } else a;
      rawLabels =
        let
          l = meta.labels or { };
        in
        if l == null then { } else l;

      cleanedAnnotations = effectiveStripAnnotations rawAnnotations;
      cleanedLabels = effectiveStripLabels rawLabels;

      # Mark the rules of a chart's role as the chart's, so the cluster check
      # warns about a resource name that does not exist in them and leaves
      # the rules unchanged (`eval/validate-rbac.nix`).
      extra =
        let
          e = chartExtra kind resource;
        in
        if
          builtins.elem kind [
            "Role"
            "ClusterRole"
          ]
          && e ? rules
        then
          e // { rules = markers.markRbacSource { chart = true; } e.rules; }
        else
          e;

      hasForeignNs = resourceNs != null && resourceNs != scope.namespaceName;
      effectiveScope = if hasForeignNs then scope.forNamespace resourceNs else scope;

      isWorkload = helmDag.isWorkloadKind kind;
      mkFn =
        if isClusterScopedKind kind then
          scope.mkClusterResource
        else if isWorkload then
          effectiveScope.mkHelmWorkload
        else
          effectiveScope.mkResource;
    in
    mkFn (
      {
        inherit apiVersion kind name;
      }
      // lib.optionalAttrs (requires != [ ]) { inherit requires; }
      // lib.optionalAttrs (cleanedAnnotations != { }) { annotations = cleanedAnnotations; }
      // lib.optionalAttrs (cleanedLabels != { }) { labels = cleanedLabels; }
      // lib.optionalAttrs (resource ? spec) {
        spec = stripJobTtl kind (effectiveCleanSpec resource.spec);
      }
      // lib.optionalAttrs (resource ? data) { data = resource.data; }
      // lib.optionalAttrs (resource ? stringData) { stringData = resource.stringData; }
      // lib.optionalAttrs (extra != { }) { inherit extra; }
      // lib.optionalAttrs (isWorkload && networkDeps != [ ]) { inherit networkDeps; }
      // argsOf resource
    );
}
