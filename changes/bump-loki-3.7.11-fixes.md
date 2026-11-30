+++
kind = "fixed"
packages = ["experimental/loki"]
+++
`loki` 3.7.11 fixes four bugs. The pattern ingester retries a push that the server answers with 429 or a 5xx status. Before, it dropped a 429 without a retry, and Stop cancelled the pushes still buffered, so entries written during shutdown were lost. The compactor no longer leaks file descriptors when a compaction fails partway. A query worker reconnects at once after its query is canceled, without a backoff. A query that cannot be encoded fails alone, and its stream to the scheduler stays open.
