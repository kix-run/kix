# Values the mayastor build files share: the release, names and labels, the
# addresses components dial, and the helpers for images, flags, env, wait
# probes, and placement.
{
  lib,
  kix,
  scope,
}:

rec {
  # meta.version, the release check on each image tag, and the DiskPool CRD
  # version and RBAC in this package are written for this release.
  release = "2.12.2";

  name = scope.instanceName;
  ns = scope.namespaceName;

  # Each workload selects on its own component, so no selector claims
  # another component's pods.
  componentLabels = component: scope.selectorLabels // { "app.kubernetes.io/component" = component; };

  # io-engine's config file and its NVMe reservation state
  # (persist-through-power-loss) live here on each io-engine node. Upstream
  # uses the Helm release name, so an instance named like a release finds
  # the same directory.
  hostDir = "/var/local/${name}";

  # The Mayastor images are published for amd64 only.
  amd64 = {
    "kubernetes.io/arch" = "amd64";
  };

  # The labels of the nodes that run io-engine: `ioEngine.nodeSelector`, or
  # upstream's engine label when it is null.
  defaultIoEngineLabels = {
    "openebs.io/engine" = "mayastor";
  };
  ioEngineLabels =
    config:
    if config.ioEngine.nodeSelector == null then
      defaultIoEngineLabels
    else
      config.ioEngine.nodeSelector;

  # The StorageClass parameters that place a volume's replicas by node or
  # pool labels. The CSI controller refuses to create a volume whose class
  # sets more than one of them (validate_single_topology_param in
  # control-plane/csi-driver/src/context.rs upstream).
  topologyParameters = [
    "nodeSpreadTopologyKey"
    "nodeHasTopologyKey"
    "nodeAffinityTopologyLabel"
    "poolHasTopologyKey"
    "poolAffinityTopologyLabel"
  ];

  # Return `config.storageClasses` as the package renders them. At
  # availability `zone`, a class with two or more replicas that sets no
  # topology parameter gets `nodeSpreadTopologyKey` set to the cluster's
  # zone label, so Mayastor puts each replica of a volume in a different
  # zone. A class that sets `nodeSpreadTopologyKey`, even to null, keeps
  # its own value. Without the parameter Mayastor still puts each replica
  # on a different node, which is what `node` needs.
  classes =
    {
      config,
      availability,
      clusterConfig,
    }:
    lib.mapAttrs (
      _: cls:
      let
        p = cls.parameters;
        chosen = p ? nodeSpreadTopologyKey || builtins.any (k: (p.${k} or null) != null) topologyParameters;
      in
      if availability == "zone" && lib.toInt p.repl >= 2 && !chosen then
        cls
        // {
          parameters = p // {
            nodeSpreadTopologyKey = clusterConfig.cluster.topology.zoneKey;
          };
        }
      else
        cls
    ) config.storageClasses;

  # Return the node label keys a class spreads replicas by: the lines of
  # its `nodeSpreadTopologyKey`, each a key or `key: value`, as upstream's
  # parse_topology_param reads them.
  spreadKeys =
    cls:
    let
      value = cls.parameters.nodeSpreadTopologyKey or null;
    in
    if value == null then
      [ ]
    else
      builtins.filter (k: k != "") (
        map (line: lib.trim (builtins.head (lib.splitString ":" line))) (lib.splitString "\n" value)
      );

  # The poolEncryptionKey dependency with its key checked, or null when it
  # is not wired.
  poolKey =
    dep:
    kix.contracts.secret.helpers.use {
      inherit scope dep;
      arg = "poolEncryptionKey";
      keys = [ "encryption_parameters" ];
    };

  # Upstream's tolerations on the control plane: move off a lost node after
  # 5 seconds instead of the default 300.
  controlPlaneTolerations =
    map
      (key: {
        inherit key;
        operator = "Exists";
        effect = "NoExecute";
        tolerationSeconds = 5;
      })
      [
        "node.kubernetes.io/unreachable"
        "node.kubernetes.io/not-ready"
      ];

  # The addresses components dial. Each is built from a Service's
  # `out.fqdn` or `out.url`, which carry the endpoint that network policy
  # and ordering derive from. The binaries take an https URL for gRPC
  # endpoints whether or not TLS is on.
  endpoints = self: {
    etcdStore = "${self.etcdService.out.fqdn}:2379";
    etcdUrl = self.etcdService.out.url { port = 2379; };
    coreGrpc = self.agentCoreService.out.url {
      scheme = "https";
      port = 50051;
    };
    clusterAgent = self.agentCoreService.out.url {
      scheme = "https";
      port = 50052;
    };
    rest = self.apiRestService.out.url { port = 8081; };
  };

  # An init container that waits until `host` accepts connections on
  # `port`. Each container waits only for the Service it dials: a wait on
  # another Service would add a network-policy allow that exists only for
  # the wait. `trap` makes the shell exit on SIGTERM, which it ignores as
  # PID 1.
  waitFor = config: what: host: port: {
    name = "wait-${what}";
    image = kix.image.ref config.init.image;
    imagePullPolicy = config.init.image.pullPolicy;
    command = [
      "sh"
      "-ec"
      "trap 'exit 1' TERM; until nc -vzw 5 ${host} ${toString port}; do echo waiting for ${what}; sleep 1; done"
    ];
    resources = initResources;
    securityContext.readOnlyRootFilesystem = true;
  };

  initResources = {
    requests = {
      cpu = "10m";
      memory = "16Mi";
    };
    limits = {
      cpu = "50m";
      memory = "32Mi";
    };
  };

  # Return a component's flags: `args` as `kix.mergeArgs` takes it, then the
  # `extraArgs` of the instance option `option`. The binaries parse flags
  # with clap (control-plane/agents/src/bin/core/main.rs upstream and its
  # siblings) and refuse a single-value flag given twice, so each tunable is
  # a `defaults` entry that `extraArgs` replaces.
  args =
    { option, args }:
    kix.mergeArgs {
      inherit scope option args;
      parser = "gnu";
    };

  fieldRef = path: { valueFrom.fieldRef.fieldPath = path; };

  # A component's env: `defaults` the instance may override or remove,
  # then the instance's `env`, then the variables the package owns.
  # `option` is the instance's env option, which the refusal names.
  env =
    {
      option,
      defaults ? { },
      owned ? { },
    }:
    instanceEnv:
    kix.mkEnvVars (
      kix.mergeEnv {
        inherit scope option defaults;
        owned = lib.optional (owned != { }) {
          vars = owned;
          from = "the pod's Downward API fields, which the package's flags and the program read";
        };
      } instanceEnv
    );
}
