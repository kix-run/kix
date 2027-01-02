# Tests for the rules kix.monitor renders from its `alerts` argument, and for
# the `authorization` of its endpoint.

{
  lib,
  kixlib,
  mkCluster,
  prometheusStub,
  ...
}:

let
  # The PrometheusRule arguments kix.monitor builds for `alerts`.
  rulesOf = alerts: (partsOf { inherit alerts; }).prometheusRules;

  # The parts kix.monitor builds from `args`, with a prometheus stub whose
  # builders return the arguments they were given.
  partsOf =
    args:
    kixlib.monitor
      (
        {
          service = "metricsService";
        }
        // args
      )
      {
        inherit lib;
        self.metricsService = {
          kind = "Service";
          out.selector.app = "foo";
        };
        self.root = {
          kind = "Service";
        };
        config.metrics.enabled = true;
        scope = {
          instanceName = "foo";
          namespaceName = "foo";
        };
        prometheus.out = {
          mkServiceMonitor = _scope: args: args;
          mkPrometheusRule = _scope: args: args;
        };
      };
in
{
  # An alert rule is applied after the package's root and its workloads, so a
  # first deploy that stops before them leaves no rule.
  lib-monitor-alerts-come-after-the-programs =
    let
      cluster = mkCluster [
        {
          instances.monitoring.prometheus.package = prometheusStub;
          instances.ops.web.package = {
            meta.version = "test";
            build = [
              (
                { self, scope, ... }:
                {
                  settings = scope.mkResource {
                    apiVersion = "v1";
                    kind = "ConfigMap";
                    name = "web";
                  };
                  servers.main = scope.mkDeployment {
                    name = "web";
                    spec = {
                      selector.matchLabels = scope.selectorLabels;
                      template.spec.containers = [
                        {
                          name = "web";
                          image = "example.com/web:1";
                        }
                      ];
                    };
                  };
                  root = self.settings;
                }
              )
              (kixlib.alerts { alerts.WebDown.expr = "up == 0"; })
            ];
          };
        }
      ];
      rules = cluster.instances.ops.web.raw.prometheusRules;
      after = map (r: "${r.kind}/${r.name}") rules.extraDeps;
    in
    after == [
      "ConfigMap/web"
      "Deployment/web"
    ]
    || throw "alert rules come after: ${builtins.toJSON after}";

  # A package that builds its rules without kix.monitor and kix.alerts has no
  # such order. This package's rules watch programs of other packages.
  lib-monitor-alerts-only-known-packages-build-their-own-rules =
    let
      packages = ../../../packages;
      buildsRules =
        file:
        let
          text = builtins.readFile file;
        in
        lib.hasSuffix ".nix" (toString file)
        && builtins.replaceStrings [ "mkPrometheusRule scope" "mkVMRule scope" ] [ "" "" ] text != text;
      found = map (file: lib.removePrefix "${toString packages}/" (toString file)) (
        builtins.filter buildsRules (lib.filesystem.listFilesRecursive packages)
      );
    in
    found == [ "experimental/prometheus-default-rules/default.nix" ]
    || throw "these packages build alert rules themselves, so nothing applies the rules after the program they watch: ${toString found}. Use kix.monitor or kix.alerts.";

  # `authorization` is set on the primary endpoint only, and is absent when
  # it is not given.
  lib-monitor-authorization =
    let
      authorization.credentials = {
        name = "foo-metrics";
        key = "token";
      };
      endpointsOf = args: (partsOf args).serviceMonitor.spec.endpoints;
      endpoints = endpointsOf {
        inherit authorization;
        extraEndpoints = [ { port = "other"; } ];
      };
    in
    (
      (builtins.head endpoints).authorization == authorization
      && !(builtins.elemAt endpoints 1 ? authorization)
      && !(builtins.head (endpointsOf { }) ? authorization)
    )
    || throw "kix.monitor authorization: ${builtins.toJSON endpoints}";

  # severity defaults to warning; for and keep_firing_for pass through only
  # when given; the rule and its single group are named <instance>-alerts.
  lib-monitor-alerts-fields =
    let
      rules = rulesOf {
        FooDown = {
          expr = "up == 0";
          "for" = "10m";
          keep_firing_for = "5m";
          severity = "critical";
          summary = "Foo is down.";
        };
        FooSlow.expr = "foo > 1";
      };
      group = builtins.head rules.spec.groups;
      byAlert = lib.listToAttrs (map (r: lib.nameValuePair r.alert r) group.rules);
    in
    (
      rules.name == "foo-alerts"
      && group.name == "foo-alerts"
      && byAlert.FooDown."for" == "10m"
      && byAlert.FooDown.keep_firing_for == "5m"
      && byAlert.FooDown.labels.severity == "critical"
      && byAlert.FooDown.annotations.summary == "Foo is down."
      && byAlert.FooSlow.labels.severity == "warning"
      && !(byAlert.FooSlow ? "for")
      && !(byAlert.FooSlow ? keep_firing_for)
    )
    || throw "kix.monitor alerts: ${builtins.toJSON rules}";

  # kix.targetDownExpr holds when every target is down and when none is left.
  lib-monitor-target-down-expression =
    let
      selector = ''namespace="ops",service="web"'';
      exprs = [
        (kixlib.targetDownExpr { inherit selector; })
        (kixlib.targetDownExpr {
          inherit selector;
          by = [
            "namespace"
            "job"
          ];
        })
      ];
    in
    exprs == [
      ''sum by (namespace, service) (up{namespace="ops",service="web"}) == 0 or absent(up{namespace="ops",service="web"})''
      ''sum by (namespace, job) (up{namespace="ops",service="web"}) == 0 or absent(up{namespace="ops",service="web"})''
    ]
    || throw "kix.targetDownExpr: ${builtins.toJSON exprs}";

  # kix.reconcileErrorsAlert alerts on the share of failed reconciles with a
  # floor, scopes both counters to the selector, and groups by the given
  # labels and `controller`.
  lib-monitor-reconcile-errors-alert =
    let
      alert = kixlib.reconcileErrorsAlert {
        selector = ''namespace="ops",job="op"'';
        by = [
          "namespace"
          "job"
        ];
        operator = "Foo operator ops/op";
        summary = "The Foo operator fails to reconcile.";
        impact = "objects may drift";
        nextStep = "Read the operator log.";
      };
      errors = ''sum by (namespace, job, controller) (increase(controller_runtime_reconcile_errors_total{namespace="ops",job="op"}[30m]))'';
      reconciles = ''sum by (namespace, job, controller) (increase(controller_runtime_reconcile_total{namespace="ops",job="op"}[30m]))'';
    in
    (
      alert.expr == "${errors} / ${reconciles} > 0.1 and ${errors} > 2.5"
      && alert."for" == "15m"
      && alert.severity == "warning"
      && alert.summary == "The Foo operator fails to reconcile."
      &&
        alert.description
        == "The {{ $labels.controller }} controller of the Foo operator ops/op has failed {{ $value | humanizePercentage }} of its reconciles over the last 30 minutes, so objects may drift. Read the operator log."
    )
    || throw "kix.reconcileErrorsAlert: ${builtins.toJSON alert}";
}
