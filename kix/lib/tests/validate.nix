# Tests for the cross-resource resolution checks (kix/lib/eval/validate.nix)
# and for their wiring into buildCluster. Imported by ./default.nix into the
# same test matrix.
#
# The unit cases feed hand-built manifest lists to `crossResourceFailures`
# and check that exactly the expected check fires. The cluster cases go
# through buildCluster to prove the checks gate evaluation and that the
# manifest list they receive has one entry per resource.

{
  lib,
  k8s,
  eval,
  validate,
  mkCluster,
  baseInstances,
  manifests,
  evalFails,
}:

let
  inherit (import ../core/util.nix { inherit lib; }) plain;
  # Kix's own annotation keys and API names, spelled once in
  # core/annotations.nix.
  kixAnnotations = import ../core/annotations.nix;
  kixKeys = kixAnnotations.keys;
  # Each manifest's identity hash is a readable stand-in built from its
  # kind, namespace and name; `dependsOn` writes the same ids, so check 21
  # can follow kix.run/depends-on in hand-built lists.
  idOf = m: "${m.kind}-${m.metadata.namespace or "_"}-${m.metadata.name}";
  dependsOn = targets: {
    metadata.annotations.${kixKeys.dependsOn} = builtins.concatStringsSep "," (map idOf targets);
  };
  failures =
    ms:
    map validate.failureText (
      validate.crossResourceFailures {
        manifests = ms;
        identityHashes = map idOf ms;
        owners = map (_: null) ms;
      }
    );

  # Failures with externalNames set as well.
  failuresWith =
    { manifests, externalNames }:
    map validate.failureText (
      validate.crossResourceFailures {
        inherit manifests externalNames;
        identityHashes = map idOf manifests;
        owners = map (_: null) manifests;
      }
    );

  # A manifest with the labels every kix resource carries.
  res =
    kind: ns: name: extra:
    lib.recursiveUpdate {
      apiVersion = "v1";
      inherit kind;
      metadata = {
        inherit name;
        labels."app.kubernetes.io/managed-by" = "kix";
      }
      // lib.optionalAttrs (ns != null) { namespace = ns; };
    } extra;

  namespace = name: res "Namespace" null name { };

  podLabels = {
    app = "web";
  };

  deployment =
    ns: name: extra:
    res "Deployment" ns name (
      lib.recursiveUpdate {
        apiVersion = "apps/v1";
        spec = {
          selector.matchLabels = podLabels;
          template = {
            metadata.labels = podLabels;
            spec.containers = [
              {
                name = "web";
                ports = [
                  {
                    name = "http";
                    containerPort = 8080;
                  }
                ];
              }
            ];
          };
        };
      } extra
    );

  cronJob =
    ns: name:
    res "CronJob" ns name {
      apiVersion = "batch/v1";
      spec.jobTemplate.spec.template = {
        metadata.labels = {
          app = "nightly";
        };
        spec.containers = [
          {
            name = "job";
            ports = [
              {
                name = "metrics";
                containerPort = 9000;
              }
            ];
          }
        ];
      };
    };

  service =
    ns: name: selector: extra:
    res "Service" ns name (
      lib.recursiveUpdate {
        spec = {
          inherit selector;
          ports = [
            {
              port = 80;
              targetPort = "http";
            }
          ];
        };
      } extra
    );

  pdb =
    ns: name: selector: extra:
    res "PodDisruptionBudget" ns name (
      lib.recursiveUpdate {
        apiVersion = "policy/v1";
        spec = {
          minAvailable = 1;
          selector.matchLabels = selector;
        };
      } extra
    );

  # A ServiceRef marker as scope.mkServiceRef renders it: the operator's
  # pods exist by declaration.
  serviceRef =
    ns: svcName: selector:
    res "PackageInstance" ns "service-ref-${svcName}" {
      apiVersion = kixAnnotations.apiVersion;
      metadata.annotations = {
        ${kixKeys.mode} = "import";
        ${kixKeys.importKind} = "Service";
        ${kixKeys.importName} = svcName;
        ${kixKeys.serviceSelector} = builtins.toJSON selector;
        ${kixKeys.servicePorts} = builtins.toJSON [
          {
            name = "http";
            port = 80;
          }
        ];
      };
    };

  # A Job whose pod labels satisfy a Service selector in its namespace.
  job =
    ns: name: labels:
    res "Job" ns name {
      apiVersion = "batch/v1";
      spec.template = {
        metadata.labels = labels;
        spec = {
          restartPolicy = "Never";
          containers = [
            {
              name = "run";
              image = "img:1";
            }
          ];
        };
      };
    };

  base = ns: [
    (namespace ns)
    (deployment ns "web" { })
    (service ns "web" podLabels { })
  ];

  # The failure records of `ms`.
  crossOf =
    ms:
    validate.crossResourceFailures {
      manifests = ms;
      identityHashes = map idOf ms;
      owners = map (_: null) ms;
    };

  # The names of the checks that fail on `ms`, one per failure.
  rulesOf =
    ms:
    map (f: f.rule) (
      validate.crossResourceFailures {
        manifests = ms;
        identityHashes = map idOf ms;
        owners = map (_: null) ms;
      }
    );

  # The one failure, which the check `name` raises and whose text contains
  # `needle`, and nothing else.
  onlyFailure =
    name: needle: ms:
    let
      fs = failures ms;
    in
    (
      builtins.length fs == 1
      && lib.hasInfix needle (builtins.head fs)
      && rulesOf ms == [ "validation.${name}" ]
    )
    || throw "expected exactly one failure of ${name} containing '${needle}', got: ${builtins.toJSON (rulesOf ms)} ${builtins.toJSON fs}";

  # Exactly one failure per needle, each containing its needle, raised by
  # the checks `names`.
  failuresInclude =
    names: needles: ms:
    let
      fs = failures ms;
    in
    (
      builtins.length fs == builtins.length needles
      && builtins.all (n: builtins.any (lib.hasInfix n) fs) needles
      && lib.sort (a: b: a < b) (rulesOf ms) == lib.sort (a: b: a < b) (map (n: "validation.${n}") names)
    )
    || throw "expected failures containing ${builtins.toJSON needles}, got: ${builtins.toJSON (rulesOf ms)} ${builtins.toJSON fs}";

  clean =
    ms:
    let
      fs = failures ms;
    in
    fs == [ ] || throw "expected no failures, got: ${builtins.toJSON fs}";

  crdOf =
    kind: plural: scope:
    res "CustomResourceDefinition" null "${plural}.example.com" {
      apiVersion = "apiextensions.k8s.io/v1";
      spec = {
        group = "example.com";
        names.kind = kind;
        inherit scope;
        versions = [
          {
            name = "v1";
            served = true;
            storage = true;
          }
        ];
      };
    };
  crd = crdOf "Widget" "widgets";
  vmCrd = res "CustomResourceDefinition" null "vmclusters.operator.victoriametrics.com" {
    apiVersion = "apiextensions.k8s.io/v1";
    spec = {
      group = "operator.victoriametrics.com";
      names.kind = "VMCluster";
      scope = "Namespaced";
      versions = [
        {
          name = "v1beta1";
          served = true;
          storage = true;
        }
      ];
    };
  };

  # A CRD ref marker for a prometheus-operator kind in namespace `ns`, and
  # a custom resource of that kind that depends on it.
  promRef =
    ns: kind: plural:
    res "PackageInstance" ns "crd-ref-x-${plural}-monitoring-coreos-com" {
      apiVersion = kixAnnotations.apiVersion;
      metadata.annotations = {
        ${kixKeys.mode} = "import";
        ${kixKeys.importKind} = "CustomResourceDefinition";
        ${kixKeys.importApiVersion} = "apiextensions.k8s.io/v1";
        ${kixKeys.importName} = "${plural}.monitoring.coreos.com";
        ${kixKeys.crdKind} = kind;
        ${kixKeys.crdVersion} = "v1";
        ${kixKeys.crdServedVersions} = "v1";
        ${kixKeys.crdScope} = "Namespaced";
      };
    };
  # The CRD reference of CiliumNetworkPolicy, and a policy that depends on
  # it, as check 21 requires of a custom resource.
  cnpRef = res "PackageInstance" "a" "crd-ref-x-ciliumnetworkpolicies-cilium-io" {
    apiVersion = kixAnnotations.apiVersion;
    metadata.annotations = {
      ${kixKeys.mode} = "import";
      ${kixKeys.importKind} = "CustomResourceDefinition";
      ${kixKeys.importApiVersion} = "apiextensions.k8s.io/v1";
      ${kixKeys.importName} = "ciliumnetworkpolicies.cilium.io";
      ${kixKeys.crdKind} = "CiliumNetworkPolicy";
      ${kixKeys.crdVersion} = "v2";
      ${kixKeys.crdServedVersions} = "v2";
      ${kixKeys.crdScope} = "Namespaced";
    };
  };
  cnp =
    name: extra:
    res "CiliumNetworkPolicy" "a" name (
      lib.recursiveUpdate ({ apiVersion = "cilium.io/v2"; } // dependsOn [ cnpRef ]) extra
    );

  promCr = kind: plural: ns: name: [
    (promRef "a" kind plural)
    (res kind ns name (
      lib.recursiveUpdate { apiVersion = "monitoring.coreos.com/v1"; } (dependsOn [
        (promRef "a" kind plural)
      ])
    ))
  ];

  # Inline packages for the cluster-level cases.
  clusterConfigMapPackage = {
    build =
      { self, scope, ... }:
      {
        cm = scope.mkClusterResource {
          apiVersion = "v1";
          kind = "ConfigMap";
          name = "unns";
          data.k = "v";
        };
        root = self.cm;
      };
  };

  aliasedPackage = {
    build =
      { self, scope, ... }:
      {
        cm = scope.mkResource {
          apiVersion = "v1";
          kind = "ConfigMap";
          name = "twice";
          data.k = "v";
        };
        # Same resource under a second key: collectResources sees it twice.
        alias = self.cm;
        root = self.cm;
      };
  };

  # A provider that exposes an import marker through `out`, and a consumer
  # that holds that marker as a part. Both instances list the marker.
  markerProviderPackage = {
    build =
      { self, scope, ... }:
      {
        secret = scope.mkSecretRef {
          name = "creds";
          keys = [ "password" ];
        };
        cm = scope.mkResource {
          apiVersion = "v1";
          kind = "ConfigMap";
          name = "provider";
          data.k = "v";
        };
        root = {
          resource = self.cm;
          out.secret = self.secret;
        };
      };
  };
  markerConsumerPackage = {
    build =
      {
        self,
        scope,
        provider,
        ...
      }:
      {
        held = provider.out.secret;
        cm = scope.mkResource {
          apiVersion = "v1";
          kind = "ConfigMap";
          name = "consumer";
          data.secret = provider.out.secret.out.name;
        };
        root = self.cm;
      };
  };

  # Two packages that hold the same resource built outside any scope, so it
  # carries no `_build.builtBy`.
  holderPackage = shared: name: {
    build =
      { self, scope, ... }:
      {
        held = shared;
        cm = scope.mkResource {
          apiVersion = "v1";
          kind = "ConfigMap";
          inherit name;
          data.k = "v";
        };
        root = self.cm;
      };
  };

  # A workload naming a ServiceAccount kix does not own, the sanctioned way.
  externalSaPackage = {
    build =
      { self, scope, ... }:
      {
        web = scope.mkDeployment {
          name = "ext";
          spec = {
            selector.matchLabels.app = "ext";
            template.spec = {
              serviceAccountName = k8s.markers.mkUntrackedRef "cluster-provided-sa";
              containers = [
                {
                  name = "c";
                  image = "img:1";
                }
              ];
            };
          };
        };
        root = self.web;
      };
  };

  # Provenance intact, name wrong: constructors accept it, the check must not.
  suffixedSaPackage = {
    build =
      { self, scope, ... }:
      {
        sa = scope.mkResource {
          apiVersion = "v1";
          kind = "ServiceAccount";
          name = "real";
        };
        web = scope.mkDeployment {
          name = "sfx";
          spec = {
            selector.matchLabels.app = "sfx";
            template.spec = {
              serviceAccountName = self.sa.out.name + "-typo";
              containers = [
                {
                  name = "c";
                  image = "img:1";
                }
              ];
            };
          };
        };
        root = self.web;
      };
  };

  brokenServicePackage = {
    build =
      { self, scope, ... }:
      {
        cm = scope.mkResource {
          apiVersion = "v1";
          kind = "ConfigMap";
          name = "anchor";
          data.k = "v";
        };
        svc = scope.mkResource {
          apiVersion = "v1";
          kind = "Service";
          name = "dangling";
          requires = [ self.cm ];
          # Hand-typed selector that matches no pod in the build.
          spec.selector.app = "nothing-has-this-label";
          spec.ports = [ { port = 80; } ];
        };
        root = self.svc;
      };
  };
in
{
  v00-consistent-set-is-clean = clean (base "a");

  v01-missing-serviceaccount =
    onlyFailure "serviceAccountExists" "sets serviceAccountName 'sa-typo'"
      (base "a" ++ [ (deployment "a" "api" { spec.template.spec.serviceAccountName = "sa-typo"; }) ]);

  v02-rolebinding-to-missing-role = onlyFailure "roleRefExists" "references Role 'nope'" (
    base "a"
    ++ [
      (res "RoleBinding" "a" "rb" {
        apiVersion = "rbac.authorization.k8s.io/v1";
        roleRef = {
          kind = "Role";
          name = "nope";
        };
      })
    ]
  );

  v02b-system-role-is-external = clean (
    base "a"
    ++ [
      (res "ClusterRoleBinding" null "crb" {
        apiVersion = "rbac.authorization.k8s.io/v1";
        roleRef = {
          kind = "ClusterRole";
          name = "system:auth-delegator";
        };
      })
    ]
  );

  v03-configmap-volume-missing =
    onlyFailure "configMapVolumeExists" "mounts ConfigMap 'cfg-typo', which no resource in namespace"
      (
        base "a"
        ++ [
          (deployment "a" "api" {
            spec.template.spec.volumes = [
              {
                name = "cfg";
                configMap.name = "cfg-typo";
              }
            ];
          })
        ]
      );

  # A namespaced lookup must not be satisfied by a cluster-scoped object of
  # the same kind and name. ConfigMap is namespaced in
  # Kubernetes; the cluster-scoped one here is synthetic, which is the point:
  # the checker must not guess. Check 18 also refuses the synthetic object.
  v03b-cluster-scoped-namesake-does-not-satisfy-namespaced-lookup =
    failuresInclude
      [ "configMapVolumeExists" "namespaceSet" ]
      [
        "mounts ConfigMap 'shared', which no resource in namespace"
        "ConfigMap shared (v1) is a namespaced kind"
      ]
      (
        base "a"
        ++ [
          (res "ConfigMap" null "shared" { data.k = "v"; })
          (deployment "a" "api" {
            spec.template.spec.volumes = [
              {
                name = "cfg";
                configMap.name = "shared";
              }
            ];
          })
        ]
      );

  v04-service-selector-matches-nothing =
    onlyFailure "serviceSelectsPods" "matches no workload pod template"
      (base "a" ++ [ (service "a" "lost" { app = "nope"; } { }) ]);

  # Regression: CronJob pods were invisible to checks 4, 12 and 13.
  v04b-service-may-select-cronjob-pods = clean (
    base "a"
    ++ [
      (cronJob "a" "nightly")
      (service "a" "nightly" { app = "nightly"; } {
        spec.ports = [
          {
            port = 9000;
            targetPort = "metrics";
          }
        ];
      })
    ]
  );

  # A Service over operator-created pods declares the CR; the CR is present.
  v04c-operand-of-declared-cr-present = clean (
    base "a"
    ++ promCr "Prometheus" "prometheuses" "a" "prom"
    ++ [
      (service "a" "prom-thanos" { operated = "yes"; } {
        metadata.annotations.${kixKeys.operandOf} = "monitoring.coreos.com/Prometheus/prom";
        spec.ports = [ { port = 10901; } ];
      })
    ]
  );

  # The declaration is namespaced: the CR must be in the Service's namespace.
  v04d-operand-of-is-namespaced =
    onlyFailure "serviceSelectsPods"
      "sets ${kixKeys.operandOf}=monitoring.coreos.com/Prometheus/prom, but that resource is not in namespace"
      (
        base "a"
        ++ base "b"
        ++ promCr "Prometheus" "prometheuses" "a" "prom"
        ++ [
          (service "b" "prom-thanos" { operated = "yes"; } {
            metadata.annotations.${kixKeys.operandOf} = "monitoring.coreos.com/Prometheus/prom";
            spec.ports = [ { port = 10901; } ];
          })
        ]
      );

  # The four-part form names a resource in another namespace, for Services
  # as for every other kind that carries the annotation.
  p04i-operand-of-other-namespace = clean (
    base "a"
    ++ base "b"
    ++ promCr "Prometheus" "prometheuses" "a" "prom"
    ++ [
      (service "b" "prom-thanos" { operated = "yes"; } {
        metadata.annotations.${kixKeys.operandOf} = "monitoring.coreos.com/Prometheus/a/prom";
        spec.ports = [ { port = 10901; } ];
      })
    ]
  );

  # A four-part name is looked up in the namespace it gives, and the
  # failure names that namespace.
  v04j-operand-of-other-namespace-missing =
    onlyFailure "serviceSelectsPods"
      "sets ${kixKeys.operandOf}=monitoring.coreos.com/Prometheus/b/prom, but that resource is not in namespace 'b'"
      (
        base "a"
        ++ base "b"
        ++ promCr "Prometheus" "prometheuses" "a" "prom"
        ++ [
          (service "a" "prom-thanos" { operated = "yes"; } {
            metadata.annotations.${kixKeys.operandOf} = "monitoring.coreos.com/Prometheus/b/prom";
            spec.ports = [ { port = 10901; } ];
          })
        ]
      );

  # Keyed by group: a kind of the same name in another group does not count.
  v04e-operand-of-checks-the-group =
    onlyFailure "serviceSelectsPods" "sets ${kixKeys.operandOf}=other.example/Prometheus/prom"
      (
        base "a"
        ++ promCr "Prometheus" "prometheuses" "a" "prom"
        ++ [
          (service "a" "prom-thanos" { operated = "yes"; } {
            metadata.annotations.${kixKeys.operandOf} = "other.example/Prometheus/prom";
            spec.ports = [ { port = 10901; } ];
          })
        ]
      );

  # A declaration that is not group/Kind/name is reported as such.
  v04g-operand-of-malformed =
    onlyFailure "serviceSelectsPods" "which is not in the form <group>/<Kind>/<name>"
      (
        base "a"
        ++ [
          (service "a" "prom-thanos" { operated = "yes"; } {
            metadata.annotations.${kixKeys.operandOf} = "Prometheus/prom";
            spec.ports = [ { port = 10901; } ];
          })
        ]
      );

  # No declaration, no match: the plain message, and no kind is exempt by name.
  v04f-no-kind-is-exempt-by-name =
    onlyFailure "serviceSelectsPods" "matches no workload pod template"
      (
        base "a"
        ++ [
          (res "VMCluster" "a" "vm" (
            lib.recursiveUpdate { apiVersion = "operator.victoriametrics.com/v1beta1"; } (dependsOn [ vmCrd ])
          ))
          vmCrd
          (service "a" "vm-select" { "app.kubernetes.io/name" = "vmselect"; } {
            spec.ports = [ { port = 8481; } ];
          })
        ]
      );

  v05-hpa-target-missing = onlyFailure "autoscalerTargetExists" "targets Deployment 'ghost'" (
    base "a"
    ++ [
      (res "HorizontalPodAutoscaler" "a" "hpa" {
        apiVersion = "autoscaling/v2";
        spec.scaleTargetRef = {
          kind = "Deployment";
          name = "ghost";
        };
      })
    ]
  );

  v26-two-autoscalers-on-one-workload = onlyFailure "singleAutoscaler" "target the same workload" (
    base "a"
    ++ [
      (res "HorizontalPodAutoscaler" "a" "one" {
        apiVersion = "autoscaling/v2";
        spec.scaleTargetRef = {
          kind = "Deployment";
          name = "web";
        };
      })
      (res "HorizontalPodAutoscaler" "a" "two" {
        apiVersion = "autoscaling/v2";
        spec.scaleTargetRef = {
          kind = "Deployment";
          name = "web";
        };
      })
    ]
  );

  v06-statefulset-needs-headless-service =
    onlyFailure "statefulSetServiceExists" "does not match any headless Service"
      (
        base "a"
        ++ [
          (res "StatefulSet" "a" "db" {
            apiVersion = "apps/v1";
            spec = {
              serviceName = "web";
              selector.matchLabels = podLabels;
              template.metadata.labels = podLabels;
            };
          })
        ]
      );

  v07-duplicate-identity = onlyFailure "uniqueResources" "Duplicate resource: ConfigMap/a/same." (
    base "a"
    ++ [
      (res "ConfigMap" "a" "same" { data.k = "1"; })
      (res "ConfigMap" "a" "same" { data.k = "2"; })
    ]
  );

  # The duplicate-resource failure names each instance that builds the
  # object, and tells the user to remove one or rename the object.
  v07-duplicate-identity-names-instances =
    let
      ms = [
        (res "PriorityClass" null "high" { apiVersion = "scheduling.k8s.io/v1"; })
        (res "PriorityClass" null "high" { apiVersion = "scheduling.k8s.io/v1"; })
      ];
      fs = map validate.failureText (
        validate.crossResourceFailures {
          manifests = ms;
          identityHashes = map idOf ms;
          owners = [
            "a/high"
            "b/high"
          ];
        }
      );
    in
    (
      fs == [
        "Duplicate resource: PriorityClass/cluster-scoped/high. Built by instances: a/high, b/high.\nFix: Remove one of these instances, or configure them to use different names for this resource. Two resources of the same kind cannot share a name in the same namespace (or anywhere in the cluster for cluster-scoped resources)."
      ]
    )
    || throw "duplicate with owners: ${builtins.toJSON fs}";

  v08-managed-by-label = onlyFailure "hasManagedByLabel" "missing app.kubernetes.io/managed-by=kix" (
    base "a"
    ++ [
      {
        apiVersion = "v1";
        kind = "ConfigMap";
        metadata = {
          name = "bare";
          namespace = "a";
        };
      }
    ]
  );

  v09-selector-outside-template-labels =
    onlyFailure "selectorMatchesTemplate" "does not match pod template labels"
      (base "a" ++ [ (deployment "a" "api" { spec.selector.matchLabels.tier = "api"; }) ]);

  v10-ingress-backend-missing = onlyFailure "ingressBackendExists" "routes to Service 'nowhere'" (
    base "a"
    ++ [
      (res "Ingress" "a" "ing" {
        apiVersion = "networking.k8s.io/v1";
        spec.rules = [
          {
            http.paths = [
              {
                path = "/";
                backend.service.name = "nowhere";
              }
            ];
          }
        ];
      })
    ]
  );

  v11-namespace-missing = onlyFailure "namespaceExists" "Namespace 'b' is used by resources" (
    base "a" ++ [ (res "ConfigMap" "b" "stray" { }) ]
  );

  # Sentinel namespaces (`_`-prefixed) never get a Namespace object on purpose.
  v11b-sentinel-namespace-is-exempt = clean (
    base "a" ++ [ (res "ConfigMap" "_cluster" "probe" { }) ]
  );

  v12-networkpolicy-selects-nothing = onlyFailure "networkPolicySelectsPods" "podSelector" (
    base "a"
    ++ [
      (res "NetworkPolicy" "a" "np" {
        apiVersion = "networking.k8s.io/v1";
        spec.podSelector.matchLabels.app = "nope";
      })
    ]
  );

  # A policy a hook built selects pods by the selector of a Service, an
  # operator's operand pods, or a platform intent, which other checks cover,
  # so check 12 skips it. The manifest says a hook built it with
  # `kix.run/derived-by`. The same policy without the annotation is refused
  # with the id of the change record, whatever labels it carries
  # (v12-networkpolicy-selects-nothing).
  p12d-hook-built-networkpolicy-over-operator-pods =
    let
      policy =
        annotations:
        res "NetworkPolicy" "a" "np" {
          apiVersion = "networking.k8s.io/v1";
          metadata.annotations = annotations;
          spec.podSelector.matchLabels.app = "nope";
        };
      failuresOf =
        annotations:
        let
          ms = base "a" ++ [ (policy annotations) ];
        in
        map validate.failureText (
          validate.crossResourceFailures {
            manifests = ms;
            identityHashes = map idOf ms;
            owners = map (_: null) ms;
          }
        );
      derived = failuresOf { ${kixKeys.derivedBy} = "netpol"; };
      refused = failuresOf { };
    in
    (
      derived == [ ]
      && builtins.length refused == 1
      && lib.hasPrefix "[K7410] NetworkPolicy a/np" (builtins.head refused)
    )
    || throw "hook-built policy: ${builtins.toJSON derived}; package policy: ${builtins.toJSON refused}";

  # Check 12 reads a CiliumNetworkPolicy's `endpointSelector` as it reads a
  # NetworkPolicy's `podSelector`.
  v12f-ciliumnetworkpolicy-selects-nothing =
    onlyFailure "networkPolicySelectsPods" "matches no workload pod template"
      (
        base "a"
        ++ [
          cnpRef
          (cnp "np" {
            spec.endpointSelector.matchLabels.app = "nope";
          })
        ]
      );

  # Cilium accepts `k8s:` or `any:` in front of a pod label, and an empty
  # selector selects every pod.
  p12f-ciliumnetworkpolicy-selects-workload = clean (
    base "a"
    ++ [
      cnpRef
      (cnp "prefixed" {
        spec.endpointSelector.matchLabels."k8s:app" = "web";
      })
      (cnp "all" {
        spec.endpointSelector = { };
      })
      (cnp "several" {
        specs = [
          { endpointSelector.matchLabels.app = "web"; }
          { endpointSelector.matchLabels."any:app" = "web"; }
        ];
      })
    ]
  );

  # A label Cilium sets itself is on no pod template, so a selector that
  # names one is not checked.
  p12g-ciliumnetworkpolicy-cilium-own-label = clean (
    base "a"
    ++ [
      cnpRef
      (cnp "by-account" {
        spec.endpointSelector.matchLabels."io.cilium.k8s.policy.serviceaccount" = "runner";
      })
      (cnp "health" {
        spec.endpointSelector.matchLabels."reserved:health" = "";
      })
    ]
  );

  # A CiliumNetworkPolicy names the resource that creates its pods as a
  # NetworkPolicy does.
  p12h-ciliumnetworkpolicy-operand-of = clean (
    base "a"
    ++ [
      cnpRef
      (cnp "jobs" {
        metadata.annotations.${kixKeys.operandOf} = "apps/Deployment/web";
        spec.endpointSelector.matchLabels.app = "runner-job";
      })
    ]
  );

  # Earlier releases did not check a CiliumNetworkPolicy, so the failure
  # carries the change record's id.
  v12h-ciliumnetworkpolicy-operand-of-missing =
    onlyFailure "networkPolicySelectsPods" "[K7410] CiliumNetworkPolicy a/jobs sets"
      (
        base "a"
        ++ [
          cnpRef
          (cnp "jobs" {
            metadata.annotations.${kixKeys.operandOf} = "apps/Deployment/runner";
            spec.endpointSelector.matchLabels.app = "runner-job";
          })
        ]
      );

  # A network policy never stands for pods, so a policy that names itself
  # or another policy is checked like one with no annotation.
  v12m-ciliumnetworkpolicy-operand-of-itself =
    onlyFailure "networkPolicySelectsPods"
      "[K7410] CiliumNetworkPolicy a/typo sets ${kixKeys.operandOf}=cilium.io/CiliumNetworkPolicy/typo, but CiliumNetworkPolicy is a network policy and does not create pods"
      (
        base "a"
        ++ [
          cnpRef
          (cnp "typo" {
            metadata.annotations.${kixKeys.operandOf} = "cilium.io/CiliumNetworkPolicy/typo";
            spec.endpointSelector.matchLabels.app = "wbe";
          })
        ]
      );

  v12n-networkpolicy-operand-of-another-policy =
    onlyFailure "networkPolicySelectsPods"
      "but CiliumNetworkPolicy is a network policy and does not create pods"
      (
        base "a"
        ++ [
          cnpRef
          (cnp "other" { spec.endpointSelector.matchLabels = podLabels; })
          (res "NetworkPolicy" "a" "typo" {
            apiVersion = "networking.k8s.io/v1";
            metadata.annotations.${kixKeys.operandOf} = "cilium.io/CiliumNetworkPolicy/other";
            spec.podSelector.matchLabels.app = "wbe";
          })
        ]
      );

  # The refused kinds are fixed and compared by group and kind:
  # CiliumClusterwideNetworkPolicy is refused, and a custom kind named
  # CiliumNetworkPolicy in another group is not.
  v12o-operand-of-policy-kind-by-group =
    let
      policyNaming =
        decl:
        res "NetworkPolicy" "a" "typo" {
          apiVersion = "networking.k8s.io/v1";
          metadata.annotations.${kixKeys.operandOf} = decl;
          spec.podSelector.matchLabels.app = "wbe";
        };
      other = res "CiliumNetworkPolicy" "a" "x" { apiVersion = "example.io/v1"; };
      check12 = ms: builtins.filter (f: f.rule == "validation.networkPolicySelectsPods") (crossOf ms);
    in
    (
      onlyFailure "networkPolicySelectsPods" "but CiliumClusterwideNetworkPolicy is a network policy" (
        base "a" ++ [ (policyNaming "cilium.io/CiliumClusterwideNetworkPolicy/x") ]
      )
      &&
        check12 (
          base "a"
          ++ [
            other
            (policyNaming "example.io/CiliumNetworkPolicy/x")
          ]
        ) == [ ]
    )
    || throw "policy kinds by group";

  # A four-part name whose namespace is "cluster-scoped" or empty is
  # malformed. Validation files cluster-scoped resources under that word, so
  # it would otherwise reach any cluster-scoped resource.
  v12p-operand-of-cluster-scoped-namespace =
    let
      issuer = res "ClusterIssuer" null "le" { apiVersion = "cert-manager.io/v1"; };
      check12 =
        ms:
        map validate.failureText (
          builtins.filter (f: f.rule == "validation.networkPolicySelectsPods") (crossOf ms)
        );
      malformed =
        ms:
        builtins.length (check12 ms) == 1
        && lib.hasInfix "which is not in the form" (builtins.head (check12 ms));
      policyNaming =
        decl:
        res "NetworkPolicy" "a" "typo" {
          apiVersion = "networking.k8s.io/v1";
          metadata.annotations.${kixKeys.operandOf} = decl;
          spec.podSelector.matchLabels.app = "wbe";
        };
    in
    (
      malformed (
        base "a"
        ++ [
          issuer
          (policyNaming "cert-manager.io/ClusterIssuer/cluster-scoped/le")
        ]
      )
      && malformed (
        base "a"
        ++ [
          issuer
          (policyNaming "cert-manager.io/ClusterIssuer//le")
        ]
      )
    )
    || throw "cluster-scoped operand-of namespace";

  # An Ingress stands for the pods a controller runs for it, such as
  # cert-manager's HTTP-01 solver pods.
  p12i-networkpolicy-operand-of-ingress = clean (
    base "a"
    ++ [
      (res "Ingress" "a" "web" {
        apiVersion = "networking.k8s.io/v1";
        spec.rules = [
          {
            http.paths = [
              {
                path = "/";
                backend.service.name = "web";
              }
            ];
          }
        ];
      })
      (res "NetworkPolicy" "a" "solver" {
        apiVersion = "networking.k8s.io/v1";
        metadata.annotations.${kixKeys.operandOf} = "networking.k8s.io/Ingress/web";
        spec.podSelector.matchLabels."acme.cert-manager.io/http01-solver" = "true";
      })
    ]
  );

  # A NetworkPolicy over operator-created pods names the custom resource
  # with `kix.run/operand-of`, as a PodDisruptionBudget does (check 14).
  v12b-networkpolicy-operand-of-missing-cr =
    onlyFailure "networkPolicySelectsPods" "is not in namespace 'a' in this build"
      (
        base "a"
        ++ [
          (res "NetworkPolicy" "a" "am" {
            apiVersion = "networking.k8s.io/v1";
            metadata.annotations.${kixKeys.operandOf} = "monitoring.coreos.com/Alertmanager/am";
            spec.podSelector.matchLabels."app.kubernetes.io/name" = "alertmanager";
          })
        ]
      );

  v12c-networkpolicy-operand-of-malformed =
    onlyFailure "networkPolicySelectsPods" "which is not in the form <group>/<Kind>/<name>"
      (
        base "a"
        ++ [
          (res "NetworkPolicy" "a" "am" {
            apiVersion = "networking.k8s.io/v1";
            metadata.annotations.${kixKeys.operandOf} = "Alertmanager/am";
            spec.podSelector.matchLabels."app.kubernetes.io/name" = "alertmanager";
          })
        ]
      );

  p12b-networkpolicy-operand-of-declared-cr-present = clean (
    base "a"
    ++ promCr "Alertmanager" "alertmanagers" "a" "am"
    ++ [
      (res "NetworkPolicy" "a" "am" {
        apiVersion = "networking.k8s.io/v1";
        metadata.annotations.${kixKeys.operandOf} = "monitoring.coreos.com/Alertmanager/am";
        spec.podSelector.matchLabels."app.kubernetes.io/name" = "alertmanager";
      })
    ]
  );

  # A controller Deployment that starts Jobs at runtime is named the same
  # way. The pods it creates have no template in the build.
  p12e-networkpolicy-operand-of-deployment = clean (
    base "a"
    ++ [
      (res "NetworkPolicy" "a" "jobs" {
        apiVersion = "networking.k8s.io/v1";
        metadata.annotations.${kixKeys.operandOf} = "apps/Deployment/web";
        spec.podSelector.matchExpressions = [
          {
            key = "runner.example/job";
            operator = "Exists";
          }
        ];
      })
    ]
  );

  v12e-networkpolicy-operand-of-missing-deployment =
    onlyFailure "networkPolicySelectsPods"
      "sets ${kixKeys.operandOf}=apps/Deployment/runner, but that resource is not in namespace 'a'"
      (
        base "a"
        ++ [
          (res "NetworkPolicy" "a" "jobs" {
            apiVersion = "networking.k8s.io/v1";
            metadata.annotations.${kixKeys.operandOf} = "apps/Deployment/runner";
            spec.podSelector.matchLabels."runner.example/job" = "build";
          })
        ]
      );

  # Without the annotation, the failure tells the author about it.
  v12f-networkpolicy-runtime-pods-hint =
    onlyFailure "networkPolicySelectsPods"
      "If an operator or controller creates these pods at runtime, set the ${kixKeys.operandOf} annotation"
      (
        base "a"
        ++ [
          (res "NetworkPolicy" "a" "jobs" {
            apiVersion = "networking.k8s.io/v1";
            spec.podSelector.matchLabels."runner.example/job" = "build";
          })
        ]
      );

  # The target must be a workload or a custom resource. Naming another
  # resource in the build, such as a ConfigMap, a Service, or the policy
  # itself, would let a selector with a typo pass.
  v12g-networkpolicy-operand-of-configmap =
    onlyFailure "networkPolicySelectsPods"
      "[K9077] NetworkPolicy a/jobs sets ${kixKeys.operandOf}=/ConfigMap/cfg, but ConfigMap in the core API group is not a custom resource, a built-in workload, or an Ingress"
      (
        base "a"
        ++ [
          (res "ConfigMap" "a" "cfg" { data.k = "v"; })
          (res "NetworkPolicy" "a" "jobs" {
            apiVersion = "networking.k8s.io/v1";
            metadata.annotations.${kixKeys.operandOf} = "/ConfigMap/cfg";
            spec.podSelector.matchLabels."runner.example/job" = "build";
          })
        ]
      );

  v12h-networkpolicy-operand-of-service =
    onlyFailure "networkPolicySelectsPods"
      "sets ${kixKeys.operandOf}=/Service/web, but Service in the core API group"
      (
        base "a"
        ++ [
          (res "NetworkPolicy" "a" "jobs" {
            apiVersion = "networking.k8s.io/v1";
            metadata.annotations.${kixKeys.operandOf} = "/Service/web";
            spec.podSelector.matchLabels."runner.example/job" = "build";
          })
        ]
      );

  v12i-networkpolicy-operand-of-itself =
    onlyFailure "networkPolicySelectsPods"
      "sets ${kixKeys.operandOf}=networking.k8s.io/NetworkPolicy/jobs, but NetworkPolicy in API group 'networking.k8s.io'"
      (
        base "a"
        ++ [
          (res "NetworkPolicy" "a" "jobs" {
            apiVersion = "networking.k8s.io/v1";
            metadata.annotations.${kixKeys.operandOf} = "networking.k8s.io/NetworkPolicy/jobs";
            spec.podSelector.matchLabels."runner.example/job" = "build";
          })
        ]
      );

  # A workload kind counts only in its own API group.
  v12j-networkpolicy-operand-of-deployment-wrong-group =
    onlyFailure "networkPolicySelectsPods"
      "sets ${kixKeys.operandOf}=/Deployment/web, but Deployment in the core API group"
      (
        base "a"
        ++ [
          (res "NetworkPolicy" "a" "jobs" {
            apiVersion = "networking.k8s.io/v1";
            metadata.annotations.${kixKeys.operandOf} = "/Deployment/web";
            spec.podSelector.matchLabels."runner.example/job" = "build";
          })
        ]
      );

  # Checks 4 and 14 share the kind rule.
  v04h-service-operand-of-configmap =
    onlyFailure "serviceSelectsPods"
      "[K9077] Service a/jobs sets ${kixKeys.operandOf}=/ConfigMap/cfg, but ConfigMap"
      (
        base "a"
        ++ [
          (res "ConfigMap" "a" "cfg" { data.k = "v"; })
          (service "a" "jobs" { "runner.example/job" = "build"; } {
            metadata.annotations.${kixKeys.operandOf} = "/ConfigMap/cfg";
            spec.ports = [
              {
                port = 80;
                targetPort = 8080;
              }
            ];
          })
        ]
      );

  v14e-pdb-operand-of-configmap =
    onlyFailure "disruptionBudgetSelectsPods"
      "[K9077] PodDisruptionBudget a/jobs sets ${kixKeys.operandOf}=/ConfigMap/cfg, but ConfigMap"
      (
        base "a"
        ++ [
          (res "ConfigMap" "a" "cfg" { data.k = "v"; })
          (pdb "a" "jobs" { "runner.example/job" = "build"; } {
            metadata.annotations.${kixKeys.operandOf} = "/ConfigMap/cfg";
          })
        ]
      );

  p14e-pdb-operand-of-deployment = clean (
    base "a"
    ++ [
      (pdb "a" "jobs" { "runner.example/job" = "build"; } {
        metadata.annotations.${kixKeys.operandOf} = "apps/Deployment/web";
      })
    ]
  );

  v14f-pdb-runtime-pods-hint =
    onlyFailure "disruptionBudgetSelectsPods"
      "If an operator or controller creates these pods at runtime, set the ${kixKeys.operandOf} annotation"
      (
        base "a"
        ++ [
          (pdb "a" "jobs" { "runner.example/job" = "build"; } { })
        ]
      );

  v13-named-targetport-missing = onlyFailure "servicePortNameExists" "targetPort 'grpc'" (
    base "a"
    ++ [
      (service "a" "web-grpc" podLabels {
        spec.ports = [
          {
            port = 9;
            targetPort = "grpc";
          }
        ];
      })
    ]
  );

  # A selector reaches pods in its own namespace only.
  v04h-service-cannot-select-pods-in-another-namespace =
    onlyFailure "serviceSelectsPods" "matches no workload pod template"
      (
        base "a"
        ++ [
          (namespace "b")
          (service "b" "web-b" podLabels { })
        ]
      );

  v12b-networkpolicy-cannot-select-pods-in-another-namespace =
    onlyFailure "networkPolicySelectsPods" "podSelector"
      (
        base "a"
        ++ [
          (namespace "b")
          (res "NetworkPolicy" "b" "np" {
            apiVersion = "networking.k8s.io/v1";
            spec.podSelector.matchLabels = podLabels;
          })
        ]
      );

  # --- 14. PodDisruptionBudget selectors ---

  v14c-pdb-cannot-select-pods-in-another-namespace =
    onlyFailure "disruptionBudgetSelectsPods" "PodDisruptionBudget b/pdb selector"
      (
        base "a"
        ++ [
          (namespace "b")
          (pdb "b" "pdb" podLabels { })
        ]
      );

  v14-pdb-selects-nothing =
    onlyFailure "disruptionBudgetSelectsPods" "PodDisruptionBudget a/lost selector"
      (base "a" ++ [ (pdb "a" "lost" { app = "nope"; } { }) ]);

  v14b-pdb-operand-of-missing-cr =
    onlyFailure "disruptionBudgetSelectsPods"
      "sets ${kixKeys.operandOf}=monitoring.coreos.com/Alertmanager/am, but that resource is not in namespace 'a'"
      (
        base "a"
        ++ [
          (pdb "a" "am" { "app.kubernetes.io/name" = "alertmanager"; } {
            metadata.annotations.${kixKeys.operandOf} = "monitoring.coreos.com/Alertmanager/am";
          })
        ]
      );

  p14-pdb-selects-pod-template = clean (base "a" ++ [ (pdb "a" "web" podLabels { }) ]);

  # A matchExpressions-only selector is resolved like any other.
  p14b-pdb-matchexpressions-selects-pod-template = clean (
    base "a"
    ++ [
      (pdb "a" "expr" { } {
        spec.selector = {
          matchExpressions = [
            {
              key = "app";
              operator = "In";
              values = [ "web" ];
            }
          ];
        };
      })
    ]
  );

  v14d-pdb-matchexpressions-selects-nothing =
    onlyFailure "disruptionBudgetSelectsPods" "PodDisruptionBudget a/expr selector"
      (
        base "a"
        ++ [
          (pdb "a" "expr" { } {
            spec.selector = {
              matchExpressions = [
                {
                  key = "app";
                  operator = "NotIn";
                  values = [ "web" ];
                }
              ];
            };
          })
        ]
      );

  v25-selector-operator-is-not-valid =
    onlyFailure "validLabelSelector"
      "PodDisruptionBudget a/bad has an invalid label selector in spec.selector, so Kix stopped the build: the matchExpressions entry for key 'app' sets operator 'Equals'"
      (
        base "a"
        ++ [
          (pdb "a" "bad" { } {
            spec.selector.matchExpressions = [
              {
                key = "app";
                operator = "Equals";
                values = [ "web" ];
              }
            ];
          })
        ]
      );

  # --- 27. Every pod volume has a source ---

  # A source whose members are all null collapses when the manifest
  # renders, so the volume is left with no source. A literal `{ }` stays.
  v27-volume-whose-source-collapses-is-refused =
    onlyFailure "volumeHasSource"
      "Deployment a/web has volume 'b' with no source. The Kubernetes API server rejects volumes without a source, so Kix stopped the build."
      [
        (namespace "a")
        (deployment "a" "web" {
          spec.template.spec.volumes = [
            {
              name = "b";
              emptyDir.medium = null;
            }
            {
              name = "g";
              emptyDir = { };
            }
          ];
        })
        (service "a" "web" podLabels { })
      ];

  # A CronJob keeps its pod spec under the job template.
  v27-cronjob-volume-with-no-source-is-refused =
    onlyFailure "volumeHasSource" "CronJob a/nightly has volume 'empty' with no source"
      (
        base "a"
        ++ [
          (lib.recursiveUpdate (cronJob "a" "nightly") {
            spec.jobTemplate.spec.template.spec.volumes = [ { name = "empty"; } ];
          })
        ]
      );

  v12c-networkpolicy-matchexpressions-selects-nothing =
    onlyFailure "networkPolicySelectsPods" "NetworkPolicy a/np podSelector"
      (
        base "a"
        ++ [
          (res "NetworkPolicy" "a" "np" {
            apiVersion = "networking.k8s.io/v1";
            spec.podSelector.matchExpressions = [
              {
                key = "app";
                operator = "DoesNotExist";
              }
            ];
          })
        ]
      );

  v09b-selector-expression-outside-template-labels =
    onlyFailure "selectorMatchesTemplate" "does not match pod template labels"
      (
        base "a"
        ++ [
          (deployment "a" "api" {
            spec.selector.matchExpressions = [
              {
                key = "tier";
                operator = "Exists";
              }
            ];
          })
        ]
      );

  p14c-pdb-over-ref-pods = clean (
    base "a"
    ++ [
      (serviceRef "a" "vmselect-vm" { "app.kubernetes.io/name" = "vmselect"; })
      (pdb "a" "vmselect" { "app.kubernetes.io/name" = "vmselect"; } { })
    ]
  );

  p14d-pdb-operand-of-declared-cr-present = clean (
    base "a"
    ++ promCr "Alertmanager" "alertmanagers" "a" "am"
    ++ [
      (pdb "a" "am" { "app.kubernetes.io/name" = "alertmanager"; } {
        metadata.annotations.${kixKeys.operandOf} = "monitoring.coreos.com/Alertmanager/am";
      })
    ]
  );

  # --- the reference resolves: one passing case per lookup ---
  # Without these a broken `hasResource` would ship green: every failing
  # case above passes trivially when nothing ever resolves.

  p01-serviceaccount-present = clean (
    base "a"
    ++ [
      (res "ServiceAccount" "a" "api-sa" { })
      (deployment "a" "api" { spec.template.spec.serviceAccountName = "api-sa"; })
    ]
  );

  # The cluster-scoped bucket still serves kinds that are cluster-scoped:
  # a RoleBinding may bind a ClusterRole.
  p02c-rolebinding-to-present-clusterrole = clean (
    base "a"
    ++ [
      (res "ClusterRole" null "reader" { apiVersion = "rbac.authorization.k8s.io/v1"; })
      (res "RoleBinding" "a" "rb" {
        apiVersion = "rbac.authorization.k8s.io/v1";
        roleRef = {
          kind = "ClusterRole";
          name = "reader";
        };
      })
    ]
  );

  p02-rolebinding-to-present-role = clean (
    base "a"
    ++ [
      (res "Role" "a" "reader" { apiVersion = "rbac.authorization.k8s.io/v1"; })
      (res "RoleBinding" "a" "rb" {
        apiVersion = "rbac.authorization.k8s.io/v1";
        roleRef = {
          kind = "Role";
          name = "reader";
        };
      })
    ]
  );

  p02b-builtin-cluster-roles-are-external = clean (
    base "a"
    ++
      map
        (
          name:
          res "ClusterRoleBinding" null "crb-${name}" {
            apiVersion = "rbac.authorization.k8s.io/v1";
            roleRef = {
              kind = "ClusterRole";
              inherit name;
            };
          }
        )
        [
          "admin"
          "edit"
          "view"
          "cluster-admin"
          "legacy-psp"
        ]
  );

  p03-configmap-volume-present = clean (
    base "a"
    ++ [
      (res "ConfigMap" "a" "cfg" { data.k = "v"; })
      (deployment "a" "api" {
        spec.template.spec.volumes = [
          {
            name = "cfg";
            configMap.name = "cfg";
          }
        ];
      })
    ]
  );

  p03b-secret-volumes-are-not-checked = clean (
    base "a"
    ++ [
      (deployment "a" "api" {
        spec.template.spec.volumes = [
          {
            name = "creds";
            secret.secretName = "provided-out-of-band";
          }
        ];
      })
    ]
  );

  p04-headless-service-has-no-selector = clean (
    base "a" ++ [ (service "a" "external" { } { spec.ports = [ { port = 443; } ]; }) ]
  );

  p04b-control-plane-scrape-target = clean (
    base "a"
    ++ [
      (service "a" "kube-dns-metrics" { "k8s-app" = "kube-dns"; } { spec.ports = [ { port = 9153; } ]; })
    ]
  );

  # A cluster-scoped CR (no namespace) cannot be the operand source of a namespaced Service.
  p04d-cluster-scoped-cr-does-not-exempt =
    onlyFailure "serviceSelectsPods"
      "sets ${kixKeys.operandOf}=monitoring.coreos.com/Prometheus/prom, but that resource is not in namespace"
      (
        base "a"
        # A ref that declares the kind cluster-scoped, so check 18 accepts
        # the CR without a namespace.
        ++ map (
          m:
          if m.kind == "PackageInstance" then
            lib.recursiveUpdate m { metadata.annotations.${kixKeys.crdScope} = "Cluster"; }
          else
            m
        ) (promCr "Prometheus" "prometheuses" null "prom")
        ++ [
          (service "a" "prom-operated" { operated = "yes"; } {
            metadata.annotations.${kixKeys.operandOf} = "monitoring.coreos.com/Prometheus/prom";
            spec.ports = [ { port = 9090; } ];
          })
        ]
      );

  p05-hpa-target-present = clean (
    base "a"
    ++ [
      (res "HorizontalPodAutoscaler" "a" "hpa" {
        apiVersion = "autoscaling/v2";
        spec.scaleTargetRef = {
          kind = "Deployment";
          name = "web";
        };
      })
    ]
  );

  p06-statefulset-with-headless-service = clean (
    base "a"
    ++ [
      (service "a" "db-headless" podLabels { spec.clusterIP = "None"; })
      (res "StatefulSet" "a" "db" {
        apiVersion = "apps/v1";
        spec = {
          serviceName = "db-headless";
          selector.matchLabels = podLabels;
          template.metadata.labels = podLabels;
        };
      })
    ]
  );

  p10-ingress-backends-present = clean (
    base "a"
    ++ [
      (res "Ingress" "a" "ing" {
        apiVersion = "networking.k8s.io/v1";
        spec = {
          defaultBackend.service.name = "web";
          rules = [
            {
              http.paths = [
                {
                  path = "/";
                  backend.service.name = "web";
                }
              ];
            }
          ];
        };
      })
    ]
  );

  p10b-ingress-default-backend-missing =
    onlyFailure "ingressBackendExists" "routes to Service 'gone'"
      (
        base "a"
        ++ [
          (res "Ingress" "a" "ing" {
            apiVersion = "networking.k8s.io/v1";
            spec.defaultBackend.service.name = "gone";
          })
        ]
      );

  p12-networkpolicy-selects-a-workload = clean (
    base "a"
    ++ [
      (res "NetworkPolicy" "a" "np" {
        apiVersion = "networking.k8s.io/v1";
        spec.podSelector.matchLabels = podLabels;
      })
      (res "NetworkPolicy" "a" "np-all" {
        apiVersion = "networking.k8s.io/v1";
        spec.podSelector = { };
      })
    ]
  );

  p13-numeric-targetport-is-not-checked = clean (
    base "a"
    ++ [
      (service "a" "web-num" podLabels {
        spec.ports = [
          {
            port = 80;
            targetPort = 8080;
          }
        ];
      })
    ]
  );

  # --- external references ---

  # A name declared external resolves whatever its kind.
  e01-external-names-resolve =
    let
      fs = failuresWith {
        manifests = base "a" ++ [
          (deployment "a" "api" { spec.template.spec.serviceAccountName = "provided"; })
        ];
        externalNames = {
          "a/provided" = true;
        };
      };
    in
    fs == [ ] || throw "external ServiceAccount still failed: ${builtins.toJSON fs}";

  # The set is keyed by namespace: marked in `b` does not excuse `a`.
  e01b-external-names-are-namespaced =
    let
      fs = failuresWith {
        manifests = base "a" ++ [
          (deployment "a" "api" { spec.template.spec.serviceAccountName = "provided"; })
        ];
        externalNames = {
          "b/provided" = true;
        };
      };
    in
    (builtins.length fs == 1 && lib.hasInfix "sets serviceAccountName 'provided'" (builtins.head fs))
    || throw "namespace key ignored: ${builtins.toJSON fs}";

  # A ServiceRef's declared pod selector is a witness for checks 4 and 12.
  e03-ref-pod-selector-is-a-witness = clean (
    base "a"
    ++ [
      (res "PackageInstance" "a" "service-ref-x-pg" {
        apiVersion = kixAnnotations.apiVersion;
        metadata.annotations = {
          ${kixKeys.mode} = "import";
          ${kixKeys.importKind} = "Service";
          ${kixKeys.importName} = "pg";
          ${kixKeys.serviceSelector} = builtins.toJSON {
            "app.kubernetes.io/name" = "postgres";
            cluster = "pg";
          };
          ${kixKeys.servicePorts} = builtins.toJSON [ { port = 5432; } ];
        };
      })
      (service "a" "pg-rw" { cluster = "pg"; } { spec.ports = [ { port = 5432; } ]; })
      (res "NetworkPolicy" "a" "np" {
        apiVersion = "networking.k8s.io/v1";
        spec.podSelector.matchLabels.cluster = "pg";
      })
    ]
  );

  e03b-ref-pod-selector-is-namespaced = onlyFailure "serviceSelectsPods" "Service b/pg-rw" (
    base "a"
    ++ base "b"
    ++ [
      (res "PackageInstance" "a" "service-ref-x-pg" {
        apiVersion = kixAnnotations.apiVersion;
        metadata.annotations = {
          ${kixKeys.mode} = "import";
          ${kixKeys.importKind} = "Service";
          ${kixKeys.importName} = "pg";
          ${kixKeys.serviceSelector} = builtins.toJSON { cluster = "pg"; };
        };
      })
      (service "b" "pg-rw" { cluster = "pg"; } { spec.ports = [ { port = 5432; } ]; })
    ]
  );

  # An import marker for a Service satisfies an Ingress backend.
  e02-import-marker-is-the-object = clean (
    base "a"
    ++ [
      (res "PackageInstance" "a" "service-ref-x-db" {
        apiVersion = kixAnnotations.apiVersion;
        metadata.annotations = {
          ${kixKeys.mode} = "import";
          ${kixKeys.importKind} = "Service";
          ${kixKeys.importApiVersion} = "v1";
          ${kixKeys.importName} = "db";
        };
      })
      (res "Ingress" "a" "ing" {
        apiVersion = "networking.k8s.io/v1";
        spec.defaultBackend.service.name = "db";
      })
    ]
  );

  # The marker is namespaced: a ref in another namespace does not count.
  e02b-import-marker-is-namespaced = onlyFailure "ingressBackendExists" "routes to Service 'db'" (
    base "a"
    ++ base "b"
    ++ [
      (res "PackageInstance" "b" "service-ref-x-db" {
        apiVersion = kixAnnotations.apiVersion;
        metadata.annotations = {
          ${kixKeys.mode} = "import";
          ${kixKeys.importKind} = "Service";
          ${kixKeys.importName} = "db";
        };
      })
      (res "Ingress" "a" "ing" {
        apiVersion = "networking.k8s.io/v1";
        spec.defaultBackend.service.name = "db";
      })
    ]
  );

  # --- 15. Job pods are not Service endpoints ---

  v15-job-pods-selected-by-service =
    onlyFailure "noServiceSelectsJob" "would route traffic to the Job pod"
      (base "a" ++ [ (job "a" "hook" podLabels) ]);

  # Distinct labels, or a Service in another namespace, are fine.
  v15b-job-pods-with-own-labels = clean (
    base "a"
    ++ base "b"
    ++ [
      (job "a" "hook" {
        app = "hook";
      })
      (job "b" "other" {
        app = "web";
        role = "other";
      })
    ]
    # A superset in another namespace: b's Service selects b's Job pod,
    # so that one is a failure; take it out of the clean set.
    |> builtins.filter (m: !(m.kind == "Job" && m.metadata.namespace == "b"))
  );

  # --- 16. kix.run/rerun is for Jobs ---

  v16-rerun-on-a-deployment-is-refused =
    onlyFailure "validRerunAnnotation" "the rerun rule applies to Jobs only"
      (
        base "a"
        ++ [
          (deployment "a" "worker" {
            metadata.annotations.${kixKeys.rerun} = "on-change";
            spec.selector.matchLabels.app = "worker";
            spec.template.metadata.labels.app = "worker";
          })
        ]
      );

  v16c-rerun-with-another-value-is-refused =
    onlyFailure "validRerunAnnotation" "the supported value"
      (
        base "a"
        ++ [
          (lib.recursiveUpdate (job "a" "probe" { app = "probe"; }) {
            metadata.annotations.${kixKeys.rerun} = "always";
          })
        ]
      );

  v16b-rerun-on-a-job-is-fine = clean (
    base "a"
    ++ [
      (lib.recursiveUpdate (job "a" "probe" { app = "probe"; }) {
        metadata.annotations.${kixKeys.rerun} = "on-change";
      })
    ]
  );

  # --- 17. priorityClassName references ---

  v17a-priority-class-missing = onlyFailure "priorityClassExists" "sets priorityClassName 'nope'" (
    base "a"
    ++ [
      (deployment "a" "prio" { spec.template.spec.priorityClassName = "nope"; })
    ]
  );

  v17b-priority-class-built-is-fine = clean (
    base "a"
    ++ [
      (deployment "a" "prio" { spec.template.spec.priorityClassName = "mine"; })
      (res "PriorityClass" null "mine" { apiVersion = "scheduling.k8s.io/v1"; })
    ]
  );

  # The classes Kubernetes ships with are never in a kix build.
  v17c-system-priority-class-is-builtin = clean (
    base "a"
    ++ [
      (deployment "a" "prio" {
        spec.template.spec.priorityClassName = "system-cluster-critical";
      })
    ]
  );

  v18a-namespaced-builtin-without-namespace =
    onlyFailure "namespaceSet"
      "ConfigMap shared (v1) is a namespaced kind but has no metadata.namespace"
      (base "a" ++ [ (res "ConfigMap" null "shared" { }) ]);

  # The group decides: a custom kind named like a built-in is not refused
  # unless its CRD in the build says Namespaced.
  v18b-same-name-in-another-group-is-fine = clean (
    base "a"
    ++ [
      (crdOf "Service" "services" "Cluster")
      (res "Service" null "edge" (
        lib.recursiveUpdate { apiVersion = "example.com/v1"; } (dependsOn [
          (crdOf "Service" "services" "Cluster")
        ])
      ))
    ]
  );

  v18c-namespaced-custom-kind-without-namespace =
    onlyFailure "namespaceSet" "Widget w (example.com/v1) is a namespaced kind"
      (
        base "a"
        ++ [
          (crd "Namespaced")
          (res "Widget" null "w" (
            lib.recursiveUpdate { apiVersion = "example.com/v1"; } (dependsOn [ (crd "Namespaced") ])
          ))
        ]
      );

  v18d-cluster-scoped-custom-kind-is-fine = clean (
    base "a"
    ++ [
      (crd "Cluster")
      (res "Widget" null "w" (
        lib.recursiveUpdate { apiVersion = "example.com/v1"; } (dependsOn [ (crd "Cluster") ])
      ))
    ]
  );

  # --- wiring into buildCluster ---

  # scope.mkClusterResource with a namespaced kind fails the cluster eval.
  v18e-cluster-resource-of-namespaced-kind-fails-the-build = evalFails (mkCluster [
    baseInstances
    { instances.infra.unns.package = clusterConfigMapPackage; }
  ]);

  # kix.untrackedRef on a ServiceAccount name builds.
  v23-untracked-ref-serviceaccount-builds =
    let
      ms = manifests (mkCluster [
        baseInstances
        { instances.infra.ext.package = externalSaPackage; }
      ]);
    in
    builtins.any (m: (m.metadata.name or "") == "ext") ms || throw "external-SA deployment missing";

  # Provenance without resolution is still a failure.
  v24-suffixed-name-with-context-fails = evalFails (mkCluster [
    baseInstances
    { instances.infra.sfx.package = suffixedSaPackage; }
  ]);

  # One entry per resource even when an instance names it twice.
  v20-raw-manifests-dedupe-by-store-path =
    let
      ms = manifests (mkCluster [
        baseInstances
        { instances.infra.twice.package = aliasedPackage; }
      ]);
      hits = builtins.filter (m: (m.kind or "") == "ConfigMap" && (m.metadata.name or "") == "twice") ms;
    in
    builtins.length hits == 1
    || throw "expected one ConfigMap/twice, got ${toString (builtins.length hits)}";

  # kix-packages.json lists a resource once under its instance, even when
  # the instance names it under two parts.
  v20-package-index-lists-an-alias-once =
    let
      index =
        (mkCluster [
          baseInstances
          { instances.infra.twice.package = aliasedPackage; }
        ]).packageIndexContent;
      repeated = lib.filterAttrs (
        _: paths: builtins.length paths != builtins.length (lib.unique paths)
      ) index.packages;
    in
    repeated == { }
    || throw "kix-packages.json repeats a path under ${toString (builtins.attrNames repeated)}";

  # kix-packages.json lists an import marker that a consumer holds through
  # the provider's `out` under the provider only, so the marker's owner does
  # not depend on store-path order.
  v20-package-index-lists-a-shared-marker-under-its-builder =
    let
      cluster = mkCluster [
        baseInstances
        {
          instances.infra.provider.package = markerProviderPackage;
          instances.infra.consumer.package = markerConsumerPackage;
        }
      ];
      packages = lib.mapAttrs (_: map plain) cluster.packageIndexContent.packages;
      provider = cluster.clusterInstances.infra.provider;
      consumer = cluster.clusterInstances.infra.consumer;
      providerPi = plain provider._packageInstance.outPath;
      consumerPi = plain consumer._packageInstance.outPath;
      marker = plain provider.out.secret.outPath;
      consumerCm = plain (consumer.raw or consumer).cm.outPath;
      listedUnder =
        path: builtins.attrNames (lib.filterAttrs (_: paths: builtins.elem path paths) packages);
      allPaths = builtins.concatLists (builtins.attrValues packages);
      repeated = builtins.filter (p: builtins.length (builtins.filter (q: q == p) allPaths) > 1) (
        lib.unique allPaths
      );
    in
    if repeated != [ ] then
      throw "kix-packages.json lists ${toString repeated} under more than one package"
    else if listedUnder marker != [ providerPi ] then
      throw "marker is listed under ${toString (listedUnder marker)}, expected the provider"
    else if !(builtins.elem consumerCm packages.${consumerPi}) then
      throw "the consumer lost its own ConfigMap"
    else
      true;

  # A resource with no `_build.builtBy` that two instances hold is listed under
  # the first holder by `<namespace>/<instance>`, so its owner does not
  # depend on store-path order either.
  v20-package-index-lists-an-unbuilt-shared-resource-once =
    let
      shared = k8s.mkResource {
        apiVersion = "v1";
        kind = "ConfigMap";
        name = "shared";
        namespace = "infra";
        labels."app.kubernetes.io/managed-by" = "kix";
        data.k = "v";
      };
      cluster = mkCluster [
        baseInstances
        {
          instances.infra.zeta.package = holderPackage shared "zeta";
          instances.infra.alpha.package = holderPackage shared "alpha";
        }
      ];
      packages = lib.mapAttrs (_: map plain) cluster.packageIndexContent.packages;
      listedUnder =
        path: builtins.attrNames (lib.filterAttrs (_: paths: builtins.elem path paths) packages);
      alphaPi = plain cluster.clusterInstances.infra.alpha._packageInstance.outPath;
    in
    listedUnder (plain shared.outPath) == [ alphaPi ]
    || throw "shared ConfigMap is listed under ${toString (listedUnder (plain shared.outPath))}, expected infra/alpha only";

  # A dangling Service selector fails the cluster eval, not just a flake check.
  v21-cross-resource-failure-fails-the-build = evalFails (mkCluster [
    baseInstances
    { instances.infra.dangling.package = brokenServicePackage; }
  ]);

  # --- 24. Jobs do not delete themselves ---

  v24-job-with-ttl-is-refused =
    onlyFailure "noJobTtl"
      "Job a/once sets ttlSecondsAfterFinished, so Kubernetes would delete it after it finishes and Kix would run it again on the next deploy. Remove ttlSecondsAfterFinished. Kix deletes the Job when a later build no longer contains it."
      (
        base "a"
        ++ [
          (lib.recursiveUpdate (job "a" "once" { app = "once"; }) {
            spec.ttlSecondsAfterFinished = 600;
          })
        ]
      );

  # Kubernetes, not Kix, creates a CronJob's Jobs, so their TTL is allowed.
  v24-cronjob-template-ttl-is-fine = clean (
    base "a"
    ++ [
      (lib.recursiveUpdate (cronJob "a" "nightly") {
        spec.jobTemplate.spec.ttlSecondsAfterFinished = 600;
      })
    ]
  );

  # An import stands in for a Job the environment runs. Its `mkJob` builds a
  # reference, not a manifest, so the build renders no Job and the check
  # never sees the TTL.
  v24-imported-job-with-ttl-is-fine =
    let
      external =
        { scope, ... }:
        {
          meta.version = "test";
          build =
            { self, scope, ... }:
            {
              job = scope.mkJob {
                name = "once";
                spec = {
                  ttlSecondsAfterFinished = 600;
                  template = {
                    metadata.labels.app = "once";
                    spec.containers = [
                      {
                        name = "run";
                        image = "img:1";
                      }
                    ];
                  };
                };
              };
              root = self.job;
            };
        };
      cluster = mkCluster [
        baseInstances
        { instances.infra.once.package = eval.mkImport { from = external; }; }
      ];
      rendered = manifests cluster;
    in
    builtins.deepSeq rendered (builtins.all (r: r.kind != "Job") rendered)
    || throw "an imported Job was rendered: ${builtins.toJSON (map (r: r.kind) rendered)}";

}
