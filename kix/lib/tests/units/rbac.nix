# Tests for the check of the resource names Roles and ClusterRoles grant
# (eval/validate-rbac.nix, core/rbac-resources.nix), the subjects of a role
# set and the roles a package vendors with scope.rbac.vendored
# (vocab/rbac.nix), and the roles a Helm chart renders.

{
  lib,
  mkCluster,
  baseInstances,
  manifests,
  byName,
  evalFails,
  ...
}:

let
  rbac = import ../../vocab/rbac.nix { inherit lib; };
  validate = import ../../eval/validate.nix { inherit lib; };
  caught = import ../caught.nix { inherit lib; };
  inherit (rbac) group core sub;

  # Return the failures of the RBAC check for one ClusterRole with `rules`,
  # as text.
  roleFailures =
    rules:
    map validate.failureText (
      builtins.filter (f: f.rule == "validation.rbacResourceExists") (
        validate.crossResourceFailures {
          manifests = [
            {
              apiVersion = "rbac.authorization.k8s.io/v1";
              kind = "ClusterRole";
              metadata.name = "r";
              inherit rules;
            }
          ];
          identityHashes = [ null ];
          owners = [ null ];
        }
      )
    );

  expectText =
    needles: texts:
    let
      text = builtins.concatStringsSep "\n" texts;
    in
    texts != [ ] && builtins.all (n: lib.hasInfix n text) needles
    || throw "expected ${builtins.toJSON needles} in: ${text}";

  # A cluster with one package whose build returns `parts` (a function of
  # `scope` and `self`) in namespace infra.
  clusterWith =
    parts:
    mkCluster [
      baseInstances
      {
        instances.infra.roles.package = {
          meta.version = "test";
          build = { self, scope, ... }: parts { inherit self scope; };
        };
      }
    ];

  # A package part: one ClusterRole named `name` with `rules`.
  clusterRole =
    scope: name: rules:
    scope.mkClusterResource {
      apiVersion = "rbac.authorization.k8s.io/v1";
      kind = "ClusterRole";
      inherit name;
      extra.rules = rules;
    };

  roleCluster =
    rules:
    clusterWith (
      { self, scope }:
      {
        role = clusterRole scope "r" (rules scope);
        root = self.role;
      }
    );

  upstreamFile = ./rbac-vendored/rbac/clusterrole-upstream.json;
  validFile = ./rbac-vendored/rbac/clusterrole-valid.json;
  readJSON = file: builtins.fromJSON (builtins.readFile file);

  rbacWarnings =
    cluster:
    builtins.filter (w: w.rule == "library.upstreamRbacResourceUnknown") cluster.diagnostics.warnings;

  helm = import ../../helm.nix {
    inherit lib;
    readRender = _: [
      {
        apiVersion = "rbac.authorization.k8s.io/v1";
        kind = "ClusterRole";
        metadata.name = "chart-role";
        rules = [
          {
            apiGroups = [ "" ];
            resources = [ "nodes/logs" ];
            verbs = [ "get" ];
          }
        ];
      }
    ];
  };
  chartCluster = clusterWith (
    { scope, ... }:
    let
      resources = helm.importChart {
        chart = "/nix/store/00000000000000000000000000000000-chart";
        inherit scope;
      };
    in
    resources.mkParts { root = resources.get "ClusterRole" "chart-role"; }
  );

  # scope.rbac.vendored with `fail` caught, so a refusal returns
  # `{ thrown; }`.
  vendoredCaught = (caught.loadCaughtFull ../../vocab/rbac.nix { inherit lib; }).vendored;
  refusal =
    arg:
    let
      r = vendoredCaught arg;
    in
    if r ? thrown then r.thrown else throw "scope.rbac.vendored accepted ${toString arg}";
in
{
  # Wildcards, names the core group's functor takes, /finalizers on any
  # resource, impersonation and kubelet targets, and custom groups pass.
  rbac-real-names-pass =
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
    roleFailures rules == [ ]
    || throw "rbac: real names failed: ${builtins.toJSON (roleFailures rules)}";

  # A role set takes a ServiceAccount resource as a subject, and leaves a
  # subject written as Kubernetes has it unchanged.
  rbac-subject-is-a-service-account =
    let
      group = {
        kind = "Group";
        name = "system:authenticated";
        apiGroup = "rbac.authorization.k8s.io";
      };
      cluster = clusterWith (
        { self, scope }:
        {
          account = scope.mkResource {
            apiVersion = "v1";
            kind = "ServiceAccount";
            name = "reader";
          };
          roles = scope.rbac.mkRoleSet scope {
            subjects = [
              self.account
              group
            ];
            roles.reader = [ ];
          };
          root = self.roles.reader-binding;
        }
      );
      binding = byName "reader" (builtins.filter (m: m.kind == "RoleBinding") (manifests cluster));
    in
    binding.subjects == [
      {
        kind = "ServiceAccount";
        name = "reader";
        namespace = "infra";
      }
      group
    ]
    || throw "rbac subjects: ${builtins.toJSON binding.subjects}";

  rbac-misspelt-resource-is-refused =
    expectText [
      "[K5209] In ClusterRole r, 'deployment' is not a resource in API group 'apps'."
      "Fix: Use 'deployments' instead of 'deployment'."
    ] (roleFailures (group "apps" [ "deployment" ] |> (g: g.deployment) |> rbac.watch))
    && expectText [ "Use 'configmaps' instead of 'configmap'." ] (
      roleFailures (core "configmap" |> rbac.watch)
    );

  rbac-misspelt-subresource-is-refused = expectText [
    "In ClusterRole r, 'pods/logs' is invalid because 'pods' has no 'logs' subresource in the core API group."
    "'log'"
  ] (roleFailures (core.pods |> sub "logs" |> rbac.watch));

  rbac-resource-of-another-group-is-refused = expectText [
    "In ClusterRole r, 'deployments' is not a resource in the core API group."
    "'deployments' is in API group 'apps'."
  ] (roleFailures (core "deployments" |> rbac.watch));

  # reconcile adds a status rule, which a resource with no status
  # subresource does not have.
  rbac-reconcile-needs-a-status-subresource = expectText [ "'configmaps/status'" ] (
    roleFailures (core.configmaps |> rbac.reconcile)
  );

  # A rule written as a plain attribute set is checked like one built with
  # scope.rbac. A name passes when one of the rule's API groups has it.
  rbac-plain-rule-is-checked =
    expectText [ "[K5209] In ClusterRole r, 'cronjob' is not a resource in API group 'batch'." ]
      (roleFailures [
        {
          apiGroups = [ "batch" ];
          resources = [ "cronjob" ];
          verbs = [ "get" ];
        }
      ])
    &&
      roleFailures [
        {
          apiGroups = [
            ""
            "apps"
          ];
          resources = [
            "pods"
            "deployments"
          ];
          verbs = [ "get" ];
        }
      ] == [ ]
    && evalFails (
      roleCluster (_: [
        {
          apiGroups = [ "batch" ];
          resources = [ "cronjob" ];
          verbs = [ "get" ];
        }
      ])
    )
    && !(evalFails (
      roleCluster (_: [
        {
          apiGroups = [ "batch" ];
          resources = [ "cronjobs" ];
          verbs = [ "get" ];
        }
      ])
    ));

  # A vendored role with a name that does not exist renders unchanged, and
  # the cluster warns, naming the role and the file.
  rbac-vendored-role-warns =
    let
      cluster = roleCluster (scope: (scope.rbac.vendored upstreamFile).rules);
      rendered = byName "r" (manifests cluster);
      warnings = rbacWarnings cluster;
    in
    (
      rendered.rules == (readJSON upstreamFile).rules
      || throw "vendored rules changed: ${builtins.toJSON rendered.rules}"
    )
    && (
      builtins.length warnings == 1
      && expectText [
        "In ClusterRole r (instance infra/roles), 'cronjob' is not a resource in API group 'batch'."
        "rbac-vendored/rbac/clusterrole-upstream.json"
      ] (map (w: w.message) warnings)
      || throw "vendored role warnings: ${builtins.toJSON warnings}"
    );

  # A rule the package adds beside the vendored ones is still checked.
  rbac-vendored-role-checks-own-rules = evalFails (
    roleCluster (
      scope:
      (scope.rbac.vendored upstreamFile).rules
      ++ [
        {
          apiGroups = [ "" ];
          resources = [ "secret" ];
          verbs = [ "get" ];
        }
      ]
    )
  );

  # The marker on vendored names changes neither the manifests nor the
  # identity hashes that the RoleBinding's dependency annotation records.
  rbac-vendored-role-renders-like-plain =
    let
      bound =
        rules:
        clusterWith (
          { self, scope }:
          {
            roles = scope.rbac.mkClusterRoleSet scope {
              subjects = [
                {
                  kind = "ServiceAccount";
                  name = "sa";
                  namespace = "infra";
                }
              ];
              roles.valid = rules scope;
            };
            root = self.roles."valid-binding";
          }
        );
    in
    manifests (bound (scope: (scope.rbac.vendored validFile).rules))
    == manifests (bound (_: (readJSON validFile).rules));

  rbac-vendored-refuses-other-files =
    expectText
      [ "is not in an rbac/ directory next to a sources.txt file" ]
      [
        (refusal ./rbac-vendored/clusterrole-upstream.json)
      ]
    &&
      expectText
        [
          "refused rbac-vendored/rbac/clusterrole-unlisted.json because rbac/sources.txt does not list this role"
        ]
        [
          (refusal ./rbac-vendored/rbac/clusterrole-unlisted.json)
        ]
    && expectText [ "expects a file path" ] [ (refusal "rbac/clusterrole-upstream.json") ];

  # A chart's role renders unchanged, and the cluster warns.
  rbac-chart-role-warns =
    let
      rendered = byName "chart-role" (manifests chartCluster);
      warnings = rbacWarnings chartCluster;
    in
    (
      rendered.rules == [
        {
          apiGroups = [ "" ];
          resources = [ "nodes/logs" ];
          verbs = [ "get" ];
        }
      ]
    )
    && expectText [
      "In ClusterRole chart-role (instance infra/roles), 'nodes/logs' is invalid because 'nodes' has no 'logs' subresource in the core API group."
      "a Helm chart"
    ] (map (w: w.message) warnings)
    || throw "chart role: ${builtins.toJSON warnings}";
}
