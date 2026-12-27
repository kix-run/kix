# clusters/test-blackbox-exporter.nix: a blackbox exporter that Prometheus asks
# to probe two addresses that answer and one that does not.
#
# prometheus-operator, a Prometheus, and the exporter in `monitoring`, and an
# echo-server in `app`, under default deny with Cilium. The targets are inside
# the cluster, so the cluster file opens the way to them. After the deploy
# `probe_success` is 1 for `echo` and `apiserver` and 0 for `closed`, and
# `probe_ssl_earliest_cert_expiry` exists for `apiserver`, which is asked for a
# host name other than the one in its address. BlackboxProbeFailed fires for
# `closed` after 5 minutes.
#
# Kind:     scripts/kind-for-test.sh blackbox-exporter

{ kix, packages }:

let
  approvals = import ./approvals.nix;
in
kix.buildCluster {
  name = "test-blackbox-exporter";
  modules = [
    (approvals.cilium { })
    kix.flavors.kind
    (
      { ref, ... }:
      {
        # kind runs with the default CNI disabled, so the managed cilium
        # instance fills the cni role.
        cluster.roles.cni = {
          binding = "absent";
          provider = null;
        };
        instances.kube-system.cilium.package = packages.experimental.cilium;

        networkPolicy = {
          enable = true;
          platformIntents = {
            probe-targets = {
              namespace = "monitoring";
              podSelector."app.kubernetes.io/name" = "blackbox-exporter";
              egress = [
                { to = "all-pods"; }
                { to = "apiserver"; }
              ];
            };
            echo-from-probe = {
              namespace = "app";
              podSelector."app.kubernetes.io/name" = "echo";
              ingress = [ { from = "all-pods"; } ];
            };
          };
        };

        instances.app.echo.package = packages.echo-server;

        instances.monitoring = {
          prometheus-operator.package = packages.experimental.prometheus-operator;
          prometheus.package = packages.experimental.prometheus;
          blackbox-exporter = {
            package = packages.experimental.blackbox-exporter;
            deps.prometheus = ref.monitoring.prometheus-operator;
            config = {
              metrics.interval = "15s";
              modules.apiserver = {
                prober = "http";
                http = {
                  preferred_ip_protocol = "ip4";
                  # The API server refuses a caller without a token.
                  valid_status_codes = [
                    200
                    401
                    403
                  ];
                  # The exporter's pod has no copy of the cluster's CA.
                  tls_config.insecure_skip_verify = true;
                };
              };
              probes = {
                echo.target = "http://echo.app.svc/";
                closed = {
                  target = "echo.app.svc:81";
                  module = "tcp_connect";
                };
                apiserver = {
                  target = "https://kubernetes.default.svc/version";
                  hostname = "kubernetes.default.svc.cluster.local";
                  module = "apiserver";
                };
              };
            };
          };
        };
      }
    )
  ];
}
