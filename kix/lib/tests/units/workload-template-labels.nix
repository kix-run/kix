# Tests for the labels the workload builders put on a pod template. The
# builders start from the selector labels and add the labels the package sets
# on `spec.template.metadata.labels`, so the pods always match their own
# selector. A template label that gives a selector key another value fails.

{
  lib,
  mkCluster,
  manifests,
  ofKind,
  byName,
  evalFails,
  ...
}:

let
  helpers = import ../caught.nix { inherit lib; };

  podSpec = {
    containers = [
      {
        name = "main";
        image = "example/web:1";
        resources = {
          requests = {
            cpu = "10m";
            memory = "16Mi";
          };
          limits.memory = "64Mi";
        };
      }
    ];
  };

  # Return a package with one workload named `web`, built by `builder`.
  # `selector` and `templateLabels` are functions of the scope, and a null
  # `templateLabels` leaves the template without labels.
  workloadPackage =
    {
      builder ? "mkDeployment",
      selector ? (scope: scope.selectorLabels),
      templateLabels ? null,
    }:
    {
      meta.version = "test";
      build =
        { self, scope, ... }:
        {
          web = scope.${builder} {
            name = "web";
            spec = {
              selector.matchLabels = selector scope;
              template = {
                spec = podSpec;
              }
              // lib.optionalAttrs (templateLabels != null) {
                metadata.labels = templateLabels scope;
              };
            };
          };
          root = self.web;
        };
    };

  # Return a package with one Job named `web`. A null `selector` leaves
  # `spec.selector` unset.
  jobPackage =
    {
      selector ? null,
      templateLabels,
    }:
    {
      meta.version = "test";
      build =
        { self, scope, ... }:
        {
          web = scope.mkJob {
            name = "web";
            spec = {
              template = {
                metadata.labels = templateLabels;
                spec = podSpec // {
                  restartPolicy = "Never";
                };
              };
            }
            // lib.optionalAttrs (selector != null) {
              manualSelector = true;
              selector.matchLabels = selector;
            };
          };
          root = self.web;
        };
    };

  clusterOf = package: mkCluster [ { instances.apps.shop.package = package; } ];
  workloadOf = kind: package: byName "web" (ofKind kind (manifests (clusterOf package)));
  podLabelsOf = kind: package: (workloadOf kind package).spec.template.metadata.labels;

  defaults = {
    "app.kubernetes.io/name" = "shop";
    "app.kubernetes.io/instance" = "shop";
  };

  expect =
    what: expected: actual:
    actual == expected
    || throw "${what}: expected ${builtins.toJSON expected}, got ${builtins.toJSON actual}";

  # Run the check alone, for its text.
  checkText =
    selector: templateLabels:
    ((helpers.loadCaught ../../scope/validators.nix { inherit lib; }).mkValidators {
      namespaceName = "apps";
      fail = (helpers.caughtSentences ../../core/error.nix { inherit lib; }).failFor {
        instance = "apps/shop";
      };
      capabilities = { };
    }).checkSelectorSubset
      selector
      templateLabels
      "Deployment";
in
{
  # A template without labels gets the selector labels.
  workload-template-labels-default-to-selector = expect "pod labels" defaults (
    podLabelsOf "Deployment" (workloadPackage { })
  );

  # A label the package sets on the template adds to the selector labels.
  workload-template-labels-add-to-selector = expect "pod labels" (defaults // { team = "billing"; }) (
    podLabelsOf "Deployment" (workloadPackage {
      templateLabels = _: { team = "billing"; };
    })
  );

  # A DaemonSet and a StatefulSet merge the same way.
  workload-template-labels-add-to-selector-on-other-kinds =
    expect "pod labels"
      [
        (defaults // { team = "billing"; })
        (defaults // { team = "billing"; })
      ]
      (
        map
          (
            kind:
            podLabelsOf kind (workloadPackage {
              builder = "mk${kind}";
              templateLabels = _: { team = "billing"; };
            })
          )
          [
            "DaemonSet"
            "StatefulSet"
          ]
      );

  # A selector with upstream keys has no `app.kubernetes.io/name`, so the
  # template gets the instance name there, the selector labels, and the
  # package's own label.
  workload-template-labels-add-to-upstream-selector =
    expect "pod labels"
      {
        app = "shop-web";
        "app.kubernetes.io/name" = "shop";
        team = "billing";
      }
      (
        podLabelsOf "Deployment" (workloadPackage {
          selector = _: { app = "shop-web"; };
          templateLabels = _: { team = "billing"; };
        })
      );

  # A template label wins over the default `app.kubernetes.io/name` when the
  # selector does not use that key.
  workload-template-labels-own-name-wins =
    expect "pod labels"
      {
        app = "shop-web";
        "app.kubernetes.io/name" = "storefront";
      }
      (
        podLabelsOf "Deployment" (workloadPackage {
          selector = _: { app = "shop-web"; };
          templateLabels = _: { "app.kubernetes.io/name" = "storefront"; };
        })
      );

  # A template that repeats the selector labels renders the same Deployment
  # as one that sets only its own label.
  workload-template-labels-repeating-selector-renders-the-same =
    expect "Deployment"
      (workloadOf "Deployment" (workloadPackage {
        templateLabels = _: { team = "billing"; };
      }))
      (
        workloadOf "Deployment" (workloadPackage {
          templateLabels = scope: scope.selectorLabels // { team = "billing"; };
        })
      );

  # A template label that gives a selector key another value fails, because
  # the pods would not match their own selector.
  workload-template-labels-conflict-fails = evalFails (
    clusterOf (workloadPackage {
      templateLabels = _: { "app.kubernetes.io/instance" = "other"; };
    })
  );

  # The refusal names the key and says how to fix it.
  workload-template-labels-conflict-message =
    let
      result = checkText defaults (defaults // { "app.kubernetes.io/instance" = "other"; });
    in
    (
      result ? thrown
      && lib.hasInfix "value mismatch on key(s) app.kubernetes.io/instance" result.thrown
      && lib.hasInfix "Remove conflicting keys from spec.template.metadata.labels" result.thrown
    )
    || throw "unexpected check result: ${builtins.toJSON result}";

  # Labels that carry every selector label pass the check.
  workload-template-labels-superset-passes = expect "check result" null (
    checkText defaults (defaults // { team = "billing"; })
  );

  # A Job that sets a selector gets its labels under the template's own.
  workload-template-labels-job-adds-to-selector =
    expect "pod labels"
      {
        job = "shop-migrate";
        team = "billing";
      }
      (
        podLabelsOf "Job" (jobPackage {
          selector.job = "shop-migrate";
          templateLabels.team = "billing";
        })
      );

  # A Job without a selector keeps its template labels as written.
  workload-template-labels-job-without-selector-unchanged =
    expect "pod labels" { team = "billing"; }
      (
        podLabelsOf "Job" (jobPackage {
          templateLabels.team = "billing";
        })
      );

  # A Job template label that gives a selector key another value fails.
  workload-template-labels-job-conflict-fails = evalFails (
    clusterOf (jobPackage {
      selector.job = "shop-migrate";
      templateLabels.job = "other";
    })
  );
}
