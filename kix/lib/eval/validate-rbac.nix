# Check the resource names that every Role and ClusterRole grants against the
# resources of the built-in API groups (`core/rbac-resources.nix`), whatever
# built the role. A name that does not exist is a failure of the check
# `validation.rbacResourceExists`. When the name came from upstream, from a
# role file read with `scope.rbac.vendored` or from a Helm chart, it is a
# warning instead, because the package cannot correct upstream's role. Kix
# knows where a name came from by the marker `core/markers.nix` puts in the
# name's string context, so `sourcesOf` reads the manifests before the
# context is stripped.
{ lib }:

let
  markers = import ../core/markers.nix { inherit lib; };
  inherit (import ../core/rbac-resources.nix { inherit lib; }) resourceProblem;
  inherit (import ../core/util.nix { inherit lib; }) listOr;

  isRole =
    m:
    builtins.elem (m.kind or null) [
      "Role"
      "ClusterRole"
    ]
    && lib.hasPrefix "rbac.authorization.k8s.io/" (m.apiVersion or "");

  rulesOf = m: listOr (m.rules or null);
  resourcesOf = rule: listOr (rule.resources or null);
in
{
  # Return the source of each marked resource name in a role's rules, as
  # `{ "<rule index>/<resource index>" = source; }`. Return `{ }` for any
  # other object, or for a role whose names carry no marker.
  sourcesOf =
    m:
    if !(isRole m) then
      { }
    else
      builtins.listToAttrs (
        lib.concatLists (
          lib.imap0 (
            i: rule:
            builtins.filter (e: e.value != null) (
              lib.imap0 (j: r: lib.nameValuePair "${toString i}/${toString j}" (markers.rbacSourceOf r)) (
                resourcesOf rule
              )
            )
          ) (rulesOf m)
        )
      );

  # Return `{ failures; warnings; }` for the roles in `manifests`.
  # `owners` and `sources` align with `manifests`: the `<namespace>/<instance>`
  # that owns each object or null, and what `sourcesOf` returned for it.
  # A resource name passes when it exists in one of the rule's API groups,
  # as a rule may list several groups for names that live in different
  # ones.
  findings =
    {
      manifests,
      owners,
      sources,
    }:
    let
      problemsOf =
        k: m:
        let
          owner = builtins.elemAt owners k;
          source = builtins.elemAt sources k;
          ns = m.metadata.namespace or null;
          name = m.metadata.name or "unnamed";
          object = {
            inherit (m) kind;
            inherit name;
          }
          // lib.optionalAttrs (ns != null) { namespace = ns; };
          who =
            "${m.kind} ${lib.optionalString (ns != null) "${ns}/"}${name}"
            + lib.optionalString (owner != null) " (instance ${owner})";
        in
        lib.concatLists (
          lib.imap0 (
            i: rule:
            let
              groups = listOr (rule.apiGroups or null);
            in
            builtins.concatLists (
              lib.imap0 (
                j: resource:
                let
                  problems = map (g: resourceProblem g resource) groups;
                in
                if groups == [ ] || builtins.elem null problems then
                  [ ]
                else
                  [
                    {
                      inherit who object owner;
                      problem = builtins.head problems;
                      source = source."${toString i}/${toString j}" or null;
                    }
                  ]
              ) (resourcesOf rule)
            )
          ) (rulesOf m)
        );

      found = lib.concatLists (lib.imap0 (k: m: if isRole m then problemsOf k m else [ ]) manifests);

      sourceText =
        s: if s ? file then "the upstream role file ${s.file}" else "a Helm chart the package renders";
    in
    {
      failures = map (f: {
        inherit (f.problem) id fix;
        message = "In ${f.who}, ${f.problem.problem} Kix stopped the build. Kubernetes accepts unknown names in RBAC rules, so this rule would grant no permissions. Workloads that need it would fail at runtime with \"forbidden\".";
      }) (builtins.filter (f: f.source == null) found);

      warnings = map (f: {
        rule = "library.upstreamRbacResourceUnknown";
        instance = f.owner;
        inherit (f) object;
        message = "In ${f.who}, ${f.problem.problem} The rule comes from ${sourceText f.source}, so Kix rendered it unchanged. Kubernetes accepts unknown names in RBAC rules, so this entry grants no permissions.";
        fix = "If the workload needs this permission, report the name to the upstream project. Kix does not change roles it takes from upstream.";
      }) (builtins.filter (f: f.source != null) found);
    };
}
