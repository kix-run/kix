+++
kind = "silent"
packages = ["victoria-metrics-operator"]
+++
Operator v0.76.0 in `victoria-metrics-operator` removes two settings upstream. It rejects a VMCluster or VMSingle that still sets `vmBackup.acceptEULA`, so set `spec.license.acceptEULA: true` in its place before you upgrade. A VTAgent that uses the operator's default image now runs VictoriaTraces v0.13.0, which sends spans as OTLP. Change each of its `spec.remoteWrite[].url` from `/insert/native` to an OTLP traces endpoint such as `/insert/opentelemetry/v1/traces`, or vtagent fails to write.
