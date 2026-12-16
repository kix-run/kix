# Tests for the resource names scope.rbac accepts (vocab/rbac.nix and
# core/rbac-resources.nix).

{ lib, ... }:

let
  rbac = import ../../vocab/rbac.nix { inherit lib; };
  inherit (import ../../core/rbac-resources.nix { inherit lib; }) resourceProblem;
  inherit (rbac) group core sub;

  # Force the rules an intent builds, so a refused name throws.
  builds = rules: (builtins.tryEval (builtins.deepSeq rules true)).success;

  # Return the text of the problem with `resource` in `apiGroup`, or throw
  # when there is none.
  problemText =
    apiGroup: resource:
    let
      p = resourceProblem apiGroup resource;
    in
    if p == null then
      throw "expected a problem for '${resource}' in '${apiGroup}', got none"
    else
      "[${p.id}] ${p.message}\nFix: ${p.fix}";

  expectText =
    needles: text:
    builtins.all (n: lib.hasInfix n text) needles
    || throw "expected ${builtins.toJSON needles} in: ${text}";
in
{
  # Wildcards, names the core group's functor takes, /finalizers on any
  # resource, impersonation and kubelet targets, and custom groups pass.
  rbac-real-names-build =
    let
      apps = group "apps" [
        "deployments"
        "*"
      ];
      rules = rbac.grant [
        (core.pods |> rbac.watch)
        (core "pods/log" |> rbac.watch)
        (core "endpoints/restricted" |> rbac.allow [ "create" ])
        (core "nodes/metrics" |> rbac.watch)
        (core "configmaps/finalizers" |> rbac.allow [ "update" ])
        (core "users" |> rbac.allow [ "impersonate" ])
        (core "*" |> rbac.watch)
        (core "pods/*" |> rbac.watch)
        (
          group "authentication.k8s.io" [ "userextras/scopes" ]
          |> (g: g."userextras/scopes")
          |> rbac.allow [ "impersonate" ]
        )
        (apps.deployments |> rbac.reconcile)
        (apps.deployments |> sub "scale" |> rbac.allow [ "update" ])
        (apps."*" |> rbac.watch)
        (group "policy" [ "podsecuritypolicies" ] |> (g: g.podsecuritypolicies) |> rbac.allow [ "use" ])
        (group "example.com" [ "widget" ] |> (g: g.widget) |> rbac.watchAndFinalize)
        (group "example.com" [ "widgets" ] |> (g: g.widgets) |> sub "anything" |> rbac.watch)
      ];
    in
    builds rules || throw "rbac: a rule with real resource names failed to build";

  rbac-misspelt-resource-is-refused =
    !(builds (group "apps" [ "deployment" ] |> (g: g.deployment) |> rbac.watch))
    && expectText [
      "[K5209] scope.rbac received 'deployment', which is not a resource in API group 'apps'."
      "Fix: Use 'deployments' instead of 'deployment'."
    ] (problemText "apps" "deployment")
    && expectText [ "Use 'configmaps' instead of 'configmap'." ] (problemText "" "configmap");

  rbac-misspelt-subresource-is-refused =
    !(builds (core "pods/logs" |> rbac.watch))
    && !(builds (core.pods |> sub "logs" |> rbac.watch))
    && expectText [
      "scope.rbac received 'pods/logs' in the core API group, but 'pods' has no 'logs' subresource."
      "'log'"
    ] (problemText "" "pods/logs");

  rbac-resource-of-another-group-is-refused =
    !(builds (core "deployments" |> rbac.watch))
    && expectText [
      "scope.rbac received 'deployments', which is not a resource in the core API group."
      "'deployments' is in API group 'apps'."
    ] (problemText "" "deployments");

  # reconcile adds a status rule, which a resource with no status
  # subresource does not have.
  rbac-reconcile-needs-a-status-subresource = !(builds (core.configmaps |> rbac.reconcile));
}
