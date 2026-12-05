# 2026-10-04 · `kix/packages/tempo` · Nobody has seen the metrics generator's series reach vminsert, or retention delete a block.

`clusters/test-tempo-generator.nix` (metrics generator writing to VictoriaMetrics) deployed on kind on 2026-10-04, so the generator starts. Unchecked: the generator's series reaching vminsert, and the 72-hour retention deleting a block. Deploy with `--keep`, push one span, and query vmselect for a `traces_spanmetrics_*` series.

Confirmed on kind, 2026-12-05: the span round trip works. On `test-tempo` (Tempo 3.1.1), a span posted to the `tempo-otlp` Service on port 4318 came back from `/api/v2/traces/<id>` on port 3200, directly and through Grafana's `tempo` datasource proxy, and it survived a restart of `tempo-0`.
