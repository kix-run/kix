# Tests for the prometheus-operator-ref package: which kinds its builders
# write, the names it changes for VictoriaMetrics, and that it installs
# nothing.
# Loaded by ../default.nix with the other files in this directory.

{
  lib,
  mkCluster,
  manifests,
  ofKind,
  byName,
  ...
}:

let
  operatorRef = import ../../../packages/experimental/prometheus-operator-ref;
  keys = (import ../../core/annotations.nix).keys;

  # A package that is scraped and alerts through `kix.monitor`, and one
  # PodMonitor with the fields that VictoriaMetrics spells differently.
  app =
    { kix, ... }:
    {
      meta.version = "test";
      options = { };
      build = [
        (
          {
            self,
            scope,
            prometheus,
            ...
          }:
          {
            deployment = scope.mkDeployment {
              name = "app";
              spec = {
                selector.matchLabels = scope.selectorLabels;
                template.spec.containers = [
                  {
                    name = "app";
                    image = "registry.example.com/app:1";
                    ports = [ (kix.port "metrics" 9100) ];
                  }
                ];
              };
            };
            service =
              self.deployment
              |> kix.service.fromWorkload {
                name = "app";
                ports = [
                  {
                    name = "metrics";
                    port = 9100;
                    targetPort = "metrics";
                  }
                ];
              }
              |> scope.mkResource;
            podMonitor = prometheus.out.mkPodMonitor scope {
              name = "app-pods";
              spec = {
                selector.matchLabels = scope.selectorLabels;
                attachMetadata.node = true;
                podMetricsEndpoints = [
                  {
                    port = "metrics";
                    relabelings = [ { action = "labeldrop"; } ];
                    metricRelabelings = [ { action = "keep"; } ];
                    followRedirects = true;
                  }
                ];
              };
            };
            root = {
              resource = self.service;
              requires = [ self.podMonitor ];
            };
          }
        )
        (kix.monitor {
          service = "service";
          port = "metrics";
          alerts.AppDown = {
            expr = "up == 0";
            severity = "warning";
            summary = "Down.";
            description = "Down.";
          };
        })
      ];
    };

  msFor =
    config:
    manifests (mkCluster [
      {
        instances.monitoring.operator = {
          package = operatorRef;
          inherit config;
        };
        instances.web.app.package = app;
      }
    ]);
  prometheus = msFor { };
  victoria = msFor { kinds = "victoria-metrics"; };

  countOf = ms: kind: builtins.length (ofKind kind ms);
  markersOf =
    ms:
    lib.sort lib.lessThan (
      builtins.filter (name: name != null) (
        map (m: m.metadata.annotations.${keys.crdKind} or null) (ofKind "PackageInstance" ms)
      )
    );
  show = builtins.toJSON;
in
{
  prometheus-operator-ref-kinds =
    (
      map (countOf prometheus) [
        "ServiceMonitor"
        "PodMonitor"
        "PrometheusRule"
      ] == [
        1
        1
        1
      ]
      &&
        markersOf prometheus == [
          "PodMonitor"
          "Probe"
          "PrometheusRule"
          "ServiceMonitor"
        ]
    )
    || throw "markers: ${show (markersOf prometheus)}";

  prometheus-operator-ref-victoria-metrics-kinds =
    (
      map (countOf victoria) [
        "VMServiceScrape"
        "VMPodScrape"
        "VMRule"
        "ServiceMonitor"
        "PodMonitor"
        "PrometheusRule"
      ] == [
        1
        1
        1
        0
        0
        0
      ]
      &&
        markersOf victoria == [
          "VMNodeScrape"
          "VMPodScrape"
          "VMProbe"
          "VMRule"
          "VMServiceScrape"
        ]
    )
    || throw "markers: ${show (markersOf victoria)}";

  # The same spec, with VictoriaMetrics' names for the fields that differ.
  prometheus-operator-ref-victoria-metrics-names =
    let
      spec = (byName "app-pods" (ofKind "VMPodScrape" victoria)).spec;
      upstream = (byName "app-pods" (ofKind "PodMonitor" prometheus)).spec;
    in
    (
      spec.attach_metadata.node
      && !(spec ? attachMetadata)
      && spec.selector == upstream.selector
      &&
        spec.podMetricsEndpoints == [
          {
            port = "metrics";
            relabelConfigs = [ { action = "labeldrop"; } ];
            metricRelabelConfigs = [ { action = "keep"; } ];
            follow_redirects = true;
          }
        ]
    )
    || throw "spec: ${show spec}";

  # The deploy waits for the CRDs. The instance itself writes nothing.
  prometheus-operator-ref-installs-nothing =
    let
      written = builtins.filter (
        m: (m.metadata.namespace or null) == "monitoring" && m.kind != "PackageInstance"
      ) victoria;
    in
    (written == [ ] && countOf victoria "CustomResourceDefinition" == 0)
    || throw "written: ${show (map (m: "${m.kind}/${m.metadata.name}") written)}";
}
