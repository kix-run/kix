# clusters/test-custom-resource-metrics.nix: kube-state-metrics reports
# whether custom resources are ready.
#
# cert-manager, a self-signed ClusterIssuer, a Certificate it signs, and
# kube-state-metrics, on a kind cluster of one node. After the deploy,
# /metrics of kube-state-metrics has `kix_custom_resource_ready` with the
# value 1 for the ClusterIssuer and the Certificate, and
# `certificate_not_after_timestamp_seconds` for the Certificate, which
# `customResources` adds to the same kind. A Certificate applied
# with kubectl whose `issuerRef` names no issuer gives 0. After
# `kubectl delete crd certificates.cert-manager.io`, the Certificate series
# end and every other series stays.
#
# Kind:     scripts/kind-for-test.sh custom-resource-metrics

{ kix, packages }:

kix.buildCluster {
  name = "test-custom-resource-metrics";
  specialArgs = { inherit packages kix; };
  modules = [
    kix.flavors.kind

    (
      {
        packages,
        ...
      }:
      {
        instances.cert-manager.cert-manager.package = packages.experimental.cert-manager;
        instances.cert-manager.selfsigned = {
          package = packages.experimental.cluster-issuer;
          config.spec.selfSigned = { };
        };

        instances.app.certificate.package = {
          meta.version = "test";
          build =
            {
              self,
              scope,
              certManager,
              selfsigned,
              ...
            }:
            {
              certificate = scope.mkCR certManager.out.crds.Certificate {
                name = "web";
                spec = {
                  secretName = "web-tls";
                  dnsNames = [ "web.example.com" ];
                  issuerRef = {
                    kind = "ClusterIssuer";
                    inherit (selfsigned.out) name;
                  };
                };
              };
              root = self.certificate;
            };
        };

        instances.monitoring.kube-state-metrics = {
          package = packages.kube-state-metrics;
          config.customResources."certificates.cert-manager.io" = {
            kind = "Certificate";
            version = "v1";
            metricNamePrefix = "certificate";
            labelsFromPath = {
              namespace = [
                "metadata"
                "namespace"
              ];
              name = [
                "metadata"
                "name"
              ];
            };
            metrics = [
              {
                name = "not_after_timestamp_seconds";
                help = "When the certificate ends, as a Unix time.";
                each = {
                  type = "Gauge";
                  gauge.path = [
                    "status"
                    "notAfter"
                  ];
                };
              }
            ];
          };
        };
      }
    )
  ];
}
