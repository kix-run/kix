+++
kind = "fixed"
packages = ["experimental/loki", "experimental/loki-microservices"]
+++

Loki answers a repeated log or metric query from its cache (`query_range.cache_results`). Before, the cache served only queries about labels, series, volumes, and index statistics. Each cache now holds up to 50 MB instead of 100 MB, since there is one more of them. The Loki pods that run queries restart once with this update.
