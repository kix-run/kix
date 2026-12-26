# The half of the swap fixture that must not notice the swap: loki-logs,
# which pushes every pod's log as tenant `team-a`, and Grafana, whose Loki
# data source reads `team-a` and `team-b`. Both take whatever answers
# `loki` in `logs`. Called with `packages` by common.nix.
{ packages }:
{ ref, ... }:
{
  instances.logs.loki-logs = {
    package = packages.experimental.loki-logs;
    deps.prometheus = ref.monitoring.prometheus-operator;
    config.settings.sinks.loki.tenant_id = "team-a";
  };

  instances.grafana = {
    grafana = {
      package = packages.grafana;
      deps.loki = ref.logs.loki;
      config.lokiDatasource.tenants = [
        "team-a"
        "team-b"
      ];
    };
    # Test values only.
    grafana-admin = {
      package = packages.secret;
      aliases = [ "grafanaAdmin" ];
      config.stringData = {
        admin-user = "admin";
        admin-password = "test-only";
      };
    };
  };
}
