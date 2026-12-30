# clusters/test-otel-collector.nix: an OpenTelemetry Collector gateway and
# node agent under Cilium default-deny.
#
# - `gateway` runs in deployment mode with `events.enabled`, so it watches
#   Kubernetes Events at one replica, and forwards traces to `tempo`, a
#   kix.mkImport stand-in that publishes the OTLP endpoint fields
#   (`otlpGrpcUrl`, `otlpHttpUrl`, `tls`). It sends logs to `loki`, another
#   stand-in, and serves metrics for Prometheus (`prometheusExporter`).
# - `agent` runs in daemonset mode and forwards traces to the gateway's
#   `out.otlpGrpcUrl`, so the agent's egress to the gateway is derived.
# Both add the names of the sending pod (`kubernetesAttributes`), the gateway
# cluster-wide and the agent for its own namespace.
# prometheus-operator gives both a metrics port and a ServiceMonitor.
#
# Build:  kix build otel-collector
# Kind:   scripts/kind-for-test.sh otel-collector

{ kix, packages }:

let
  approvals = import ./approvals.nix;
in

kix.buildCluster {
  name = "test-otel-collector";
  modules = [
    (approvals.cilium { })
    kix.flavors.kind
    (
      { config, ref, ... }:
      {
        availablePackages = packages;
        networkPolicy.enable = true;

        # kind runs with the default CNI disabled, so the managed cilium
        # instance fills the cni role.
        cluster.roles.cni = {
          binding = "absent";
          provider = null;
        };
        instances.kube-system.cilium.package = packages.experimental.cilium;

        instances.monitoring.prometheus-operator.package = packages.experimental.prometheus-operator;

        instances.observability = {
          # A trace backend Kix does not manage, listening for OTLP. A
          # kix.mkImport carries no Service facts, so no egress from the
          # gateway to it is derived; on a real cluster the backend is a
          # Kix package, or the instance adds that egress.
          tempo.package = kix.mkImport {
            out = {
              otlpGrpcUrl = "http://tempo.observability.svc.${config.clusterDomain}:4317";
              otlpHttpUrl = "http://tempo.observability.svc.${config.clusterDomain}:4318";
              tls = false;
            };
          };

          loki.package = kix.mkImport {
            out.serviceUrl = "http://loki.observability.svc.${config.clusterDomain}:3100";
          };

          gateway = {
            package = packages.experimental.otel-collector;
            config = {
              events.enabled = true;
              kubernetesAttributes.enabled = true;
              prometheusExporter.enabled = true;
            };
            deps = {
              otlp = ref.observability.tempo;
              otlpLogs = ref.observability.loki;
            };
          };

          agent = {
            package = packages.experimental.otel-collector;
            config = {
              mode = "daemonset";
              kubernetesAttributes = {
                enabled = true;
                ownNamespaceOnly = true;
              };
            };
            deps.otlp = ref.observability.gateway;
          };
        };
      }
    )
  ];
}
