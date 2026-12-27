# Tests for `instances.<ns>.<name>.approve` and `cluster.podSecurity`
# (eval/approvals.nix and eval/checks/pod-security.nix): which
# needs the floor refuses, how an approval covers a need, the error for an
# approval no pod uses, approve-only blocks for automatic instances, and the
# namespace label the approvals derive.

{
  lib,
  mkCluster,
  baseInstances,
  evalFails,
  manifests,
  byName,
  ofKind,
  containerBase,
  ...
}:

let
  # The evaluator loaded so that a failed assertion does not stop the
  # build, which leaves `diagnostics.failedAssertions` readable.
  evalCaught = (import ../caught.nix { inherit lib; }).loadCaught ../../eval {
    inherit lib;
    k8s = import ../../core { inherit lib; };
    self = ../../../..;
    kixlib = (import ../caught.nix { inherit lib; }).loadCaught ../../vocab { inherit lib; };
  };

  container = containerBase // {
    name = "agent";
    image = "registry.example.com/agent:1";
    securityContext.runAsNonRoot = true;
  };

  # A package with one DaemonSet whose pod spec is `spec`, plus the parts
  # `extraParts` returns. `aliases` makes it a catalog answer.
  podPackage =
    {
      spec,
      extraParts ? _: { },
      aliases ? [ ],
    }:
    {
      meta = {
        version = "test";
      }
      // lib.optionalAttrs (aliases != [ ]) { defaultAliases = aliases; };
      build =
        { self, scope, ... }:
        {
          agent = scope.mkDaemonSet {
            name = "agent";
            spec = {
              selector.matchLabels = scope.selectorLabels;
              template = {
                metadata.labels = scope.selectorLabels;
                spec = {
                  containers = [ container ];
                }
                // spec;
              };
            };
          };
          root = self.agent;
        }
        // extraParts scope;
    };

  # Reads two host folders: one through a read-only mount, one writable.
  logAgent = podPackage {
    spec = {
      volumes = [
        {
          name = "pods";
          hostPath.path = "/var/log/pods";
        }
        {
          name = "state";
          hostPath.path = "/var/lib/agent";
        }
      ];
      containers = [
        (
          container
          // {
            volumeMounts = [
              {
                name = "pods";
                mountPath = "/pods";
                readOnly = true;
              }
              {
                name = "state";
                mountPath = "/state";
              }
            ];
          }
        )
      ];
    };
  };

  hostNetworkAgent = podPackage { spec.hostNetwork = true; };

  # The Pod Security failures of a cluster with `instances.web.app` running
  # `package`, merged with `extra`.
  failedWith =
    extra: package:
    builtins.filter
      (a: lib.hasPrefix "podSecurity." (a.rule or "") && (a.instance or null) == "web/app")
      (evalCaught.buildCluster {
        name = "test";
        modules = [
          baseInstances
          (lib.recursiveUpdate { instances.web.app.package = package; } extra)
        ];
      }).diagnostics.failedAssertions;

  failed = approve: failedWith { instances.web.app.approve = approve; };

  messages = fs: map (f: f.message) fs;

  says = needles: fs: builtins.any (m: builtins.all (n: lib.hasInfix n m) needles) (messages fs);

  labelOf =
    ns: modules:
    ((byName ns (ofKind "Namespace" (manifests (mkCluster modules)))).metadata.labels or { })
    ."pod-security.kubernetes.io/enforce" or null;
in
{
  # A host folder approval covers every path under it by whole segments. A
  # plain path approves read-only mounts, and a writable mount needs
  # `write = true`.
  approvals-host-path-prefix-and-write =
    let
      exact = failed {
        hostPath = [
          "/var/log"
          {
            path = "/var/lib";
            write = true;
          }
        ];
      } logAgent;
      readOnly = failed {
        hostPath = [
          "/var/log"
          "/var/lib"
        ];
      } logAgent;
      partial = failed {
        hostPath = [
          "/var/lo"
          {
            path = "/var/lib";
            write = true;
          }
        ];
      } logAgent;
      none = failed { } logAgent;
    in
    (
      exact == [ ]
      && says [ "hostPath /var/lib/agent (read-write)" ] readOnly
      && says [
        "lists settings that this instance does not use or that `cluster.podSecurity` already allows:\n  hostPath /var/lib\n"
      ] readOnly
      && says [
        "Set:  instances.web.app.approve = { hostPath = [ \"/var/log\" { path = \"/var/lib/agent\"; write = true; } ]; };"
      ] readOnly
      && says [ "hostPath /var/log/pods (read-only)" ] partial
      && says [
        "lists settings that this instance does not use or that `cluster.podSecurity` already allows"
        "hostPath /var/lo"
      ] partial
      && says [
        "This instance needs cluster approval for 1 setting:"
        "(no reason given)"
        "Set:  instances.web.app.approve = { hostPath = [ \"/var/log/pods\" { path = \"/var/lib/agent\"; write = true; } ]; };"
      ] none
      && map (f: f.package or null) none == [ "inline package test" ]
    )
    || throw "host paths: exact ${builtins.toJSON (messages exact)}; read-only ${builtins.toJSON (messages readOnly)}; partial ${builtins.toJSON (messages partial)}; none ${builtins.toJSON (messages none)}";

  # An approval that no pod uses is refused, and so is one for a control the
  # floor already allows. The `Set:` line of the missing-approval error
  # leaves the unused entries out.
  approvals-unused-refused =
    let
      extra = failed {
        hostNetwork = true;
        hostPID = true;
      } hostNetworkAgent;
      allowed = failed {
        hostNetwork = true;
        capabilities = [ "CHOWN" ];
      } hostNetworkAgent;
      both = failed { hostPID = true; } hostNetworkAgent;
      # An approval for image volumes, which every level allows, carries the
      # id of its change record.
      image = failed {
        hostNetwork = true;
        volumeTypes = [ "image" ];
      } hostNetworkAgent;
      ids = map (f: f.id or null);
    in
    (
      builtins.length extra == 1
      && says [
        "`approve` lists settings that this instance does not use or that `cluster.podSecurity` already allows:\n  hostPID"
      ] extra
      && builtins.length allowed == 1
      && says [ "capabilities CHOWN" ] allowed
      && says [
        "lists settings that this instance does not use or that `cluster.podSecurity` already allows"
        "hostPID"
      ] both
      && says [ "Set:  instances.web.app.approve = { hostNetwork = true; };" ] both
      && says [ "volumeTypes image" ] image
      && ids image == [ "K3522" ]
      && ids allowed == [ null ]
    )
    || throw "unused: extra ${builtins.toJSON (messages extra)}; allowed ${builtins.toJSON (messages allowed)}; both ${builtins.toJSON (messages both)}";

  # A capability the baseline floor allows needs no approval there, and an
  # approval for it is refused with a note that the floor allows it. Under
  # the restricted floor, the same capability and running as root need
  # approval, and the namespace gets the level the approvals need.
  approvals-floor-decides-what-needs-approval =
    let
      rootChown = podPackage {
        spec.containers = [
          (
            container
            // {
              securityContext = {
                runAsUser = 0;
                capabilities.add = [ "CHOWN" ];
              };
            }
          )
        ];
      };
      approval = {
        runAsRoot = true;
        capabilities = [ "CHOWN" ];
      };
      restricted.cluster.podSecurity = "restricted";
      atBaseline = failed { } rootChown;
      approvedAtBaseline = failed approval rootChown;
      atRestricted = failedWith restricted rootChown;
      approvedAtRestricted = failedWith (
        restricted // { instances.web.app.approve = approval; }
      ) rootChown;
    in
    (
      atBaseline == [ ]
      && says [
        "runAsRoot (already allowed by cluster.podSecurity = \"baseline\")"
        "capabilities CHOWN (already allowed by cluster.podSecurity = \"baseline\")"
      ] approvedAtBaseline
      && says [ "needs cluster approval for 2 settings" "runAsRoot" "capabilities CHOWN" ] atRestricted
      && approvedAtRestricted == [ ]
      &&
        labelOf "web" [
          restricted
          {
            instances.web.app = {
              package = rootChown;
              approve = approval;
            };
          }
        ] == "baseline"
    )
    || throw "floors: baseline ${builtins.toJSON (messages approvedAtBaseline)}; restricted ${builtins.toJSON (messages atRestricted)} ${builtins.toJSON (messages approvedAtRestricted)}";

  # Under the restricted floor, a pod that needs nothing but leaves its
  # hardening unset fails the namespace's level, not the approval check.
  approvals-restricted-floor-checks-hardening-through-the-label =
    let
      found = failedWith { cluster.podSecurity = "restricted"; } (podPackage {
        spec = { };
      });
    in
    (
      builtins.length found == 1
      && (builtins.head found).rule == "podSecurity.level"
      && says [
        "violates Pod Security level \"restricted\""
        "set by cluster.podSecurity"
      ] found
    )
    || throw "restricted hardening: ${builtins.toJSON (messages found)}";

  # Another instance's approval widens the namespace, but not the level an
  # instance's own pods are checked at. Under the restricted floor, an
  # unhardened pod beside an instance that approves root still fails.
  approvals-own-level-holds-in-a-widened-namespace =
    let
      rootPod = podPackage {
        spec.containers = [ (container // { securityContext.runAsUser = 0; }) ];
      };
      cluster = evalCaught.buildCluster {
        name = "test";
        modules = [
          {
            cluster.podSecurity = "restricted";
            instances.web = {
              root = {
                package = rootPod;
                approve.runAsRoot = true;
              };
              app.package = podPackage { spec = { }; };
            };
          }
        ];
      };
      found = builtins.filter (
        a: (a.rule or "") == "podSecurity.level" && (a.instance or null) == "web/app"
      ) cluster.diagnostics.failedAssertions;
    in
    (
      builtins.length found == 1
      && says [
        "violates Pod Security level \"restricted\""
        "relaxed only by this instance's `approve`"
      ] found
    )
    || throw "own level: ${builtins.toJSON (messages found)}";

  # A binding to cluster-admin needs approval at every floor, and its reason
  # comes from `needs.clusterAdmin` on the builder. It does not widen the
  # namespace.
  approvals-cluster-admin =
    let
      admin = podPackage {
        spec = { };
        extraParts = scope: {
          binding = scope.mkClusterResource {
            apiVersion = "rbac.authorization.k8s.io/v1";
            kind = "ClusterRoleBinding";
            name = "agent-admin";
            needs.clusterAdmin = "manages every namespace's objects";
            extra = {
              roleRef = {
                apiGroup = "rbac.authorization.k8s.io";
                kind = "ClusterRole";
                name = "cluster-admin";
              };
              subjects = [ ];
            };
          };
        };
      };
      refused = failed { } admin;
      # A reason on a binding that grants less is refused.
      viewer = podPackage {
        spec = { };
        extraParts = scope: {
          binding = scope.mkClusterResource {
            apiVersion = "rbac.authorization.k8s.io/v1";
            kind = "ClusterRoleBinding";
            name = "agent-view";
            needs.clusterAdmin = "reads every namespace";
            extra = {
              roleRef = {
                apiGroup = "rbac.authorization.k8s.io";
                kind = "ClusterRole";
                name = "view";
              };
              subjects = [ ];
            };
          };
        };
      };
    in
    (
      says [
        "ClusterRoleBinding/agent-admin:\n    clusterAdmin\n        manages every namespace's objects"
        "Set:  instances.web.app.approve = { clusterAdmin = true; };"
      ] refused
      && failed { clusterAdmin = true; } admin == [ ]
      && evalFails (mkCluster [
        baseInstances
        { instances.web.app.package = viewer; }
      ])
      &&
        labelOf "web" [
          {
            instances.web.app = {
              package = admin;
              approve.clusterAdmin = true;
            };
          }
        ] == "baseline"
    )
    || throw "cluster admin: ${builtins.toJSON (messages refused)}";

  # Pods an operator creates are approved under `createdPods`, apart from
  # the pods the package renders.
  approvals-created-pods =
    let
      operator = podPackage {
        spec = { };
        extraParts = scope: {
          proxies = scope.createdPods { needs.privileged = "the proxies program the node's routing table"; };
        };
      };
      wrongPlace = failed { privileged = true; } operator;
    in
    (
      failed { createdPods.privileged = true; } operator == [ ]
      && says [ "created pods:\n    privileged\n        the proxies program" ] wrongPlace
      && says [
        "lists settings that this instance does not use or that `cluster.podSecurity` already allows:\n  privileged"
      ] wrongPlace
      &&
        labelOf "web" [
          {
            instances.web.app = {
              package = operator;
              approve.createdPods.privileged = true;
            };
          }
        ] == "privileged"
    )
    || throw "created pods: ${builtins.toJSON (messages wrongPlace)}";

  # A namespace label stricter than an approval needs is refused. The label
  # does not stand in for an approval.
  approvals-namespace-label =
    let
      approved = {
        instances.web.app = {
          package = hostNetworkAgent;
          approve.hostNetwork = true;
        };
      };
    in
    (
      labelOf "web" [ approved ] == "privileged"
      && evalFails (mkCluster [
        baseInstances
        approved
        { namespaces.web.podSecurity = "baseline"; }
      ])
      &&
        labelOf "web" [
          approved
          { namespaces.web.podSecurity = "privileged"; }
        ] == "privileged"
      && failedWith { namespaces.web.podSecurity = "privileged"; } hostNetworkAgent != [ ]
    )
    || throw "a stricter namespace label was accepted, or a label stood in for an approval";

  # A block without `package` approves an instance Kix adds automatically.
  # Kix refuses one with no such instance, and one that sets other fields.
  approvals-approve-only-block =
    let
      consumer = {
        meta.version = "test";
        build =
          {
            self,
            scope,
            op,
            ...
          }:
          {
            cm = scope.mkResource {
              apiVersion = "v1";
              kind = "ConfigMap";
              name = "consumer";
              extra.data.op = op._meta.instanceName or "?";
            };
            root = self.cm;
          };
      };
      clusterWith =
        extra:
        mkCluster [
          baseInstances
          (lib.recursiveUpdate {
            availablePackages.op.package = podPackage {
              spec.hostNetwork = true;
              aliases = [ "op" ];
            };
            instances.web.consumer.package = consumer;
          } extra)
        ];
      builds = c: (builtins.tryEval (builtins.deepSeq (manifests c) true)).success;
    in
    (
      builds (clusterWith {
        instances.web.op.approve.hostNetwork = true;
      })
      && !builds (clusterWith { })
      && !builds (clusterWith {
        instances.web.other.approve.hostNetwork = true;
      })
      && !builds (clusterWith {
        instances.web.op = {
          approve.hostNetwork = true;
          config.x = 1;
        };
      })
      && !builds (clusterWith {
        instances.web.op = {
          approve.hostNetwork = true;
          optional = true;
        };
      })
    )
    || throw "an approve-only block for the automatic instance failed, or a wrong block was accepted. A new instance option needs its default in approveOnlyDefaults (eval/checks/approve-only.nix).";
}
