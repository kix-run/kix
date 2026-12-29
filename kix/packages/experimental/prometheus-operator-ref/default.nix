# prometheus-operator-ref: scrape and alert through a Prometheus operator that
# this cluster definition does not install, such as one from a Helm chart, the
# platform, or another Kix cluster definition on the same Kubernetes cluster.
#
# Installs nothing. It refers to the operator's CustomResourceDefinitions and
# gives packages the builders that prometheus-operator and
# victoria-metrics-operator give. A deploy waits until each
# CustomResourceDefinition is established before it writes an object of its
# kind.
#
# Dependencies: none.
#
# Minimal instance:
#
#   instances.monitoring.prometheus-operator-ref.package =
#     packages.experimental.prometheus-operator-ref;
#
# `config.kinds` says which operator runs. With `"victoria-metrics"` the
# builders write VictoriaMetrics' own kinds: `mkServiceMonitor` a
# VMServiceScrape, `mkPodMonitor` a VMPodScrape, and `mkPrometheusRule` a
# VMRule. They take the same specs, and the fields that VictoriaMetrics spells
# differently are renamed. That suits a cluster with both operators, where a
# ServiceMonitor would be read twice, and one whose VictoriaMetrics operator
# does not convert the prometheus-operator kinds.
#
# Two operators in one cluster definition: an instance that installs an
# operator answers the `prometheus` alias too. Give this instance
# `aliases = [ ]` then, and name it in the `deps.prometheus` of the packages
# that should use it.
#
# `out`:
#   crds.<Kind>                  the handle of each kind, for `scope.mkCR`.
#   mkServiceMonitor, mkPodMonitor, mkPrometheusRule
#                                `scope: args:` builders, as `kix.monitor` and
#                                `kix.alerts` call them.
#   mkProbe                      the same for a Probe, with
#                                `kinds = "prometheus-operator"`.
#   mkVMServiceScrape, mkVMPodScrape, mkVMNodeScrape, mkVMRule, mkVMProbe
#                                builders for specs in VictoriaMetrics' own
#                                form, with `kinds = "victoria-metrics"`.
#   mkKubeletScrapes             scrapes every kubelet, for
#                                prometheus-default-rules, with
#                                `kinds = "victoria-metrics"`.
#
# Limits: Kix does not see which objects the operator selects. When it
# selects by label or by namespace, objects outside that selection are
# created and never read. With generated network policy, Kix does not know the
# pods that scrape, so allow them with a platform intent. VictoriaMetrics has
# no `enableHttp2` on an endpoint, and the API server refuses the object when
# a spec sets it.

{
  scope,
  lib,
}:

let
  inherit (import ../../stable/victoria-metrics-operator/kinds.nix) promCompatDefs vmCrdDefs;

  mkRef =
    group: extra: def:
    scope.mkCRDRef (
      {
        inherit group;
        inherit (def) kind plural version;
        # Monitoring configuration. The metrics are elsewhere.
        holdsData = false;
        usesAtLeast = _: { };
        # The operator runs outside this cluster definition.
        controller = null;
      }
      // extra
    );

  prometheusKinds = lib.mapAttrs (_: mkRef "monitoring.coreos.com" { }) (
    lib.filterAttrs (_: def: def.builder) promCompatDefs
  );

  # The operator reports a spec it cannot parse in `status.updateStatus` and
  # sets neither `Ready` nor `Available`.
  victoriaMetricsKinds =
    lib.mapAttrs
      (
        _:
        mkRef "operator.victoriametrics.com" {
          readiness = {
            path = "/status/updateStatus";
            notEquals = "failed";
          };
        }
      )
      {
        inherit (vmCrdDefs)
          vmServiceScrapes
          vmPodScrapes
          vmNodeScrapes
          vmRules
          vmProbes
          ;
      };

  inherit (import ../../stable/victoria-metrics-operator/monitor-fields.nix { inherit lib; })
    renameSpec
    renameEndpoint
    kubeletScrapes
    ;

  # Return a builder that takes the spec of a ServiceMonitor or PodMonitor and
  # writes `crd`. `endpoints` is the field that lists the endpoints.
  fromMonitor =
    crd: endpoints: consumerScope: args:
    crd.out.mkCR consumerScope (
      args
      // {
        spec = renameSpec args.spec // {
          ${endpoints} = map renameEndpoint args.spec.${endpoints};
        };
      }
    );
in
{
  meta = {
    description = "Scrape and alert through a Prometheus operator installed elsewhere";
    owner = "platform";
    # One operator serves the whole cluster, so consumers in any namespace
    # find it by name.
    scope = "cluster";
    defaultAliases = [ "prometheus" ];
  };

  options.kinds = lib.mkOption {
    type = lib.types.enum [
      "prometheus-operator"
      "victoria-metrics"
    ];
    default = "prometheus-operator";
    description = "The operator whose kinds the builders write: the Prometheus Operator (`monitoring.coreos.com`) or the VictoriaMetrics operator (`operator.victoriametrics.com`).";
  };

  build =
    { self, config, ... }:
    let
      native = config.kinds == "victoria-metrics";
    in
    {
      crds = if native then victoriaMetricsKinds else prometheusKinds;

      root = {
        resource = if native then self.crds.vmRules else self.crds.prometheusRules;
        requires = builtins.attrValues self.crds;
        out = {
          crds =
            if native then
              {
                VMServiceScrape = self.crds.vmServiceScrapes;
                VMPodScrape = self.crds.vmPodScrapes;
                VMNodeScrape = self.crds.vmNodeScrapes;
                VMRule = self.crds.vmRules;
                VMProbe = self.crds.vmProbes;
              }
            else
              {
                ServiceMonitor = self.crds.serviceMonitors;
                PodMonitor = self.crds.podMonitors;
                PrometheusRule = self.crds.prometheusRules;
                Probe = self.crds.probes;
              };
        }
        // (
          if native then
            {
              mkServiceMonitor = fromMonitor self.crds.vmServiceScrapes "endpoints";
              mkPodMonitor = fromMonitor self.crds.vmPodScrapes "podMetricsEndpoints";
              mkPrometheusRule = self.crds.vmRules.out.mkCR;
              mkVMServiceScrape = self.crds.vmServiceScrapes.out.mkCR;
              mkVMPodScrape = self.crds.vmPodScrapes.out.mkCR;
              mkVMNodeScrape = self.crds.vmNodeScrapes.out.mkCR;
              mkKubeletScrapes = kubeletScrapes self.crds.vmNodeScrapes.out.mkCR;
              mkVMRule = self.crds.vmRules.out.mkCR;
              mkVMProbe = self.crds.vmProbes.out.mkCR;
            }
          else
            {
              mkServiceMonitor = self.crds.serviceMonitors.out.mkCR;
              mkPodMonitor = self.crds.podMonitors.out.mkCR;
              mkPrometheusRule = self.crds.prometheusRules.out.mkCR;
              mkProbe = self.crds.probes.out.mkCR;
            }
        );
      };
    };
}
