# 2026-11-10 · `kix/packages/experimental/immich` · Immich refuses a Redis server with TLS, so it cannot use ElastiCache with encryption in transit.

It calls `kix.contracts.redis.requirePlaintext`, because the package builds ioredis options without `tls`. Immich passes ioredis options through, so it can likely connect over TLS. Check the upstream client at the pinned release, then map `out.tls` onto it, as `n8n` does with `QUEUE_BULL_REDIS_TLS` and `harbor` with `rediss` URLs.
