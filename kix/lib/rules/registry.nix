# List the name of every finding Kix reports: the scorecard rules, the
# library's warnings, the validation checks, and the Pod Security check.
#
# Each entry has a class and a built-in level. A `policy` finding is about an
# object that works and that someone may prefer otherwise. A `guard` finding
# is about an object that Kubernetes would reject or that would do nothing.
# A record's `rule` field must hold one of these names, and `ruleProblem`
# gives the check that `core/error.nix` runs on it.
#
# A name is `<group>.<word>`, both lowerCamelCase with letters and digits
# only. It says what is checked or found, never the level, the message, or
# the fix. A scorecard rule or a `validation.*` check states the requirement
# (`has…`, `no…`, `…Exists`, `single…`, `valid…`, `unique…`). A `library.*`
# warning names the condition Kix found, with `…Unverified` when Kix could
# not check something and `…Unset` when a setting is missing. A Kubernetes
# kind is spelt out. A scorecard rule reports one thing about one container
# or object, so that one `accept` entry covers one problem. A name is public
# and never takes another meaning. A rename adds the old name to `renamed`,
# and a removal adds it to `removed` with the change id that refuses it.
# The tests in `tests/units/diagnostic-names.nix` check the form and keep the
# registry, the rule files, and the names in the source in step.
{ lib }:
let
  rules = import ./default.nix { inherit lib; };
  kixKeys = (import ../core/annotations.nix).keys;

  entry = class: level: name: description: {
    inherit
      name
      class
      level
      description
      ;
  };

  scorecardRules = lib.concatLists (
    lib.mapAttrsToList (
      category: categoryRules:
      lib.mapAttrsToList (
        ruleName: rule:
        entry "policy" (rule.severity or "warning") "${category}.${ruleName}" rule.description
      ) categoryRules
    ) rules
  );

  warning = name: entry "policy" "warning" "library.${name}";

  libraryWarnings = [
    (warning "packageWarning" "A package returned a warning of its own")
    (warning "hookWarning" "A cluster hook returned a warning")
    (warning "versionCheckSkipped" "Kix skipped a version check because a reported version is missing, invalid, or less precise than the constraint")
    (warning "k8sVersionOutsideSupported" "The cluster's Kubernetes version is outside the range the package's upstream project supports")
    (warning "k8sVersionOutsideWindow" "The cluster's Kubernetes version is outside the range this version of Kix supports")
    (warning "packageDeprecated" "An instance uses a deprecated package")
    (warning "noDnsInstance" "The cluster declares no DNS instance, so Kix does not wait for DNS to be ready before deploying workloads")
    (warning "consumerPodSecurityUnset" "The platform sets no Pod Security level for some namespaces of a consumer, so the consumer chooses it")
    (warning "platformCapabilityUnknown" "The platform's interface sets a cluster capability that this version of Kix does not know, so the consumer's build does not take it into account")
    (warning "consumerQuotaAvoidable" "The platform sets a quota for a consumer's CPU or memory limits without a `min` and `default` in `limitRange`, so a pod can run without a limit and the quota does not count it")
    (warning "optionalDependencyInOtherNamespace" "Kix skipped an optional dependency whose only match is in another namespace")
    (warning "redundantRequires" "A resource lists a dependency in `requires` that its manifest already references")
    (warning "duplicateRequires" "A resource lists the same dependency more than once in `requires`")
    (warning "unreferencedResource" "A resource in `build` is not reachable from `root.resource`, `root.requires`, or `root.postHooks`")
    (warning "postHookUnordered" "A resource in `root.postHooks` does not depend on `root.resource` or `root.requires`")
    (warning "folderValueLeftOut" "A non-resource value inside `secrets` or `crds` in `build` was omitted")
    (warning "undeclaredFactBehavior" "A custom resource references a Service address without declaring `factBehavior`")
    (warning "serviceReferenceWithoutAddress" "A workload references a Service without using its address, so no network policy was generated for it")
    (warning "availabilityUnverified" "The requested availability level needs a `cluster.capabilities` setting the cluster has not declared")
    (warning "availabilityCapped" "A package or workload ceiling caps availability below the requested level")
    (warning "capabilityUnset" "An availability capability (`multiNode` or `availabilityZones`) is unset in `cluster.capabilities`")
    (warning "requiredCapabilityUnset" "An instance requires a `cluster.capabilities` setting that is unset")
    (warning "disruptionBudgetsShareSelector" "Two PodDisruptionBudgets in a virtual cluster have the same selector, or one has an empty selector")
    (warning "disruptionBudgetWithoutOwner" "A PodDisruptionBudget sets `maxUnavailable` or a percentage on a cluster whose pods have no owner")
    (warning "spreadWithoutDisruptionBudget" "A workload sets custom `topologySpreadConstraints` with no matching PodDisruptionBudget")
    (warning "singleReplica" "A Deployment or StatefulSet runs 1 replica at `node` or `zone` availability")
    (warning "spreadMayNotSchedule" "A multi-replica workload uses required pod anti-affinity or a `DoNotSchedule` spread constraint while `cluster.capabilities.multiNode` is unset")
    (warning "metricsApiUnverified" "A workload requires `metrics.k8s.io` while `cluster.roles.metricsApi.binding` is unset")
    (warning "loadBalancerUnverified" "A Service sets `type = \"LoadBalancer\"` while `cluster.roles.loadBalancer.binding` is unset")
    (warning "loadBalancerClassMissing" "A Service sets `type = \"LoadBalancer\"` without the `loadBalancerClass` that the cluster's load balancer provider serves")
    (warning "hostNetworkUnfiltered" "A workload uses `hostNetwork`, so network policies do not filter its traffic")
    (warning "scrapeTargetsUnread" "A Prometheus or VictoriaMetrics scraper selects targets Kix does not read")
    (warning "scrapeTargetPartlyIsolated" "Another ingress policy isolates only a subset of pods in a scrape target")
    (warning "scrapeTargetUnreachable" "Kix writes no network policy rule that lets a monitoring server reach a scrape target")
    (warning "listenerSelectorUnverified" "An HTTPRoute uses a Gateway listener whose namespace label selector Kix cannot verify")
    (warning "accessLimitIngressOnly" "An HTTPRoute has ingress-nginx annotations that limit access, which a Gateway ignores")
    (warning "hostIsAddress" "`networkPolicy.namedHosts` is on, and a service outside the cluster has an IP address, which no rule for named hosts can hold")
    (warning "routePolicyMissing" "Kix could not generate a network policy from the ingress controller or gateway to a route's backend")
    (warning "acmeSolverPolicyUnknown" "A `clusterIssuer` omits `out.http01SolverSelector`, so Kix could not generate an HTTP-01 solver network policy")
    (warning "clusterIssuerUnused" "An Ingress serves plain HTTP although the instance has a `clusterIssuer`, because its load balancer runs outside the cluster and has no certificate")
    (warning "upstreamRbacResourceUnknown" "A Role or ClusterRole from a vendored upstream file or Helm chart names an unknown resource or subresource in a built-in API group")
  ];

  scorecardOwn = [
    (entry "policy" "warning" "scorecard.unusedAcceptance" "A scorecard acceptance matches no finding")
  ];

  check = name: entry "guard" "error" "validation.${name}";

  # In the order of the check numbers on the docs page for the validation
  # checks.
  validationChecks = [
    (check "serviceAccountExists" "A workload's ServiceAccount exists in its namespace")
    (check "roleRefExists" "A RoleBinding or ClusterRoleBinding references an existing Role or ClusterRole")
    (check "configMapVolumeExists" "Every ConfigMap volume references a ConfigMap in the workload's namespace")
    (check "serviceSelectsPods" "Every Service selector matches at least one pod template in its namespace")
    (check "autoscalerTargetExists" "A HorizontalPodAutoscaler targets a workload in its namespace")
    (check "statefulSetServiceExists" "A StatefulSet's `serviceName` names a headless Service in its namespace")
    (check "uniqueResources" "No two resources share a kind, namespace, and name")
    (check "hasManagedByLabel" "Every resource carries the `app.kubernetes.io/managed-by: kix` label")
    (check "selectorMatchesTemplate" "A workload's selector matches its pod template labels")
    (check "ingressBackendExists" "An Ingress backend names a Service in its namespace")
    (check "namespaceExists" "Every namespace in use has a Namespace resource")
    (check "networkPolicySelectsPods" "Every NetworkPolicy and CiliumNetworkPolicy pod selector matches at least one pod template in its namespace")
    (check "servicePortNameExists" "A named Service `targetPort` exists on a selected container")
    (check "disruptionBudgetSelectsPods" "Every PodDisruptionBudget selector matches at least one pod template in its namespace")
    (check "noServiceSelectsJob" "No Service selects a Job's pods")
    (check "validRerunAnnotation" "The `${kixKeys.rerun}` annotation appears only on Jobs and is set to `\"on-change\"`")
    (check "priorityClassExists" "A workload's PriorityClass exists")
    (check "namespaceSet" "A resource of a namespaced kind sets its namespace")
    (check "persistentVolumeClaimExists" "Every PersistentVolumeClaim volume references a PersistentVolumeClaim in the workload's namespace")
    (check "storageClassExists" "Every `storageClassName` references an existing StorageClass or matching PersistentVolume")
    (check "customResourceHasDefinition" "Every custom resource depends on a CRD, CRD reference, or APIService that serves its version")
    (check "namedKeyExists" "Every Secret or ConfigMap key a container reads by name is declared on that object")
    (check "singleDefaultClass" "At most one PriorityClass, StorageClass, and IngressClass is marked as the default")
    (check "noJobTtl" "A Job does not set `ttlSecondsAfterFinished`")
    (check "validLabelSelector" "A label selector is well-formed")
    (check "singleAutoscaler" "At most one autoscaler targets a workload")
    (check "volumeHasSource" "Every pod volume has a source, such as emptyDir, configMap, or secret")
    (check "rbacResourceExists" "Every resource and subresource in a Role or ClusterRole rule exists in the rule's built-in API group")
    (check "customResourceMatchesSchema" "Every field of a custom resource exists in the CRD's schema and has an allowed type and value")
  ];

  podSecurity = [
    (entry "guard" "error" "podSecurity.level"
      "A workload meets its namespace's enforced Pod Security Standard"
    )
    (entry "guard" "error" "podSecurity.approve"
      "Every privileged pod setting or cluster-admin binding beyond cluster.podSecurity is approved on the instance, with no unused approvals"
    )
  ];
in
rec {
  # Every entry, as `{ name; class; level; description; }`.
  list = scorecardRules ++ libraryWarnings ++ scorecardOwn ++ validationChecks ++ podSecurity;

  # The entries by name.
  entries = builtins.listToAttrs (map (e: lib.nameValuePair e.name e) list);

  names = builtins.attrNames entries;

  # Map the name a rule or warning had in an earlier release to the name that
  # reports the same thing now.
  renamed = {
    "dependencies.optionalInOtherNamespace" = "library.optionalDependencyInOtherNamespace";
    "reliability.gracefulShutdown" = "reliability.hasTerminationGracePeriod";
    "governance.labelStandards" = "governance.hasStandardLabels";
    "security.secretSource" = "security.secretSourceAccepted";
    "security.networkPolicyWidened" = "security.noWidenedNetworkPolicy";
    "architecture.selectorCoherence" = "architecture.serviceSelectorFromWorkload";
    "architecture.fqdnWithoutContext" = "architecture.noLiteralServiceFqdn";
    "architecture.clusterDomainLiteral" = "architecture.noClusterDomainLiteral";
    "architecture.annotationDomainOwnership" = "architecture.annotationOwnerIsDependency";
    "architecture.untrackedReferences" = "architecture.noUntrackedReferences";
    "architecture.externalMonitorTargets" = "architecture.noExternalMonitorTargets";
  };

  # Map the name of a rule an earlier release removed to `{ id; now; }`:
  # the id of that change, and a sentence that says what reports the
  # problem now.
  removed =
    let
      byApproval = control: {
        id = "K5880";
        now = "The `podSecurity.approve` check now blocks ${control} unless approved in `instances.<namespace>.<name>.approve`.";
      };
      withUnsafe = {
        id = "K5880";
        now = "`meta.unsafe` was removed with it, and clusters now approve privileged settings directly in `instances.<namespace>.<name>.approve`.";
      };
    in
    {
      "security.noPrivileged" = byApproval "privileged containers";
      "security.noHostNetwork" = byApproval "pods that share the node's network, PID, or IPC namespace";
      "security.noClusterAdmin" = byApproval "`cluster-admin` bindings and all-wildcard ClusterRoles";
      "architecture.noUnsafeGrants" = withUnsafe;
      "architecture.unsafeGrants" = withUnsafe;
    };

  # Return the names that replaced `name`, or [ ] for a name that was never
  # renamed.
  newNames = name: lib.toList (renamed.${name} or [ ]);

  # Return a sentence that gives the names that replaced `name`.
  renamedSentence =
    name:
    let
      names = map (n: "`${n}`") (newNames name);
      count = builtins.length names;
      listed =
        if count <= 2 then
          builtins.concatStringsSep " and " names
        else
          builtins.concatStringsSep ", " (lib.init names) + ", and ${lib.last names}";
    in
    "`${name}` is now ${listed}.";

  # Return the name in `known` closest to `name`, or null when none is close
  # enough to be the same name misspelt.
  inherit (import ../core/util.nix { inherit lib; }) nearest;

  # Return a sentence that names the rule a person most likely meant by
  # `name`, or null. `known` lists the names that are valid where `name` was
  # written. The new names of a renamed rule are offered only when they are
  # all valid there.
  suggest =
    known: name:
    let
      near = nearest known name;
      targets = newNames name;
    in
    if removed ? ${name} then
      "`${name}` was removed. ${removed.${name}.now}"
    else if targets != [ ] && builtins.all (t: builtins.elem t known) targets then
      renamedSentence name
    else if near != null then
      "Did you mean `${near}` instead of `${name}`?"
    else
      null;

  # Return why `name` is not a valid `rule` of an error or warning record,
  # or null. `extra` holds the names outside the registry that are valid
  # where the record is raised, such as the warnings a package declares,
  # as an attribute set. Pass `ruleProblem extra` to the record functions
  # of `core/error.nix`.
  ruleProblem =
    extra: name:
    if entries ? ${name} || extra ? ${name} then
      null
    else
      "`rule` \"${name}\" is not a known finding name. ${
        lib.optionalString (suggest names name != null) "${suggest names name} "
      }Use a name from \"Names of findings\" in the scorecard reference, or omit `rule`.";
}
