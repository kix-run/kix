+++
kind = "fixed"
packages = ["experimental/stackgres-operator"]
+++

The StackGres operator no longer asks Grafana for its dashboards. Only StackGres's web console uses the answer, and this package does not run the console. The operator still asked in a cluster where StackGres came from its Helm chart with `grafana.autoEmbed: true`, because it keeps each setting in the live SGConfig that Kix does not set. Kix now sets it to `false`. Dashboards that are already in Grafana stay there. With this update the operator restarts once. The databases do not.
