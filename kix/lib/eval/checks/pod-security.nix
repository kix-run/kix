# Decide each namespace's Pod Security level, and check every active
# instance's pods against the cluster's floor (`cluster.podSecurity`), the
# instance's `approve`, and the level of the namespace each pod runs in.
#
# `namespaceLevel` must not read the evaluated instances, because the
# Namespace objects carry the level and every instance references its
# Namespace. `assertions` reads the evaluated instances.
{ lib }:

let
  inherit (import ../../core/error.nix { inherit lib; }) fail;
  inherit (import ../../core/util.nix { inherit lib; }) plain;
  inherit (import ../helpers.nix { inherit lib; }) instKey;
  packageLib = import ../../core/package.nix { inherit lib; };
  approvals = import ../approvals.nix { inherit lib; };
  podSecurity = import ../pod-security.nix { inherit lib; };
in
{
  # `cluster.podSecurity`.
  floor,
  # `networkPolicy.platformNamespaces`.
  platformNamespaces,
  # `namespaces`, as the cluster definition sets it.
  clusterNamespaces,
  # Return a namespace's settings after a platform interface stamped them.
  namespaceConfig,
  # The consumer side of a platform interface, or null.
  consumerSide,
  # Every namespace the cluster renders, and those that hold an active
  # instance Kix deploys.
  allNsNames,
  deployedNsNames,
  # Instance configs by namespace: every instance, and the active ones.
  mergedInstances,
  resolvableInstances,
  # Package metadata by namespace and instance.
  peekedMetas,
  # The evaluated active instances, and the function that lists an
  # instance's resources.
  allInstancesList,
  collectResources,
}:
let
  # Kubernetes or the platform runs its own pods in these namespaces. Kix
  # cannot check those pods, so it derives no label for them.
  unfloored = [
    "kube-system"
    "kube-public"
    "kube-node-lease"
  ]
  ++ platformNamespaces;

  # Return whether a namespace gets the floor when neither the cluster nor
  # any of its instances' approvals set a level. Other software may run pods
  # in a namespace that holds only imports, so only a namespace Kix deploys a
  # package into gets one.
  derivesLabel = nsName: builtins.elem nsName deployedNsNames && !(builtins.elem nsName unfloored);

  # Return the level the approvals of each active instance in a namespace
  # need, for the instances whose approvals need more than the floor.
  approvedLevels =
    nsName:
    builtins.filter (n: approvals.rank n.level < approvals.rank floor) (
      lib.mapAttrsToList (instName: instCfg: {
        inherit instName;
        level = approvals.levelFor floor (approvals.approvalNeeds (instCfg.approve or { }));
      }) (resolvableInstances.${nsName} or { })
    );

  # Return the level of a namespace: the level the cluster or a platform
  # interface sets, or else the most permissive level its active
  # instances' approvals need, or else the floor. Reject a level set
  # explicitly that is stricter than an approval needs, before Kubernetes
  # rejects the pod.
  namespaceLevel =
    nsName:
    let
      declared = (namespaceConfig nsName).podSecurity or null;
      # "set by <platform>'s interface", or null when the cluster set it.
      fromInterface = if consumerSide == null then null else consumerSide.podSecuritySourceOf nsName;
      mostPermissive = builtins.foldl' (
        acc: n: if acc == null || approvals.rank n.level < approvals.rank acc.level then n else acc
      ) null (approvedLevels nsName);
    in
    if
      declared != null
      && mostPermissive != null
      && approvals.rank declared > approvals.rank mostPermissive.level
    then
      fail (
        {
          instance = instKey nsName mostPermissive.instName;
          message = "`approve` requires Pod Security level \"${mostPermissive.level}\", but namespace '${nsName}' allows at most \"${declared}\"${
            lib.optionalString (fromInterface != null) " (${fromInterface})"
          }. Kubernetes would reject pods that need \"${mostPermissive.level}\".";
          fix =
            let
              unneeded = "Remove each `approve` entry that '${mostPermissive.instName}' does not need. If it needs them all, ";
              move = "move '${mostPermissive.instName}' to a namespace that allows `\"${mostPermissive.level}\"`.";
            in
            if fromInterface != null then
              "${unneeded}ask the team that runs the platform to allow `\"${mostPermissive.level}\"` in '${nsName}' and to send you the new interface file, or ${move}"
            else
              "${unneeded}remove `namespaces.${nsName}.podSecurity`, set it to `\"${mostPermissive.level}\"`, or ${move}";
        }
        // lib.optionalAttrs (fromInterface == null) {
          clusterOption = "namespaces.${nsName}.podSecurity";
        }
      )
    else if declared != null then
      declared
    else if !(derivesLabel nsName) then
      null
    else if mostPermissive != null then
      mostPermissive.level
    else
      floor;

  # Check each active instance's pods against the cluster's floor and the
  # instance's `approve`, wherever its pods run. Then check each pod of an
  # instance that passes against the level of the namespace it runs in,
  # which can be stricter than the floor when the cluster or a platform
  # interface sets it.
  assertions =
    let
      levelOf = ns: if builtins.elem ns allNsNames then namespaceLevel ns else null;
      sourceOf =
        ns:
        if consumerSide != null && consumerSide.podSecuritySourceOf ns != null then
          consumerSide.podSecuritySourceOf ns
        else if (clusterNamespaces.${ns}.podSecurity or null) != null then
          "set by namespaces.${ns}.podSecurity"
        else if approvedLevels ns != [ ] then
          "relaxed from cluster.podSecurity by `approve` on ${
            lib.concatMapStringsSep ", " (n: instKey ns n.instName) (approvedLevels ns)
          }"
        else
          "set by cluster.podSecurity";
      ofInstance =
        inst:
        let
          nsName = inst._meta.namespaceName or "?";
          instName = inst._meta.instanceName or "?";
          owner = instKey nsName instName;
          instCfg = mergedInstances.${nsName}.${instName};
          approve = instCfg.approve or { };
          pkgMeta = peekedMetas.${nsName}.${instName};
          result = approvals.check {
            inherit floor;
            inherit
              (inst._podNeeds or {
                workloads = [ ];
                createdPods = { };
              }
              )
              workloads
              createdPods
              ;
            inherit approve;
          };
          missingAssertion = lib.optional (result.missing != [ ]) {
            assertion = false;
            rule = "podSecurity.approve";
            instance = owner;
            package =
              let
                id = packageLib.idOf instCfg.package;
              in
              "${if id != null then id else pkgMeta.name or "inline package"}${
                lib.optionalString ((pkgMeta.version or null) != null) " ${pkgMeta.version}"
              }";
            message = approvals.missingMessage {
              instance = owner;
              inherit (result) missing unused;
              inherit approve;
            };
          };
          unusedAssertion = lib.optional (result.unused != [ ]) (
            {
              assertion = false;
              rule = "podSecurity.approve";
              instance = owner;
              message =
                "`approve` lists settings that this instance does not use or that `cluster.podSecurity` already allows:"
                + lib.concatMapStrings (
                  e:
                  "\n  ${lib.optionalString e.created "createdPods."}${e.control}${
                    if e.value == true then
                      ""
                    else if e.control == "hostPath" then
                      " ${e.value.path}${lib.optionalString e.value.write " (write)"}"
                    else
                      " ${toString e.value}"
                  }${lib.optionalString e.allowed " (already allowed by cluster.podSecurity = \"${floor}\")"}"
                ) result.unused
                + "\nRemove each listed entry from `approve`.";
            }
            # The change record for image volumes, which need no approval.
            // lib.optionalAttrs (builtins.any (
              e: e.control == "volumeTypes" && e.value == "image"
            ) result.unused) { id = "K3522"; }
          );
          # The level the instance's own approvals allow for the pods it
          # renders. It catches what the floor refuses beyond needs, such
          # as unset hardening fields at `restricted`, wherever the pods
          # run, even when another instance widened their namespace.
          ownLevel = approvals.levelFor floor (
            approvals.approvalNeeds (removeAttrs approve [ "createdPods" ])
          );
          levelAssertions = builtins.concatMap (
            r:
            let
              m = r.rawManifest;
              ns = plain (m.metadata.namespace or nsName);
              nsLevel = levelOf ns;
              byNamespace = nsLevel != null && approvals.rank nsLevel >= approvals.rank ownLevel;
              level = if byNamespace then nsLevel else ownLevel;
              found = podSecurity.violations level m;
            in
            lib.optional (found != [ ]) {
              assertion = false;
              rule = "podSecurity.level";
              instance = owner;
              message =
                "${plain m.kind} ${plain m.metadata.name} violates Pod Security level \"${level}\", "
                + (
                  if byNamespace then
                    "which namespace '${ns}' enforces (${sourceOf ns}). Kubernetes would reject its pods."
                  else
                    "which applies to this instance's pods (cluster.podSecurity, relaxed only by this instance's `approve`)."
                )
                + " Fix these fields:"
                + lib.concatMapStrings (v: "\n      ${v.where}: ${v.problem}") found;
            }
          ) (builtins.filter (r: r ? rawManifest) (collectResources inst));
        in
        missingAssertion
        ++ unusedAssertion
        ++ lib.optionals (result.missing == [ ] && result.unused == [ ]) levelAssertions;
    in
    builtins.concatMap ofInstance allInstancesList;
in
{
  inherit namespaceLevel assertions;
}
