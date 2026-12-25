# Tests that the PackageInstance requires a package's monitor and rule
# objects by kind, VictoriaMetrics' own kinds as well as the Prometheus
# operator's: nothing else in the instance references them.
# Loaded by ../default.nix with the other files in this directory.

{ eval, mkCluster, ... }:

let
  crd = group: version: kind: plural: {
    inherit
      group
      version
      kind
      plural
      ;
    holdsData = false;
  };

  kinds = {
    ServiceMonitor = crd "monitoring.coreos.com" "v1" "ServiceMonitor" "servicemonitors";
    PodMonitor = crd "monitoring.coreos.com" "v1" "PodMonitor" "podmonitors";
    Probe = crd "monitoring.coreos.com" "v1" "Probe" "probes";
    ScrapeConfig = crd "monitoring.coreos.com" "v1alpha1" "ScrapeConfig" "scrapeconfigs";
    PrometheusRule = crd "monitoring.coreos.com" "v1" "PrometheusRule" "prometheusrules";
    VMServiceScrape = crd "operator.victoriametrics.com" "v1beta1" "VMServiceScrape" "vmservicescrapes";
    VMPodScrape = crd "operator.victoriametrics.com" "v1beta1" "VMPodScrape" "vmpodscrapes";
    VMProbe = crd "operator.victoriametrics.com" "v1beta1" "VMProbe" "vmprobes";
    VMStaticScrape = crd "operator.victoriametrics.com" "v1beta1" "VMStaticScrape" "vmstaticscrapes";
    VMNodeScrape = crd "operator.victoriametrics.com" "v1beta1" "VMNodeScrape" "vmnodescrapes";
    VMScrapeConfig = crd "operator.victoriametrics.com" "v1beta1" "VMScrapeConfig" "vmscrapeconfigs";
    VMRule = crd "operator.victoriametrics.com" "v1beta1" "VMRule" "vmrules";
  };

  cluster = mkCluster [
    {
      namespaces.platform = { };
      namespaces.x = { };
      instances.platform.monitoring-api = {
        package = eval.mkImport { crds = builtins.attrValues kinds; };
        aliases = [ "monitoringApi" ];
      };
      instances.x.app.package = {
        meta.version = "test";
        build =
          {
            self,
            scope,
            monitoringApi,
            ...
          }:
          builtins.mapAttrs (
            kind: _:
            scope.mkCR monitoringApi.out.crds.${kind} {
              name = "m";
              spec = { };
            }
          ) kinds
          // {
            main = scope.mkResource {
              apiVersion = "v1";
              kind = "ConfigMap";
              name = "main";
              data.key = "main";
            };
            root = self.main;
          };
      };
    }
  ];

  unreferenced = map (w: w.object.kind) (
    builtins.filter (
      w: w.rule == "library.unreferencedResource"
    ) cluster.instances.x.app._diagnostics.warnings
  );
in
{
  monitor-parts-required =
    unreferenced == [ ] || throw "unreferenced monitor objects: ${builtins.toJSON unreferenced}";
}
