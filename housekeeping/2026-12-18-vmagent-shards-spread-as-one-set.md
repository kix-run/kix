# 2026-12-18 · `kix/packages/stable/victoria-metrics-agent` · With `shardCount` above one, the spread counts every shard's pods as one set.

The prometheus package spreads each shard apart (`additionalLabelSelectors =
"OnShard"`), but VMAgent's spread selector covers all shards, so it asks for
more nodes than the rule needs. Check which label the VictoriaMetrics operator
puts on each shard's pods and count per shard, as the prometheus package does.
