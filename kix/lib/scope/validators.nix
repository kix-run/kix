# Check the fields of one object as a builder receives it: references across
# namespaces, selectors, ports, container resources, object names, and the
# capability gates (`checkLoadBalancer`, `requireMetricsApi`). A check either
# fails through the scope's `fail` or returns a list of warnings, which the
# builder adds to the resource's `_warnings`. Checks across objects live in
# `eval/validate.nix`.

{ lib }:

let
  # Coerce null to an empty list because Helm charts often render unset list
  # fields such as `volumes` or `env` as null.
  lst = v: if v == null then [ ] else v;

  _allowedFieldPaths = [
    "metadata.name"
    "metadata.namespace"
    "metadata.uid"
    "metadata.labels"
    "metadata.annotations"
    "spec.nodeName"
    "spec.serviceAccountName"
    "status.hostIP"
    "status.hostIPs"
    "status.podIP"
    "status.podIPs"
  ];

  _nameRule =
    kind:
    if kind == "Service" then
      {
        pattern = "[a-z]([-a-z0-9]*[a-z0-9])?";
        max = 63;
        desc = "a lowercase RFC 1035 label: start with a letter, then letters, digits or '-', ending alphanumeric";
      }
    else if kind == "CronJob" then
      {
        pattern = "[a-z0-9]([-a-z0-9.]*[a-z0-9])?";
        max = 52;
        desc = "a lowercase DNS-1123 subdomain: letters, digits, '-' or '.', starting and ending alphanumeric";
        maxReason = "the CronJob controller appends an 11-character suffix to the names of the Jobs it creates";
      }
    else if kind == "Namespace" then
      {
        pattern = "[a-z0-9]([-a-z0-9]*[a-z0-9])?";
        max = 63;
        desc = "a lowercase DNS-1123 label: letters, digits or '-', starting and ending alphanumeric";
      }
    else
      {
        pattern = "[a-z0-9]([-a-z0-9.]*[a-z0-9])?";
        max = 253;
        desc = "a lowercase DNS-1123 subdomain: letters, digits, '-' or '.', starting and ending alphanumeric";
      };

  quantity = import ../vocab/quantity.nix { inherit lib; };

  markers = import ../core/markers.nix { inherit lib; };
  podSpec = import ../core/pod-spec.nix { inherit lib; };

  # Return true when `spec.loadBalancerClass` was produced by
  # `kix.providedLoadBalancerClass`, indicating an in-cluster provider serves it.
  hasProviderClass = spec: markers.isProvidedLoadBalancerClass (spec.loadBalancerClass or null);
in
{
  mkValidators =
    {
      namespaceName,
      # The scope's `fail`, which names the instance and its package on every
      # error a validator raises.
      fail,
      capabilities,
      roleStatus ? (_: "unknown"),
      # Return the instance that provides a cluster role, or null.
      roleProvider ? (_: null),
    }:
    let
      # The class for which the cluster's load balancer provider creates load
      # balancers (`meta.loadBalancerClass`), or null when it names none.
      # Every LoadBalancer Service asks for it, also one of an instance that
      # the provider itself depends on, so it cannot come from the provider's
      # `out`. Reading `meta` does not evaluate the instance.
      servedClass =
        let
          provider = roleProvider "loadBalancer";
        in
        if provider == null then null else provider.meta.loadBalancerClass or null;

      # Validate a required cluster capability. Throw when the capability is
      # false, return a warning when it is null, and skip checks when
      # `capabilities` is empty in standalone test scopes. The checks below
      # that can warn return a list of warnings, which the builders attach to
      # the resource as `_warnings` (`scope/builders.nix`).
      checkCapability =
        {
          cap,
          message,
          fix ? null,
          clusterOption ? "cluster.capabilities.${cap}",
          # The error id the refusal carries, or null for none.
          id ? null,
        }:
        let
          value = capabilities.${cap} or null;
        in
        if capabilities == { } then
          [ ]
        else if value == false then
          fail {
            inherit
              message
              fix
              clusterOption
              id
              ;
          }
        else if value == null then
          [
            {
              rule = "library.requiredCapabilityUnset";
              inherit clusterOption;
              message = "This instance requires cluster.capabilities.${cap} = true, which is not set in the cluster definition. Kix built the instance without checking whether the cluster supports this capability.";
              fix = "Set `cluster.capabilities.${cap} = true;` in the cluster definition if the cluster supports it, or `false;` if it does not.";
            }
          ]
        else
          [ ];

      # Check that the cluster provides `metrics.k8s.io` for `subject`. Fail
      # when the metricsApi role is absent, and return a list holding a
      # warning when it is unset. `id` is the error id the refusal carries, or
      # null for none.
      metricsApiProblems =
        { subject, id }:
        let
          status = roleStatus "metricsApi";
          desc = "${subject} requires the Kubernetes Metrics API (metrics.k8s.io), and";
        in
        if capabilities == { } then
          [ ]
        else if status == "absent" then
          fail {
            inherit id;
            message =
              desc
              + " nothing in this cluster provides it (cluster.roles.metricsApi.binding = \"absent\" and no metrics-server instance is declared).";
            fix =
              "Add a metrics-server instance to your cluster definition:"
              + "\n  instances.kube-system.metrics-server.package = packages.experimental.metrics-server;"
              + "\nIf your cluster environment already runs metrics-server, set `cluster.roles.metricsApi.binding = \"exclusive\";` in your cluster definition instead.";
          }
        else if status == "unknown" then
          [
            {
              rule = "library.metricsApiUnverified";
              clusterOption = "cluster.roles.metricsApi.binding";
              message = "${subject} requires the Kubernetes Metrics API (metrics.k8s.io), and cluster.roles.metricsApi.binding is not set. Kix built the instance without checking whether anything in the cluster serves metrics.k8s.io.";
              fix = "Add a `metrics-server` instance to the cluster definition, or set `cluster.roles.metricsApi.binding = \"exclusive\";` if the cluster already runs `metrics-server` outside Kix (or `\"absent\";` if it does not).";
            }
          ]
        else
          [ ];

      # Return the result of `metricsApiProblems` for `subject`, with no error
      # id on the refusal.
      metricsApiWarnings =
        subject:
        metricsApiProblems {
          inherit subject;
          id = null;
        };

      # A package returns the result from its top-level `warnings`.
      requireMetricsApi = metricsApiWarnings;

      _checkDuplicateNames =
        { includeEnv }:
        templateSpec:
        let
          containers = lst (templateSpec.containers or [ ]);
          initContainers = lst (templateSpec.initContainers or [ ]);
          allContainers = containers ++ initContainers;
          volumes = lst (templateSpec.volumes or [ ]);

          dups =
            names:
            let
              sorted = lib.sort (a: b: a < b) names;
              go =
                seen: rest:
                if rest == [ ] then
                  seen
                else
                  let
                    x = builtins.head rest;
                    xs = builtins.tail rest;
                  in
                  if xs != [ ] && x == (builtins.head xs) then go (seen ++ [ x ]) (builtins.tail xs) else go seen xs;
            in
            lib.unique (go [ ] sorted);

          containerNameDups = dups (map (c: c.name) allContainers);
          volumeNameDups = dups (map (v: v.name) volumes);

          envDups = builtins.concatMap (
            c:
            let
              envNames = map (e: e.name) (lst (c.env or [ ]));
              d = dups envNames;
            in
            if d == [ ] then
              [ ]
            else
              [
                (fail {
                  message = "Container '${c.name}' has duplicate env var name(s): [${builtins.concatStringsSep ", " d}].";
                })
              ]
          ) allContainers;

          portDups = builtins.concatMap (
            c:
            let
              portNames = map (p: p.name) (builtins.filter (p: p ? name) (lst (c.ports or [ ])));
              d = dups portNames;
            in
            if d == [ ] then
              [ ]
            else
              [
                (fail {
                  message = "Container '${c.name}' has duplicate named port(s): [${builtins.concatStringsSep ", " d}].";
                })
              ]
          ) allContainers;

          containerNameCheck =
            if containerNameDups != [ ] then
              fail {
                message = "Pod has duplicate container name(s): [${builtins.concatStringsSep ", " containerNameDups}].";
                fix = "Container names must be unique within a pod.";
              }
            else
              null;

          volumeNameCheck =
            if volumeNameDups != [ ] then
              fail {
                message = "Pod has duplicate volume name(s): [${builtins.concatStringsSep ", " volumeNameDups}].";
                fix = "Volume names must be unique within a pod. A common cause is multiple mounts auto-derived from resources with the same name.";
              }
            else
              null;

          allChecks = [
            containerNameCheck
            volumeNameCheck
          ]
          ++ (if includeEnv then envDups else [ ])
          ++ portDups;
        in
        builtins.foldl' (acc: check: builtins.seq check acc) null allChecks;
    in
    {
      inherit requireMetricsApi;

      # Validate `metadata.name` against Kubernetes apimachinery naming rules,
      # since the OpenAPI schema does not constrain `metadata.name`. RBAC kinds
      # are exempt because the API server only forbids path separators in their
      # names. `id` is the change record id the refusal prints, or null.
      checkResourceName =
        {
          id ? null,
        }:
        args:
        let
          withId = e: e // lib.optionalAttrs (id != null) { inherit id; };
          kind = args.kind or "";
          name = builtins.unsafeDiscardStringContext (toString (args.name or ""));
          exempt = builtins.elem kind [
            "Role"
            "RoleBinding"
            "ClusterRole"
            "ClusterRoleBinding"
          ];
          rule = _nameRule kind;
          tooLong = builtins.stringLength name > rule.max;
          malformed = builtins.match rule.pattern name == null;
          hint =
            if builtins.match ".*[A-Z].*" name != null then
              " Kubernetes names must be lowercase. Package resources usually derive their names from `scope.instanceName`, so rename the instance in the cluster definition."
            else
              "";
        in
        if kind == "" || name == "" || exempt then
          null
        else if tooLong then
          fail (withId {
            message = "${kind} name '${name}' is ${toString (builtins.stringLength name)} characters; Kubernetes allows at most ${toString rule.max} for this kind${
              lib.optionalString (rule ? maxReason) ", because ${rule.maxReason}"
            }.";
          })
        else if malformed then
          fail (withId {
            message = "${kind} name '${name}' is not valid. It must be ${rule.desc}.${hint}";
          })
        else
          null;

      # Check that the cluster provides a load balancer for `type = LoadBalancer`
      # Services unless an in-cluster provider serves `spec.loadBalancerClass`.
      checkLoadBalancer =
        args:
        let
          specType = args.spec.type or (args.extra.spec.type or null);
          status = roleStatus "loadBalancer";
          class = args.spec.loadBalancerClass or (args.extra.spec.loadBalancerClass or null);
          serviceDesc = "Service '${args.name or "unknown"}' sets type = \"LoadBalancer\", and";
        in
        if
          (args.kind or "") == "Service"
          && specType == "LoadBalancer"
          && capabilities != { }
          && !(hasProviderClass (args.spec or { }) || hasProviderClass (args.extra.spec or { }))
        then
          if status == "absent" then
            fail {
              message =
                serviceDesc
                + " this cluster has no load balancer configured (cluster.roles.loadBalancer.binding = \"absent\").";
              fix =
                "If your cluster environment provides a load balancer (such as a cloud controller or MetalLB), add this line to your cluster definition:"
                + "\n  cluster.roles.loadBalancer.binding = \"shadowable\";"
                + "\nIf this cluster has no load balancer, change the Service to `type = \"ClusterIP\";` (or `\"NodePort\"`).";
            }
          else if status == "unknown" then
            [
              {
                object = {
                  kind = "Service";
                  name = builtins.unsafeDiscardStringContext (args.name or "unknown");
                };
                rule = "library.loadBalancerUnverified";
                clusterOption = "cluster.roles.loadBalancer.binding";
                message = "Service '${args.name or "unknown"}' sets type = \"LoadBalancer\", and cluster.roles.loadBalancer.binding is not set. Kix built the Service without checking whether the cluster provides a load balancer.";
                fix = "Set `cluster.roles.loadBalancer.binding = \"shadowable\";` in the cluster definition if the cluster provides a load balancer (such as a cloud controller or MetalLB), or `\"absent\";` if it does not.";
              }
            ]
          else if class == null && servedClass != null then
            let
              provider = roleProvider "loadBalancer";
            in
            [
              {
                object = {
                  kind = "Service";
                  name = builtins.unsafeDiscardStringContext (args.name or "unknown");
                };
                rule = "library.loadBalancerClassMissing";
                message = "Service '${args.name or "unknown"}' sets type = \"LoadBalancer\" without `spec.loadBalancerClass`. ${provider.ns}/${provider.inst} creates load balancers for class \"${servedClass}\", so another controller of this cluster may create this one.";
                fix = "Set `spec.loadBalancerClass = \"${servedClass}\";` on the Service. Kubernetes accepts the class only when it creates the Service, so delete an existing Service first, which also removes its load balancer.";
              }
            ]
          else
            [ ]
        else
          [ ];

      # Return the load balancer provider when `args` is a LoadBalancer
      # Service of the class it serves, or null.
      loadBalancerClassProvider =
        args:
        let
          spec = args.spec or (args.extra.spec or { });
          class = spec.loadBalancerClass or null;
        in
        if
          (args.kind or "") == "Service"
          && (spec.type or null) == "LoadBalancer"
          && class != null
          && !(hasProviderClass spec)
          && servedClass != null
          && builtins.unsafeDiscardStringContext class == servedClass
        then
          roleProvider "loadBalancer"
        else
          null;

      # Check that `metrics.k8s.io` is available when a HorizontalPodAutoscaler
      # uses CPU defaults or `Resource`/`ContainerResource` metrics, or when a
      # KEDA ScaledObject has a `cpu` or `memory` trigger. KEDA turns those
      # triggers into resource metrics of the HPA it creates.
      checkHorizontalPodAutoscaler =
        args:
        let
          spec = args.spec or (args.extra.spec or { });
          metrics = spec.metrics or [ ];
          triggers = spec.triggers or [ ];
          isScaledObject =
            (args.kind or "") == "ScaledObject" && lib.hasPrefix "keda.sh/" (args.apiVersion or "");
          readsResourceTriggers = builtins.any (
            t:
            builtins.elem (t.type or "") [
              "cpu"
              "memory"
            ]
          ) (if triggers == null then [ ] else triggers);
          readsResourceMetrics =
            (args.apiVersion or "") == "autoscaling/v1"
            || metrics == [ ]
            || metrics == null
            || builtins.any (
              m:
              builtins.elem (m.type or "") [
                "Resource"
                "ContainerResource"
              ]
            ) metrics;
        in
        if (args.kind or "") == "HorizontalPodAutoscaler" && readsResourceMetrics then
          metricsApiWarnings "HorizontalPodAutoscaler '${args.name or "unknown"}'"
        else if isScaledObject && readsResourceTriggers then
          metricsApiProblems {
            subject = "ScaledObject '${args.name or "unknown"}' with a cpu or memory trigger";
            id = "K4238";
          }
        else
          [ ];

      # Check pod settings that `cluster.capabilities.privilegedContainers`
      # covers. The capability stands for several platform rules, so the
      # refusal names the rule this pod breaks.
      checkPrivileged =
        templateSpec:
        let
          containers = lst (templateSpec.containers or [ ]);
          initContainers = lst (templateSpec.initContainers or [ ]);
          allContainers = containers ++ initContainers;
          privileged = builtins.filter (c: (c.securityContext.privileged or false) == true) allContainers;
          hostNamespaces = builtins.filter (f: templateSpec.${f} or false) [
            "hostNetwork"
            "hostPID"
            "hostIPC"
          ];
          volumes = lst (templateSpec.volumes or [ ]);
          hostPathVols = builtins.filter (v: v ? hostPath) volumes;
          broken =
            if hostNamespaces != [ ] then
              {
                what = "set ${builtins.head hostNamespaces} = true";
                rule = "pods to share a host namespace";
                fix = "Remove ${builtins.head hostNamespaces} from the pod spec";
              }
            else if hostPathVols != [ ] then
              let
                v = builtins.head hostPathVols;
              in
              {
                what = "mount hostPath volume '${v.name or "?"}' (${v.hostPath.path or "?"}) from the node";
                rule = "hostPath volumes";
                fix = "Replace the hostPath volume with another volume type (such as emptyDir or persistentVolumeClaim)";
              }
            else
              {
                what = "run container '${
                  (builtins.head privileged).name or "?"
                }' with securityContext.privileged = true";
                rule = "privileged containers";
                fix = "Remove securityContext.privileged (or replace it with specific Linux capabilities in securityContext.capabilities.add)";
              };
        in
        if privileged != [ ] || hostNamespaces != [ ] || hostPathVols != [ ] then
          checkCapability (
            {
              cap = "privilegedContainers";
              message = "Pods in this workload ${broken.what}. This cluster does not allow ${broken.rule} (cluster.capabilities.privilegedContainers = false).";
              fix = "${broken.fix}, or deploy this workload to a cluster that allows host access and privileged containers. If your cluster does allow them, set cluster.capabilities.privilegedContainers = true in the cluster definition.";
            }
            # A refusal caused by hostIPC alone carries its own error id.
            // lib.optionalAttrs (hostNamespaces == [ "hostIPC" ] && privileged == [ ] && hostPathVols == [ ]) {
              id = "K2061";
            }
          )
        else
          [ ];

      checkDaemonSet =
        kind:
        if kind == "DaemonSet" then
          checkCapability {
            cap = "daemonSets";
            message = "DaemonSet cannot be deployed: cluster.capabilities.daemonSets is false.";
            fix = "Remove this DaemonSet or use a cluster that supports it.";
          }
        else
          [ ];

      # Check that a pod using a built-in critical PriorityClass runs in a
      # namespace where the platform admits that class. The API server
      # accepts the workload but refuses each of its pods, so the deploy would
      # wait until it timed out.
      checkCriticalPriority =
        templateSpec:
        let
          allowed = capabilities.criticalPriorityNamespaces or null;
          class = templateSpec.priorityClassName or null;
          critical = builtins.elem class [
            "system-node-critical"
            "system-cluster-critical"
          ];
          where =
            if allowed == [ ] then
              "does not allow in any namespace"
            else
              "allows only in " + lib.concatMapStringsSep ", " (n: "\"${n}\"") allowed;
          firstFix =
            if allowed == [ ] then
              "Remove priorityClassName or use a custom PriorityClass."
            else
              "Move the instance to ${
                lib.concatMapStringsSep " or " (n: "\"${n}\"") allowed
              }, remove priorityClassName, or use a custom PriorityClass.";
        in
        if allowed == null || !critical || builtins.elem namespaceName allowed then
          [ ]
        else
          fail {
            id = "K7426";
            clusterOption = "cluster.capabilities.criticalPriorityNamespaces";
            message =
              "Pods in namespace \"${namespaceName}\" set priorityClassName \"${class}\", "
              + "which this cluster ${where} (cluster.capabilities.criticalPriorityNamespaces). "
              + "Kubernetes would reject every pod this workload creates.";
            fix =
              firstFix
              + "\nIf \"${namespaceName}\" has a ResourceQuota whose scopeSelector includes both \"system-node-critical\" and \"system-cluster-critical\", add \"${namespaceName}\" to cluster.capabilities.criticalPriorityNamespaces. Kix allows both classes in every listed namespace, so the quota must allow both too.";
          };

      # Check that multi-replica workloads with required anti-affinity or
      # `DoNotSchedule` spread constraints do not target a single-node cluster,
      # where extra replicas would remain Pending.
      checkSpreadFeasible =
        {
          kind,
          name,
          replicas,
          templateSpec,
        }:
        let
          hardAntiAffinity =
            lst (templateSpec.affinity.podAntiAffinity.requiredDuringSchedulingIgnoredDuringExecution or [ ])
            != [ ];
          hardSpread = builtins.any (c: (c.whenUnsatisfiable or "") == "DoNotSchedule") (
            lst (templateSpec.topologySpreadConstraints or [ ])
          );
          rule =
            if hardAntiAffinity then
              "required pod anti-affinity"
            else if hardSpread then
              "a DoNotSchedule topology spread constraint"
            else
              null;
          multiNode = capabilities.multiNode or null;
          message =
            "${kind} '${name}' requests ${toString replicas} replicas with ${toString rule}, "
            + "and cluster.capabilities.multiNode is ${if multiNode == null then "unknown" else "false"}. "
            + "This placement rule may prevent replicas from starting on a single node.";
          fix = "Use preferred anti-affinity or ScheduleAnyway, set replicas to 1, or set multiNode = true if the cluster has multiple nodes.";
        in
        if capabilities == { } || rule == null || !(builtins.isInt replicas) || replicas <= 1 then
          [ ]
        else if multiNode == false then
          fail {
            inherit message fix;
            clusterOption = "cluster.capabilities.multiNode";
          }
        else if multiNode == null then
          [
            {
              rule = "library.spreadMayNotSchedule";
              inherit message fix;
              object = {
                inherit kind;
                name = builtins.unsafeDiscardStringContext name;
              };
              clusterOption = "cluster.capabilities.multiNode";
            }
          ]
        else
          [ ];

      # Check that every object pod spec `templateSpec` names carries the
      # context of a Kix resource or reference, and lives in this
      # namespace. A plain string gives Kix nothing to deploy first or check.
      # Kubernetes resolves a pod's references in the pod's own namespace, so
      # only a Secret a controller copies into every namespace may come from
      # another. References in projected volumes refuse with `K1147`, the
      # change that added them to this check.
      checkNamespacedRefs =
        templateSpec:
        let
          mountHelper = {
            Secret = "kix.mount.secret";
            ConfigMap = "kix.mount.configMap";
            PersistentVolumeClaim = "kix.mount.pvc";
          };
          check =
            ref:
            let
              plainName = builtins.unsafeDiscardStringContext ref.name;
              idOf = lib.optionalAttrs (ref.source == "projected") { id = "K1147"; };
            in
            if builtins.getContext ref.name == { } then
              fail (
                idOf
                // (
                  if ref.kind == "ServiceAccount" then
                    {
                      message = "spec.template.spec.serviceAccountName uses a plain string (\"${plainName}\"), so Kix cannot deploy the ServiceAccount before this workload or check its namespace.";
                      fix =
                        "Pass the ServiceAccount resource as serviceAccount = self.<part>; in spec.template.spec (or set serviceAccountName = self.<part>.out.name;)."
                        + "\nIf \"${plainName}\" is created outside Kix, set serviceAccountName = kix.untrackedRef \"${plainName}\";.";
                    }
                  else
                    {
                      message = "The pod's ${ref.where} uses a plain string (\"${plainName}\") for the ${ref.kind} name, so Kix cannot deploy the ${ref.kind} before this workload or check that it exists.";
                      fix =
                        "Reference the ${ref.kind} resource's .out.name (or use ${mountHelper.${ref.kind}} / .out.keyRef)."
                        + "\nIf \"${plainName}\" is created outside Kix, wrap it in kix.untrackedRef \"${plainName}\".";
                    }
                )
              )
            else if ref.namespace != null && ref.namespace != namespaceName && !ref.reflected then
              fail (
                idOf
                // (
                  if ref.kind == "ServiceAccount" then
                    {
                      message = "spec.template.spec.serviceAccount references ServiceAccount \"${plainName}\" in namespace \"${ref.namespace}\", while this workload is in namespace \"${namespaceName}\". Kubernetes requires a pod's ServiceAccount to be in the same namespace.";
                      fix = "Define a ServiceAccount part in this package with `serviceAccount = scope.mkResource { apiVersion = \"v1\"; kind = \"ServiceAccount\"; ... };` and set `serviceAccount = self.serviceAccount;` in spec.template.spec.";
                    }
                  else
                    {
                      message = "The pod's ${ref.where} references ${ref.kind} \"${plainName}\" in namespace \"${ref.namespace}\", while this workload is in namespace \"${namespaceName}\". Kubernetes requires a pod's ${ref.kind} to be in the same namespace.";
                      fix =
                        "Create the ${ref.kind} in namespace \"${namespaceName}\" (or in a dependency instance in \"${namespaceName}\")."
                        + "\nIf this is a Secret replicated across namespaces by a controller such as Reflector, set reflect = true on its scope.mkSecretRef call.";
                    }
                )
              )
            else
              null;
        in
        builtins.foldl' (acc: ref: builtins.seq (check ref) acc) null (
          builtins.filter (ref: ref.subPath == null) (podSpec.references templateSpec)
        );

      # Check that the pod template labels carry every selector label with
      # the selector's value. The typed workload builders pass the labels
      # they render, which already include the selector's, so for them only a
      # differing value can fail. Chart workloads pass the chart's labels as
      # written, so a missing key can fail too.
      checkSelectorSubset =
        selector: templateLabels: kind:
        let
          missingKeys = lib.filter (k: !(templateLabels ? ${k})) (builtins.attrNames selector);
          mismatchedKeys = lib.filter (
            k: templateLabels ? ${k} && (toString templateLabels.${k}) != (toString selector.${k})
          ) (builtins.attrNames selector);
          fmt =
            labels:
            "{ ${builtins.concatStringsSep ", " (lib.mapAttrsToList (k: v: "${k}=${toString v}") labels)} }";
        in
        if missingKeys != [ ] then
          fail {
            message =
              "${kind} pod labels do not include all labels in spec.selector.matchLabels: "
              + "selector key(s) ${builtins.concatStringsSep ", " missingKeys} are missing from template labels. "
              + "selector=${fmt selector} templateLabels=${fmt templateLabels}.";
            fix = "Add the missing selector labels to spec.template.metadata.labels. Kubernetes requires every selector label to match the pod template.";
          }
        else if mismatchedKeys != [ ] then
          fail {
            message =
              "${kind} spec.selector.matchLabels value mismatch on key(s) "
              + "${builtins.concatStringsSep ", " mismatchedKeys}: "
              + "selector=${fmt selector} templateLabels=${fmt templateLabels}.";
            fix = "Remove conflicting keys from spec.template.metadata.labels, or set them to match spec.selector.matchLabels. Kubernetes rejects a ${kind} whose selector does not match its pod template.";
          }
        else
          null;

      # Check that every probe that names a port names one its container
      # declares. `id` is the error id the refusal carries, or null.
      checkNamedPorts =
        {
          id ? null,
        }:
        templateSpec:
        let
          containers = (lst (templateSpec.containers or [ ])) ++ (lst (templateSpec.initContainers or [ ]));

          containerPortNames = c: map (p: p.name) (builtins.filter (p: p ? name) (lst (c.ports or [ ])));

          probes = c: [
            {
              name = "livenessProbe";
              value = c.livenessProbe or null;
            }
            {
              name = "readinessProbe";
              value = c.readinessProbe or null;
            }
            {
              name = "startupProbe";
              value = c.startupProbe or null;
            }
          ];

          probePortName =
            probe:
            if probe == null then
              null
            else if probe ? httpGet && probe.httpGet ? port && builtins.isString probe.httpGet.port then
              probe.httpGet.port
            else if probe ? tcpSocket && probe.tcpSocket ? port && builtins.isString probe.tcpSocket.port then
              probe.tcpSocket.port
            else if probe ? grpc && probe.grpc ? port && builtins.isString probe.grpc.port then
              probe.grpc.port
            else
              null;

          undeclared = builtins.concatMap (
            c:
            let
              names = containerPortNames c;
            in
            builtins.concatMap (
              p:
              let
                portName = probePortName p.value;
              in
              lib.optional (portName != null && !(builtins.elem portName names)) {
                inherit
                  c
                  p
                  portName
                  names
                  ;
              }
            ) (probes c)
          ) containers;
        in
        if undeclared == [ ] then
          null
        else
          let
            u = builtins.head undeclared;
          in
          fail {
            inherit id;
            message =
              "Container '${u.c.name}' ${u.p.name} references named port "
              + "\"${u.portName}\" which is not declared by the container. "
              + "Declared named ports: [${builtins.concatStringsSep ", " u.names}].";
            fix = "Add `ports = [ (kix.port \"${u.portName}\" <N>) ]` or use a numeric port.";
          };

      checkContainerResources =
        templateSpec:
        let
          allContainers =
            (lst (templateSpec.containers or [ ])) ++ (lst (templateSpec.initContainers or [ ]));
          checkOne =
            c:
            let
              limits = c.resources.limits or { };
              requests = c.resources.requests or { };
              checkRes =
                res:
                if !(limits ? ${res}) || !(requests ? ${res}) then
                  null
                else
                  let
                    # Check whether `quantity.parse` can represent the value as
                    # a 64-bit integer before calling it, so out-of-range values
                    # fail with the container and field name.
                    problem =
                      field: values:
                      let
                        reason = quantity.problem res values.${res};
                      in
                      if reason == null then
                        null
                      else
                        "Container '${c.name}' resources.${field}.${res} (${toString values.${res}}) cannot be computed exactly: ${reason}. Kix computes quantities as 64-bit integers.";
                    limitProblem = problem "limits" limits;
                    requestProblem = problem "requests" requests;
                    l = quantity.parse res limits.${res};
                    r = quantity.parse res requests.${res};
                  in
                  if limitProblem != null then
                    fail { message = limitProblem; }
                  else if requestProblem != null then
                    fail { message = requestProblem; }
                  else if l == null || r == null then
                    null
                  else if l < r then
                    fail {
                      message = "Container '${c.name}' resources.limits.${res} (${toString limits.${res}}) is lower than resources.requests.${res} (${toString requests.${res}}).";
                      fix = "Increase the limit or lower the request. Kubernetes requires the limit to be at least the request.";
                    }
                  else
                    null;
            in
            [
              (checkRes "cpu")
              (checkRes "memory")
            ];
          allChecks = builtins.concatMap checkOne allContainers;
        in
        builtins.foldl' (acc: check: builtins.seq check acc) null allChecks;

      checkDuplicateNames = _checkDuplicateNames { includeEnv = true; };
      # Check container, volume, and port names for chart workloads while allowing
      # duplicate env var names, which charts often produce when appending user
      # overrides and which the API server accepts with last-wins semantics.
      checkDuplicateNamesChart = _checkDuplicateNames { includeEnv = false; };
      checkFieldRefs =
        templateSpec:
        let
          allContainers =
            (lst (templateSpec.containers or [ ])) ++ (lst (templateSpec.initContainers or [ ]));

          isAllowed =
            path:
            builtins.elem path _allowedFieldPaths
            # Match literal `[` and `]` with character classes because POSIX
            # extended regular expressions in `builtins.match` do not support
            # `\[` escapes.
            || builtins.match "metadata\\.labels[[]'.*'[]]" path != null
            || builtins.match "metadata\\.annotations[[]'.*'[]]" path != null;

          checksPerContainer =
            c:
            builtins.concatMap (
              e:
              if (e ? valueFrom) && (e.valueFrom ? fieldRef) then
                let
                  fp = e.valueFrom.fieldRef.fieldPath or null;
                in
                if fp != null && !(isAllowed fp) then
                  [
                    (fail {
                      message = "env '${e.name}' in container '${c.name}' uses unsupported fieldRef.fieldPath \"${fp}\".";
                      fix =
                        "Use one of: ${builtins.concatStringsSep ", " _allowedFieldPaths}, "
                        + "metadata.labels['<key>'], metadata.annotations['<key>'].";
                    })
                  ]
                else
                  [ null ]
              else
                [ ]
            ) (lst (c.env or [ ]));

          allChecks = builtins.concatMap checksPerContainer allContainers;
        in
        builtins.foldl' (acc: check: builtins.seq check acc) null allChecks;
    };
}
