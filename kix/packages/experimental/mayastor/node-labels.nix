# The Job that copies the label keys the classes spread replicas by from
# each pool node's Kubernetes Node to Mayastor's node labels
# (`node-labels.py`). Mayastor 2.12.2 creates a node record with no labels
# when io-engine registers (register_node in
# control-plane/agents/src/bin/core/node/specs.rs upstream) and changes
# them only through api-rest, so `nodeSpreadTopologyKey` finds nothing
# until something sets them. Rendered only when a class spreads by a key
# and the instance declares a pool.
{
  self,
  config,
  clusterConfig,
  scope,
  lib,
  kix,
  availability,
  ...
}:

let
  c = import ./common.nix { inherit lib kix scope; };
  inherit (c) name ns;

  keys = lib.unique (
    lib.concatMap c.spreadKeys (
      builtins.attrValues (c.classes { inherit config availability clusterConfig; })
    )
  );
  nodes = lib.unique (map (p: p.node) (builtins.attrValues config.diskPools));
  enabled = keys != [ ] && nodes != [ ];

  labels = c.componentLabels "node-labels";
  roleName = "${name}-node-labels";

  inherit (scope.rbac)
    core
    grant
    allow
    restrictTo
    mkClusterRoleSet
    ;

  roles = mkClusterRoleSet scope {
    subjects = [
      {
        kind = "ServiceAccount";
        name = self.nodeLabelsServiceAccount.out.name;
        namespace = ns;
      }
    ];
    inherit labels;
    roles.${roleName} = grant [
      (core.nodes |> restrictTo nodes |> allow [ "get" ])
    ];
  };
in
if !enabled then
  {
    nodeLabelsServiceAccount = null;
    nodeLabelsClusterRole = null;
    nodeLabelsClusterRoleBinding = null;
    nodeLabelsScript = null;
    nodeLabels = null;
  }
else
  {
    nodeLabelsServiceAccount = scope.mkResource {
      apiVersion = "v1";
      kind = "ServiceAccount";
      name = roleName;
      inherit labels;
      extra.automountServiceAccountToken = true;
    };
    nodeLabelsClusterRole = roles.${roleName};
    nodeLabelsClusterRoleBinding = roles."${roleName}-binding";

    nodeLabelsScript = scope.mkResource {
      apiVersion = "v1";
      kind = "ConfigMap";
      name = roleName;
      inherit labels;
      data."node-labels.py" = builtins.readFile ./node-labels.py;
    };

    # A pool is ready once io-engine on its node has registered, so the
    # Mayastor node record exists when the Job runs.
    nodeLabels =
      {
        name = roleName;
        inherit labels;
        requires = builtins.attrValues self.pools ++ [ self.nodeLabelsClusterRoleBinding ];
        spec = {
          backoffLimit = 6;
          template = {
            metadata.labels = labels;
            spec = {
              restartPolicy = "OnFailure";
              serviceAccount = self.nodeLabelsServiceAccount;
              enableServiceLinks = false;
              securityContext = {
                runAsNonRoot = true;
                runAsUser = 65534;
                runAsGroup = 65534;
                seccompProfile.type = "RuntimeDefault";
              };
              containers = [
                {
                  name = "node-labels";
                  image = kix.image.ref config.nodeLabels.image;
                  imagePullPolicy = config.nodeLabels.image.pullPolicy;
                  command = [
                    "python3"
                    "/script/node-labels.py"
                  ];
                  env = kix.mkEnvVars {
                    REST_URL = (c.endpoints self).rest;
                    NODES = lib.concatStringsSep " " nodes;
                    LABEL_KEYS = lib.concatStringsSep " " keys;
                    # The root filesystem is read-only.
                    PYTHONDONTWRITEBYTECODE = "1";
                  };
                  resources = {
                    requests = {
                      cpu = "10m";
                      memory = "32Mi";
                    };
                    limits = {
                      cpu = "100m";
                      memory = "128Mi";
                    };
                  };
                  securityContext = {
                    readOnlyRootFilesystem = true;
                    allowPrivilegeEscalation = false;
                    capabilities.drop = [ "ALL" ];
                  };
                }
              ];
            };
          };
        };
      }
      |> kix.withMounts [
        (kix.mount.configMap self.nodeLabelsScript {
          name = "script";
          mountPath = "/script";
          readOnly = true;
        })
      ]
      |> scope.mkJob;
  }
