# What the controllers may do. The names are those of Flux's own manifests and
# of the Helm chart's defaults, so that a takeover replaces those bindings.

{
  self,
  config,
  scope,
  lib,
  ...
}:
let
  inherit (import ./release.nix) controllers;
  enabled = builtins.filter (key: config.${key}.enabled or true) (builtins.attrNames controllers);

  subjectsOf = map (key: {
    kind = "ServiceAccount";
    name = self."${key}ServiceAccount".out.name;
    namespace = scope.namespaceName;
  });

  clusterRole =
    name: labels: rules:
    scope.mkClusterResource {
      apiVersion = "rbac.authorization.k8s.io/v1";
      kind = "ClusterRole";
      inherit name labels;
      extra = { inherit rules; };
    };

  bindingTo =
    {
      name,
      role,
      keys,
      needs ? { },
    }:
    scope.mkClusterResource {
      apiVersion = "rbac.authorization.k8s.io/v1";
      kind = "ClusterRoleBinding";
      inherit name needs;
      extra = {
        roleRef = {
          apiGroup = "rbac.authorization.k8s.io";
          kind = "ClusterRole";
          name = role;
        };
        subjects = subjectsOf keys;
      };
    };

  # Upstream's aggregated roles, with the labels that add their rules to the
  # cluster's `view`, `edit`, and `admin` roles.
  aggregated =
    file:
    let
      role = scope.rbac.vendored file;
    in
    clusterRole role.metadata.name (lib.filterAttrs (
      label: _: lib.hasPrefix "rbac.authorization.k8s.io/" label
    ) role.metadata.labels) role.rules;

  reconcilers = [
    "kustomizeController"
    "helmController"
  ];
  clusterAdmin = !config.multiTenancy.enabled || config.multiTenancy.clusterAdmin;
in
{
  controllerRole =
    clusterRole "crd-controller" { }
      (scope.rbac.vendored ./rbac/clusterrole-crd-controller.json).rules;
  controllerRoleBinding = bindingTo {
    name = "crd-controller";
    role = self.controllerRole.out.name;
    keys = enabled;
  };

  viewRole = aggregated ./rbac/clusterrole-flux-view.json;
  editRole = aggregated ./rbac/clusterrole-flux-edit.json;

  # Without cluster-admin, the two controllers act only as the ServiceAccount
  # that a Kustomization or HelmRelease names.
  impersonatorRole =
    if !clusterAdmin then
      clusterRole "cluster-reconciler-impersonator" { } (
        scope.rbac.grant [
          (scope.rbac.core.serviceaccounts |> scope.rbac.allow [ "impersonate" ])
        ]
      )
    else
      null;

  # One name for both, so that turning multi-tenancy on replaces the binding to
  # cluster-admin. Under another name, the old one would stay until a prune.
  reconcilerRoleBinding = bindingTo {
    name = "cluster-reconciler";
    role = if clusterAdmin then "cluster-admin" else self.impersonatorRole.out.name;
    keys = reconcilers;
    needs = lib.optionalAttrs clusterAdmin {
      clusterAdmin = "kustomize-controller v1.10.3 and helm-controller v1.7.3 apply whatever manifests and charts your sources hold, of any kind and in any namespace. Set `multiTenancy.enabled = true`, without `multiTenancy.clusterAdmin`, to have them act as the ServiceAccount each object names instead.";
    };
  };
}
