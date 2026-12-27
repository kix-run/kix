# Give kube-state-metrics what it needs to report whether each custom
# resource is ready.
#
# `kix deploy` waits for the ready condition a kind declares in
# `scope.mkCRD`, and nothing reads that condition after the deploy. This
# plugin collects the declared conditions from the `kix.run/readiness`
# annotation of the custom resources in the build and writes them as one
# kube-state-metrics configuration, which yields one series for each object:
#
#   kix_custom_resource_ready{group, kind, namespace, name, type}
#
# The value is 1 when the condition `type` has the declared status, and 0
# otherwise. kube-state-metrics adds its own labels `customresource_group`,
# `customresource_version`, and `customresource_kind`.
#
# An instance asks for the configuration by publishing
# `out.customResourceMetrics = { configMapName; configKey; serviceAccountName; }`,
# as the kube-state-metrics package does. Its optional `entries` lists more
# kube-state-metrics entries for the same file, each as
# `{ group; plural; resource; }`. The plugin then writes that
# ConfigMap in the instance's namespace, and a ClusterRole that lets the
# ServiceAccount read the kinds it lists. The ConfigMap depends on every
# instance, so the package cannot build it, and the pod mounts it by name.
# It is written even with no kind to list, because kube-state-metrics keeps
# the last configuration it read when the file disappears.
#
# Kinds left out: those whose ready rule reads a status path or a list of
# entries instead of one condition, and those whose custom resources declare
# different rules, because the configuration has one rule for each kind.

{ lib, ... }:

let
  kixKeys = (import ../../core/annotations.nix).keys;
  inherit (import ../../core/resource.nix { inherit lib; }) clusterScoped;
  inherit (import ../../core/util.nix { inherit lib; }) groupOf plain;

  rbacGroup = "rbac.authorization.k8s.io";

  # Return the ready rule of a custom resource without the keys that only
  # the deploy reads, or null when it declares none.
  readyRuleOf =
    r:
    let
      declared = r.rawManifest.metadata.annotations.${kixKeys.readiness} or null;
    in
    if declared == null then
      null
    else
      removeAttrs (builtins.fromJSON (plain declared)) [
        "dependentsWaitFor"
        "failed"
        "observedGeneration"
        "pendingRestart"
      ];

  # Return the plural name of a custom resource's kind, which RBAC rules use.
  # The builders put the CustomResourceDefinition, or the marker of one
  # installed outside Kix, in the custom resource's `requires`. Both carry
  # the name `<plural>.<group>`.
  pluralOf =
    group: kind: r:
    let
      crdNameOf =
        dep:
        let
          manifest = dep.rawManifest or { };
          annotations = manifest.metadata.annotations or { };
        in
        if (manifest.kind or null) == "CustomResourceDefinition" && manifest.spec.names.kind == kind then
          [ (plain manifest.metadata.name) ]
        else if (annotations.${kixKeys.crdKind} or null) == kind then
          [ (plain annotations.${kixKeys.importName}) ]
        else
          [ ];
      suffix = ".${group}";
      names = builtins.filter (lib.hasSuffix suffix) (
        builtins.concatMap crdNameOf (builtins.filter builtins.isAttrs r.requires)
      );
    in
    if names == [ ] then null else lib.removeSuffix suffix (builtins.head names);

  # Return `{ group; kind; version; plural; condition; }` for each kind whose
  # custom resources in `resources` all declare the same ready condition.
  kindsOf =
    resources:
    let
      declared = builtins.concatMap (
        r:
        let
          rule = readyRuleOf r;
          apiVersion = plain r.rawManifest.apiVersion;
          group = groupOf apiVersion;
          kind = plain r.rawManifest.kind;
        in
        lib.optional (rule != null) {
          inherit group kind rule;
          version = lib.last (lib.splitString "/" apiVersion);
          plural = pluralOf group kind r;
        }
      ) resources;
      kindFrom =
        crs:
        let
          first = builtins.head crs;
          plurals = builtins.filter (p: p != null) (map (c: c.plural) crs);
          # The API server returns every object in each version it serves, so
          # a second version would repeat every series.
          version = builtins.head (builtins.sort builtins.lessThan (map (c: c.version) crs));
        in
        lib.optional
          (first.rule ? condition && builtins.all (c: c.rule == first.rule) crs && plurals != [ ])
          {
            inherit (first) group kind;
            inherit (first.rule) condition;
            inherit version;
            plural = builtins.head plurals;
          };
    in
    builtins.concatMap kindFrom (
      builtins.attrValues (builtins.groupBy (c: "${c.group}/${c.kind}") declared)
    );

  # Return the kube-state-metrics entry for one kind.
  #
  # A gauge reads the status "True" as 1 and any other status as 0, and
  # `nilIsZero` gives 0 to an object without the condition. It cannot give 1
  # to another status, so a kind that is ready at "False" uses a state set
  # with that one state. Its label `type` would hold the state, and
  # `labelsFromPath` puts the condition type there instead. A state set has
  # no series for an object without the condition.
  entryOf =
    {
      group,
      kind,
      version,
      condition,
      ...
    }:
    let
      conditionPath = [
        "status"
        "conditions"
        "[type=${condition.type}]"
      ];
    in
    {
      groupVersionKind = { inherit group version kind; };
      metricNamePrefix = "kix";
      commonLabels = {
        inherit group kind;
        inherit (condition) type;
      };
      labelsFromPath = {
        namespace = [
          "metadata"
          "namespace"
        ];
        name = [
          "metadata"
          "name"
        ];
      };
      metrics = [
        {
          name = "custom_resource_ready";
          help = "Whether the custom resource is ready (1) or not (0), read from the status condition that the type label names.";
          each =
            if condition.status == "True" then
              {
                type = "Gauge";
                gauge = {
                  path = conditionPath ++ [ "status" ];
                  nilIsZero = true;
                };
              }
            else
              {
                type = "StateSet";
                stateSet = {
                  path = conditionPath;
                  valueFrom = [ "status" ];
                  list = [ condition.status ];
                  labelName = "type";
                  labelsFromPath.type = [ "type" ];
                };
              };
        }
      ];
    };

  # Return the metrics of `entry` with the prefix and the labels of the entry
  # written on each metric, so that they can share an entry with others.
  standaloneMetrics =
    entry:
    let
      prefix = entry.metricNamePrefix or "kube_customresource";
    in
    map (
      metric:
      metric
      // {
        name = lib.optionalString (prefix != "") "${prefix}_" + metric.name;
        commonLabels = entry.commonLabels or { } // metric.commonLabels or { };
        labelsFromPath = entry.labelsFromPath or { } // metric.labelsFromPath or { };
      }
    ) entry.metrics;

  # Return the kinds of `own` added to `declared`, with one entry for each
  # kind and version. kube-state-metrics keeps only the last entry it reads
  # for a kind and version.
  withOwn =
    declared: own:
    let
      sameKind = a: b: a.resource.groupVersionKind == b.resource.groupVersionKind;
      join =
        a: b:
        a
        // {
          resource =
            removeAttrs (a.resource // b.resource) [
              "commonLabels"
              "labelsFromPath"
            ]
            // {
              metricNamePrefix = "";
              metrics = standaloneMetrics a.resource ++ standaloneMetrics b.resource;
            };
        };
    in
    map (k: builtins.foldl' join k (builtins.filter (sameKind k) own)) declared
    ++ builtins.filter (o: !(builtins.any (sameKind o) declared)) own;

  # kube-state-metrics reads CustomResourceDefinitions to find which of the
  # configured kinds the cluster serves.
  rulesFor =
    kinds:
    let
      readOnly = apiGroup: resources: {
        apiGroups = [ apiGroup ];
        inherit resources;
        verbs = [
          "list"
          "watch"
        ];
      };
    in
    [ (readOnly "apiextensions.k8s.io" [ "customresourcedefinitions" ]) ]
    ++ lib.mapAttrsToList (group: ks: readOnly group (lib.unique (map (k: k.plural) ks))) (
      builtins.groupBy (k: k.group) kinds
    );
in
{
  config.hooks.clusterProcessors.customResourceMetrics =
    ctx:
    let
      inherit (ctx.emit) mkResource;
      declared = map (k: {
        inherit (k) group plural;
        resource = entryOf k;
      }) (kindsOf ctx.resources);
      labels."app.kubernetes.io/managed-by" = "kix";

      objectsFor =
        instance:
        let
          reader = instance.out.customResourceMetrics;
          name = reader.configMapName;
          kinds = withOwn declared (reader.entries or [ ]);
          role = mkResource {
            apiVersion = "${rbacGroup}/v1";
            kind = "ClusterRole";
            namespace = clusterScoped;
            inherit name labels;
            extra.rules = rulesFor kinds;
          };
        in
        [
          (mkResource {
            apiVersion = "v1";
            kind = "ConfigMap";
            namespace = ctx.nsResources.${instance.namespaceName};
            inherit name labels;
            extra.data.${reader.configKey} = builtins.toJSON {
              kind = "CustomResourceStateMetrics";
              spec.resources = map (k: k.resource) kinds;
            };
          })
          role
          (mkResource {
            apiVersion = "${rbacGroup}/v1";
            kind = "ClusterRoleBinding";
            namespace = clusterScoped;
            inherit name labels;
            extra = {
              roleRef = {
                apiGroup = rbacGroup;
                kind = "ClusterRole";
                name = role.out.name;
              };
              subjects = [
                {
                  kind = "ServiceAccount";
                  name = reader.serviceAccountName;
                  namespace = instance.namespaceName;
                }
              ];
            };
          })
        ];
    in
    {
      resources = builtins.concatMap objectsFor (
        builtins.filter (instance: instance.out ? customResourceMetrics) ctx.instances
      );
    };
}
