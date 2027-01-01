# Tests for the instance option `selectors` (kix/lib/eval/selectors.nix and
# scope/builders.nix), which sets the selector of single workloads.

{
  lib,
  mkCluster,
  evalFails,
  manifests,
  ofKind,
  ...
}:

let
  # A package with two workloads that differ only in a component label, a
  # Service on each, and a label of its own on the pods of `db`.
  package =
    { ... }:
    {
      meta.version = "test";
      build =
        {
          self,
          scope,
          kix,
          ...
        }:
        let
          labels = component: scope.selectorLabels // { "app.kubernetes.io/component" = component; };
          workload = component: port: extra: {
            name = "app-${component}";
            spec = {
              selector.matchLabels = labels component;
              template = {
                metadata.labels.tier = component;
                spec.containers = [
                  {
                    name = "main";
                    image = "registry.example.com/${component}:1.0.0";
                    ports = [
                      {
                        name = "main";
                        containerPort = port;
                      }
                    ];
                  }
                ];
              };
            }
            // extra;
          };
        in
        {
          web = scope.mkDeployment (workload "web" 8080 { replicas = 1; });
          db = scope.mkDaemonSet (workload "db" 5432 { });
          webService = scope.mkResource (kix.service.fromWorkload { name = "app-web"; } self.web);
          dbService = scope.mkResource (kix.service.fromWorkload { name = "app-db"; } self.db);
          root = {
            resource = self.web;
            requires = [
              self.db
              self.webService
              self.dbService
            ];
          };
        };
    };

  cluster =
    instance:
    mkCluster [
      {
        instances.apps.app = {
          inherit package;
        }
        // instance;
      }
    ];

  named =
    kind: name: c:
    lib.findFirst (m: m.metadata.name == name) (throw "no ${kind} ${name}") (ofKind kind (manifests c));

  live = {
    app = "database";
    tier = "old";
    "app.kubernetes.io/name" = "db";
  };
  kept = cluster { selectors."DaemonSet/app-db" = live; };
  db = named "DaemonSet" "app-db" kept;
  podLabels = db.spec.template.metadata.labels;

  refused =
    selectors:
    evalFails (cluster {
      inherit selectors;
    });
in
{
  # The workload, its pods, and the Service built from it all use the
  # instance's selector, also where the package sets the same label.
  workload-selectors-replace-the-packages-selector =
    (
      db.spec.selector.matchLabels == live
      && lib.getAttrs (builtins.attrNames live) podLabels == live
      && (named "Service" "app-db" kept).spec.selector == live
    )
    || throw "selector not used: ${builtins.toJSON db}";

  # Other objects of the package may select the pods by the package's own
  # labels, so those the instance does not set stay on the pods.
  workload-selectors-keep-the-packages-other-pod-labels =
    podLabels."app.kubernetes.io/component" == "db" && podLabels."app.kubernetes.io/instance" == "app";

  workload-selectors-leave-other-workloads-alone =
    named "Deployment" "app-web" kept == named "Deployment" "app-web" (cluster { })
    && named "Service" "app-web" kept == named "Service" "app-web" (cluster { });

  # Both an unknown name and the wrong kind for a known name are refused,
  # and so is an empty selector.
  workload-selectors-refuse-entries-without-a-workload =
    refused { "DaemonSet/other" = live; }
    && refused { "Deployment/app-db" = live; }
    && refused { app-db = live; }
    && refused { "DaemonSet/app-db" = { }; };

  # A workload from a Helm chart keeps the chart's selector, so an entry for
  # it would have no effect.
  workload-selectors-refuse-a-chart-workload =
    let
      helm = import ../../helm.nix {
        inherit lib;
        readRender = _: [
          {
            apiVersion = "apps/v1";
            kind = "Deployment";
            metadata.name = "web";
            spec = {
              selector.matchLabels.app = "web";
              template = {
                metadata.labels.app = "web";
                spec.containers = [
                  {
                    name = "main";
                    image = "registry.example.com/web:1.0.0";
                  }
                ];
              };
            };
          }
        ];
      };
      chart =
        selectors:
        mkCluster [
          {
            instances.apps.chart = {
              inherit selectors;
              package = {
                meta.version = "test";
                build =
                  { scope, ... }:
                  let
                    resources = helm.importChart {
                      inherit scope;
                      chart = "/nix/store/00000000000000000000000000000000-chart";
                      releaseName = "web";
                    };
                  in
                  resources.mkParts { root = resources.get "Deployment" "web"; };
              };
            };
          }
        ];
    in
    !(evalFails (chart { }))
    && evalFails (chart {
      "Deployment/web" = live;
    });

  # The entry wins over the selector of the whole instance.
  workload-selectors-win-over-selector-labels =
    let
      c = cluster {
        selectorLabels.app = "whole";
        selectors."DaemonSet/app-db" = live;
      };
    in
    (named "DaemonSet" "app-db" c).spec.selector.matchLabels == live
    &&
      (named "Deployment" "app-web" c).spec.selector.matchLabels == {
        app = "whole";
        "app.kubernetes.io/component" = "web";
      };
}
