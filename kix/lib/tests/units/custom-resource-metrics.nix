# Tests for the plugin kix/lib/plugins/custom-resource-metrics and the
# kube-state-metrics package that reads its ConfigMap: which kinds get an
# entry, what each entry says, what the ClusterRole grants, and that the pod
# mounts the file its flag names.

{
  lib,
  eval,
  mkCluster,
  manifests,
  evalFails,
  ofKind,
  byName,
  ...
}:

let
  kubeStateMetrics = import ../../../packages/stable/kube-state-metrics;

  condition = type: status: { condition = { inherit type status; }; };

  # A package with one custom resource for each entry of `crs`. Each entry
  # names its `kind`, and `kinds` holds the ready rule of each kind.
  operands = kinds: crs: {
    meta.version = "test";
    build =
      { self, scope, ... }:
      {
        crds = lib.mapAttrs (
          kind: readiness:
          scope.mkCRDRef {
            group = "example.com";
            inherit kind readiness;
            plural = "${lib.toLower kind}s";
            version = "v1";
            servedVersions = [
              "v1"
              "v1alpha1"
            ];
            controller = null;
            holdsData = false;
          }
        ) kinds;
        root = self.marker;
        marker = scope.mkResource {
          apiVersion = "v1";
          kind = "ConfigMap";
          name = "operands";
        };
      }
      // lib.mapAttrs (
        name: args: scope.mkCR self.crds.${args.kind} (removeAttrs args [ "kind" ] // { inherit name; })
      ) crs;
  };

  kinds = {
    Widget = condition "Ready" "True" // {
      failed = [
        {
          condition = {
            type = "Ready";
            status = "False";
            reason = "Rejected";
          };
        }
      ];
    };
    Push = condition "example.com/Reconcile" "False";
    Phased = {
      path = "/status/phase";
      equals = "Running";
    };
    Mixed = condition "Ready" "True";
    Unused = condition "Ready" "True";
  };
  crs = {
    widget.kind = "Widget";
    widget-alpha = {
      kind = "Widget";
      version = "v1alpha1";
    };
    push.kind = "Push";
    phased.kind = "Phased";
    mixed.kind = "Mixed";
    mixed-own = {
      kind = "Mixed";
      readiness = condition "Stopped" "True";
    };
  };

  clusterWith =
    modules:
    mkCluster (
      [
        {
          namespaces.app = { };
          instances.app.operands.package = operands kinds crs;
        }
      ]
      ++ modules
    );
  withKsm = config: {
    instances.monitoring.ksm = {
      package = kubeStateMetrics;
      inherit config;
    };
  };

  ownMetrics = kind: {
    inherit kind;
    version = "v1";
    metricNamePrefix = "own";
    commonLabels.team = "a";
    labelsFromPath.widget = [
      "metadata"
      "name"
    ];
    metrics = [
      {
        name = "size";
        help = "Size.";
        each = {
          type = "Gauge";
          gauge.path = [
            "spec"
            "size"
          ];
        };
      }
    ];
  };

  cluster = clusterWith [ (withKsm { }) ];
  ms = manifests cluster;
  derivedName = "ksm-custom-resources";
  configOf = ms: byName derivedName (ofKind "ConfigMap" ms);
  entries = (builtins.fromJSON (configOf ms).data."config.yaml").spec.resources;
  entryFor = kind: lib.findFirst (e: e.groupVersionKind.kind == kind) null entries;
  metricOf = kind: (builtins.head (entryFor kind).metrics).each;
  derivedIn = ms: builtins.filter (m: lib.hasSuffix "-custom-resources" m.metadata.name) ms;
  podOf = ms: (byName "ksm" (ofKind "Deployment" ms)).spec.template.spec;
  argsOf = ms: (builtins.head (podOf ms).containers).args;
  show = builtins.toJSON;
in
{
  # One entry for each kind with one ready condition. A path rule, custom
  # resources that disagree, and a kind with no custom resource give none,
  # and a kind in two versions gives one.
  custom-resource-metrics-kinds =
    let
      got = map (e: e.groupVersionKind) entries;
    in
    got == [
      {
        group = "example.com";
        version = "v1";
        kind = "Push";
      }
      {
        group = "example.com";
        version = "v1";
        kind = "Widget";
      }
    ]
    || throw "entries: ${show got}";

  # The label `type` names the condition in both forms. Ready at "True" reads
  # the status as a number, and an object without the condition gives 0.
  # Ready at "False" gives 1 for that status.
  custom-resource-metrics-values =
    let
      widget = entryFor "Widget";
      push = metricOf "Push";
    in
    (
      widget.metricNamePrefix == "kix"
      && (builtins.head widget.metrics).name == "custom_resource_ready"
      &&
        widget.commonLabels == {
          group = "example.com";
          kind = "Widget";
          type = "Ready";
        }
      &&
        metricOf "Widget" == {
          type = "Gauge";
          gauge = {
            path = [
              "status"
              "conditions"
              "[type=Ready]"
              "status"
            ];
            nilIsZero = true;
          };
        }
      && push.type == "StateSet"
      &&
        push.stateSet.path == [
          "status"
          "conditions"
          "[type=example.com/Reconcile]"
        ]
      && push.stateSet.list == [ "False" ]
      && push.stateSet.labelName == "type"
      && push.stateSet.labelsFromPath.type == [ "type" ]
    )
    || throw "entries: ${show entries}";

  # The ClusterRole reads the listed kinds and CustomResourceDefinitions,
  # and nothing else. Its binding names the ServiceAccount of the pod.
  custom-resource-metrics-role =
    let
      role = byName derivedName (ofKind "ClusterRole" ms);
      binding = byName derivedName (ofKind "ClusterRoleBinding" ms);
      verbs = [
        "list"
        "watch"
      ];
    in
    (
      role.rules == [
        {
          apiGroups = [ "apiextensions.k8s.io" ];
          resources = [ "customresourcedefinitions" ];
          inherit verbs;
        }
        {
          apiGroups = [ "example.com" ];
          resources = [
            "pushs"
            "widgets"
          ];
          inherit verbs;
        }
      ]
      && binding.roleRef.name == derivedName
      &&
        binding.subjects == [
          {
            kind = "ServiceAccount";
            name = (podOf ms).serviceAccountName;
            namespace = "monitoring";
          }
        ]
    )
    || throw "role ${show role.rules}, binding ${show binding}";

  # The pod mounts the ConfigMap, may start without it, and its flag names
  # the file.
  custom-resource-metrics-mounted =
    let
      pod = podOf ms;
      volume = lib.findFirst (v: (v.configMap.name or null) == derivedName) null pod.volumes;
      mount = lib.findFirst (m: m.name == volume.name) null (builtins.head pod.containers).volumeMounts;
    in
    (
      (configOf ms).metadata.namespace == "monitoring"
      && volume.configMap.optional
      && builtins.elem "--custom-resource-state-config-file=${mount.mountPath}/config.yaml" (argsOf ms)
      && builtins.elem "--continue-without-custom-resource-state-config-file" (argsOf ms)
    )
    || throw "pod: ${show pod}";

  # The audit of untracked names leaves out the ConfigMap, which the build
  # contains, and still lists a name that nothing in the build creates.
  custom-resource-metrics-not-audited =
    let
      outsider = {
        meta.version = "test";
        build =
          {
            self,
            scope,
            kix,
            ...
          }:
          {
            cm = scope.mkResource {
              apiVersion = "v1";
              kind = "ConfigMap";
              name = "outsider";
              data.secret = kix.untrackedRef "made-elsewhere";
            };
            root = self.cm;
          };
      };
      report =
        (clusterWith [
          (withKsm { })
          { scorecard.enable = true; }
          { instances.app.outsider.package = outsider; }
        ]).scorecardReport;
      got = map (f: f.resource) (
        builtins.filter (f: lib.hasSuffix "noUntrackedReferences" (f.rule or "")) report.findings
      );
    in
    got == [ "made-elsewhere" ] || throw "audited names: ${show got}";

  # A file the user names replaces the package's.
  custom-resource-metrics-own-file =
    let
      own = "--custom-resource-state-config-file=/etc/own.yaml";
      got = builtins.filter (lib.hasPrefix "--custom-resource-state-config-file") (
        argsOf (manifests (clusterWith [ (withKsm { extraArgs = [ own ]; }) ]))
      );
    in
    got == [ own ] || throw "flags: ${show got}";

  # `customResources` adds an entry and the access to read its kind.
  custom-resource-metrics-own-kind =
    let
      ms = manifests (clusterWith [
        (withKsm { customResources."gadgets.other.example" = ownMetrics "Gadget"; })
      ]);
      resources = (builtins.fromJSON (configOf ms).data."config.yaml").spec.resources;
      gadget = lib.findFirst (e: e.groupVersionKind.kind == "Gadget") null resources;
      rules = (byName derivedName (ofKind "ClusterRole" ms)).rules;
    in
    (
      builtins.length resources == 3
      && gadget.groupVersionKind.group == "other.example"
      && gadget.metricNamePrefix == "own"
      && map (m: m.name) gadget.metrics == [ "size" ]
      && builtins.any (r: r.apiGroups == [ "other.example" ] && r.resources == [ "gadgets" ]) rules
    )
    || throw "entries: ${show resources}, rules: ${show rules}";

  # A kind that also has a ready condition keeps one entry with both metrics,
  # and each metric keeps its own prefix and labels.
  custom-resource-metrics-own-kind-joined =
    let
      ms = manifests (clusterWith [
        (withKsm { customResources."widgets.example.com" = ownMetrics "Widget"; })
      ]);
      resources = (builtins.fromJSON (configOf ms).data."config.yaml").spec.resources;
      widgets = builtins.filter (e: e.groupVersionKind.kind == "Widget") resources;
      widget = builtins.head widgets;
      ready = builtins.head widget.metrics;
      size = lib.last widget.metrics;
    in
    (
      builtins.length widgets == 1
      && widget.metricNamePrefix == ""
      && ready.name == "kix_custom_resource_ready"
      && ready.commonLabels.type == "Ready"
      &&
        ready.labelsFromPath.name == [
          "metadata"
          "name"
        ]
      && ready.each == metricOf "Widget"
      && size.name == "own_size"
      && size.commonLabels == { team = "a"; }
      &&
        size.labelsFromPath == {
          widget = [
            "metadata"
            "name"
          ];
        }
    )
    || throw "entries: ${show resources}";

  custom-resource-metrics-own-kind-refused =
    let
      refused = config: evalFails (clusterWith [ (withKsm config) ]);
      own = ownMetrics "Gadget";
    in
    (
      refused { customResources.gadgets = own; }
      && refused { customResources."gadgets.other.example" = removeAttrs own [ "metrics" ]; }
      && refused {
        customResources."gadgets.other.example" = own;
        extraArgs = [ "--custom-resource-state-config-file=/etc/own.yaml" ];
      }
    )
    || throw "a key without a group, or a file that replaces the entries, was accepted";

  # With no kind to list, the file is written with no entry, so that
  # kube-state-metrics drops the kinds it read before.
  custom-resource-metrics-no-kind =
    let
      config = configOf (manifests (mkCluster [ (withKsm { }) ]));
    in
    (builtins.fromJSON config.data."config.yaml").spec.resources == [ ]
    || throw "config: ${show config}";

  # Nothing is written without a reader. An import that republishes another
  # cluster's `out` is not a reader.
  custom-resource-metrics-no-reader =
    let
      noReader = derivedIn (manifests (clusterWith [ ]));
      imported = derivedIn (
        manifests (clusterWith [
          {
            instances.monitoring.ksm.package = eval.mkImport {
              out.customResourceMetrics = {
                configMapName = derivedName;
                configKey = "config.yaml";
                serviceAccountName = "ksm";
              };
            };
          }
        ])
      );
    in
    (noReader == [ ] && imported == [ ])
    || throw "derived objects: ${show { inherit noReader imported; }}";

  # Each kube-state-metrics gets its own ConfigMap and role.
  custom-resource-metrics-two-readers =
    let
      got = map (m: "${m.kind}/${m.metadata.name}") (
        derivedIn (
          manifests (clusterWith [
            (withKsm { })
            { instances.other.ksm-two.package = kubeStateMetrics; }
          ])
        )
      );
    in
    builtins.length got == 6 && builtins.length (lib.unique got) == 6
    || throw "derived objects: ${show got}";
}
