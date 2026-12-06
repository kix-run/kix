# 2026-10-04 · `kix/packages/tempo` · Nobody has seen Tempo's retention delete a block.

`clusters/test-tempo.nix` sets a 72-hour retention, and no test run has lasted that long. Deploy with a retention of an hour or less, push one span, and check that the block leaves the S3 store.

Confirmed on kind, 2026-12-05: the span round trip works. On `test-tempo` (Tempo 3.1.1), a span posted to the `tempo-otlp` Service on port 4318 came back from `/api/v2/traces/<id>` on port 3200, directly and through Grafana's `tempo` datasource proxy, and it survived a restart of `tempo-0`. On `test-tempo-generator`, three spans pushed to port 4318 gave `traces_spanmetrics_calls_total`, `_latency_*`, and `_size_total` series for the service in vmselect.
