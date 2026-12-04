# List the name of every finding Kix reports: the scorecard rules, the
# library's warnings, the reference checks, and the Pod Security check.
#
# Each entry has a class and a built-in level. A `policy` finding is about an
# object that works and that someone may prefer otherwise. A `guard` finding
# is about an object that Kubernetes would reject or that would do nothing.
# A record's `rule` field must hold one of these names (`core/error.nix`).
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
    (warning "packageWarning" "A package returned a warning that sets no name of its own")
    (warning "hookWarning" "A hook returned a warning that sets no name of its own")
    (warning "versionCheckSkipped" "Kix skipped a version check because one side reports no usable version")
    (warning "k8sVersionOutsideSupported" "The cluster's Kubernetes version is outside the range the package's upstream project supports")
    (warning "k8sVersionOutsideWindow" "The cluster's Kubernetes version is outside the range this version of Kix supports")
    (warning "packageDeprecated" "An instance runs a deprecated package")
    (warning "noDnsInstance" "The cluster has no DNS instance for workloads to wait for")
    (warning "optionalDependencyInOtherNamespace" "Kix skipped an optional dependency whose only match is in another namespace")
    (warning "redundantRequires" "A resource lists in `requires` a resource its manifest already references")
    (warning "duplicateRequires" "A resource lists one resource more than once in `requires`")
    (warning "unreferencedResource" "Neither root nor its dependencies reference a resource of the package")
    (warning "postHookUnordered" "A post-hook depends on nothing that root requires")
    (warning "folderValueLeftOut" "A `secrets` or `crds` folder holds a value that is not a resource")
    (warning "undeclaredFactBehavior" "A custom resource references a Service address and its kind declares no `factBehavior`")
    (warning "serviceReferenceWithoutAddress" "A workload references a Service without using its address, so no network policy covers the connection")
    (warning "availabilityUnverified" "An instance asks for an availability level that needs a capability the cluster has not declared")
    (warning "availabilityCapped" "A package or a workload runs below the availability level the instance asks for")
    (warning "capabilityUnset" "A cluster capability that availability reads is not set")
    (warning "requiredCapabilityUnset" "An instance needs a cluster capability that is not set")
    (warning "spreadWithoutDisruptionBudget" "A workload sets its own spread constraints and no PodDisruptionBudget selects its pods")
    (warning "singleReplica" "A workload runs one replica under an availability level that survives the loss of a node")
    (warning "spreadMayNotSchedule" "A workload's placement rule needs several nodes and the cluster has not declared them")
    (warning "metricsApiUnverified" "A workload needs the Kubernetes Metrics API and the cluster does not say whether it is served")
    (warning "loadBalancerUnverified" "A Service has type LoadBalancer and the cluster does not say whether it provides one")
    (warning "hostNetworkUnfiltered" "A workload uses the host network, which network policy does not filter")
    (warning "helmConnectionsUnverified" "Kix may not detect every connection between the workloads of a Helm chart")
    (warning "scrapeTargetsUnread" "A monitoring server selects targets that Kix does not read")
    (warning "scrapeTargetPartlyIsolated" "Another ingress policy isolates only some pods of a scrape target")
    (warning "scrapeTargetUnreachable" "Kix cannot write the network policy rule for a scrape target")
    (warning "listenerSelectorUnverified" "A route uses a gateway listener whose namespace selector Kix cannot check")
    (warning "routePolicyMissing" "Kix created no network policy from the ingress controller or gateway to a route's backend pods")
    (warning "acmeSolverPolicyUnknown" "A cluster issuer does not say whether it uses ACME HTTP-01 challenges")
  ];

  scorecardOwn = [
    (entry "policy" "warning" "scorecard.unusedAcceptance" "An acceptance matches no finding")
  ];

  check = name: entry "guard" "error" "references.${name}";

  # In the order of the checks in `eval/validate.nix`.
  referenceChecks = [
    (check "serviceAccount" "A workload's ServiceAccount exists in its namespace")
    (check "roleRef" "A role binding's role exists")
    (check "configMapVolume" "A ConfigMap a workload mounts exists in its namespace")
    (check "serviceSelector" "A Service selector matches a pod template in its namespace")
    (check "autoscalerTarget" "A HorizontalPodAutoscaler targets a workload in its namespace")
    (check "statefulSetService" "A StatefulSet's `serviceName` names a headless Service in its namespace")
    (check "duplicateResource" "No two resources share a kind, namespace, and name")
    (check "managedByLabel" "Every resource carries the `app.kubernetes.io/managed-by: kix` label")
    (check "selectorMatchesTemplate" "A workload's selector matches its pod template labels")
    (check "ingressBackend" "An Ingress backend names a Service in its namespace")
    (check "namespace" "Every namespace in use has a Namespace resource")
    (check "networkPolicySelector" "A NetworkPolicy's pod selector matches a pod template in its namespace")
    (check "servicePortName" "A named Service `targetPort` exists on a selected container")
    (check "disruptionBudgetSelector" "A PodDisruptionBudget's selector matches a pod template in its namespace")
    (check "jobServiceEndpoint" "No Service selects a Job's pods")
    (check "rerunAnnotation" "The `${kixKeys.rerun}` annotation is on a Job and has a known value")
    (check "priorityClass" "A workload's PriorityClass exists")
    (check "namespacedKind" "A resource of a namespaced kind sets its namespace")
    (check "persistentVolumeClaim" "A PersistentVolumeClaim a workload mounts exists in its namespace")
    (check "storageClass" "A claim's StorageClass exists")
    (check "customResourceDefinition" "A custom resource depends on the definition of its kind")
    (check "namedKey" "A key that a container reads from a Secret or ConfigMap is declared on it")
    (check "singleDefault" "At most one PriorityClass, StorageClass, and IngressClass is the default")
    (check "jobTtl" "A Job does not set `ttlSecondsAfterFinished`")
    (check "labelSelector" "A label selector is well-formed")
    (check "singleAutoscaler" "At most one autoscaler targets a workload")
  ];

  podSecurity = [
    (entry "guard" "error" "podSecurity.level"
      "A workload meets the Pod Security level its namespace enforces"
    )
  ];
in
rec {
  # Every entry, as `{ name; class; level; description; }`.
  list = scorecardRules ++ libraryWarnings ++ scorecardOwn ++ referenceChecks ++ podSecurity;

  # The entries by name.
  entries = builtins.listToAttrs (map (e: lib.nameValuePair e.name e) list);

  names = builtins.attrNames entries;

  # Map the name a rule or warning had in an earlier release to the name that
  # reports the same thing now.
  renamed = {
    "reliability.hasResourceLimits" = "reliability.boundedResources";
    "reliability.hasResourceRequests" = "reliability.boundedResources";
    "dependencies.optionalInOtherNamespace" = "library.optionalDependencyInOtherNamespace";
  };

  # Return the name in `known` closest to `name`, or null when none is close
  # enough to be the same name misspelt.
  nearest =
    known: name:
    let
      scored = map (k: {
        name = k;
        distance = lib.strings.levenshtein name k;
      }) known;
      best = builtins.foldl' (a: b: if a == null || b.distance < a.distance then b else a) null scored;
    in
    if best != null && best.distance <= lib.max 2 (builtins.stringLength name / 3) then
      best.name
    else
      null;

  # Return a sentence that names the rule a person most likely meant by
  # `name`, or null. `known` lists the names that are valid where `name` was
  # written.
  suggest =
    known: name:
    let
      near = nearest known name;
    in
    if renamed ? ${name} then
      "`${name}` is now `${renamed.${name}}`."
    else if near != null then
      "The nearest known name to `${name}` is `${near}`."
    else
      null;
}
