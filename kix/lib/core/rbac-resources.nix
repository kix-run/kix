# Check the resource names an RBAC rule grants against the resources each
# built-in Kubernetes API group has. `scope.rbac` (`vocab/rbac.nix`) refuses
# a name this file does not know.
{ lib }:

let
  # The resources of each built-in API group, each with the subresources it
  # accepts ("*" accepts any). scripts/k8s-rbac-resources.py writes the file
  # from Kubernetes API discovery.
  resourceData = builtins.fromJSON (builtins.readFile ./rbac-resources.json);

  groupText = g: if g == "" then "the core API group" else "API group '${g}'";

  # Return the error for a rule on `resource` in `apiGroup` that grants
  # nothing, or null. The API server accepts such a rule, so the program
  # that relies on it fails at runtime with "forbidden". Only built-in
  # groups are checked. Kix cannot know every resource of a custom group,
  # because operators often create their own CRDs at runtime.
  resourceProblem =
    apiGroup: resource:
    let
      known = resourceData.groups.${apiGroup} or null;
      parts = lib.splitString "/" resource;
      base = builtins.head parts;
      sub = builtins.concatStringsSep "/" (builtins.tail parts);
      subs = known.${base};
      withSub = b: if sub == "" then b else "${b}/${sub}";
      lower = lib.toLower base;
      suggestion = lib.findFirst (c: c != base && known ? ${c}) null (
        lib.unique [
          lower
          "${lower}s"
          "${lower}es"
          "${lib.removeSuffix "y" lower}ies"
        ]
      );
      otherGroups = builtins.filter (g: g != apiGroup && resourceData.groups.${g} ? ${base}) (
        builtins.attrNames resourceData.groups
      );
      outcome = "Kix stopped the build. Kubernetes accepts unknown names in RBAC rules, so this rule would grant no permissions. Workloads that need it would fail at runtime with \"forbidden\".";
      list = xs: builtins.concatStringsSep ", " (map (x: "'${x}'") xs);
    in
    if known == null || lib.hasInfix "*" base then
      null
    else if !(known ? ${base}) then
      {
        id = "K5209";
        message = "In scope.rbac, '${resource}' is not a resource in ${groupText apiGroup}. ${outcome}";
        fix =
          if suggestion != null then
            "Use '${withSub suggestion}' instead of '${resource}'. RBAC rules use lowercase plural resource names."
          else if otherGroups != [ ] then
            "'${base}' is in ${
              if builtins.length otherGroups == 1 then
                groupText (builtins.head otherGroups)
              else
                "API groups ${list otherGroups}"
            }. Use that API group with scope.rbac.group (for example, scope.rbac.group \"${builtins.head otherGroups}\" [ \"${base}\" ])."
          else
            "Fix the spelling of '${resource}', move it to its own API group with scope.rbac.group, or remove the rule. RBAC rules use lowercase plural resource names (such as 'deployments'), as listed by `kubectl api-resources`.";
      }
    else if
      sub == ""
      || sub == "*"
      || builtins.elem "*" subs
      || builtins.elem sub subs
      || builtins.elem sub resourceData.anyResourceSubresources
    then
      null
    else
      {
        id = "K5209";
        message = "In scope.rbac, '${resource}' is not a subresource in ${groupText apiGroup}: '${base}' has no '${sub}' subresource. ${outcome}";
        fix =
          "Fix the subresource name '${sub}', or remove the rule. "
          + (
            if subs == [ ] then
              "'${base}' has only the 'finalizers' subresource."
            else
              "Valid subresources for '${base}': ${list (subs ++ resourceData.anyResourceSubresources)}."
          )
          + " If you called scope.rbac.reconcile (which adds a 'status' rule), use scope.rbac.allow or scope.rbac.full instead.";
      };
in
{
  inherit resourceProblem;
}
