+++
kind = "fixed"
packages = ["experimental/clickhouse-cluster"]
+++
A `clickhouse-cluster` server that is busy, or that takes longer than 90 seconds to start, is no longer killed. The operator's own liveness probe expected an answer over HTTP within one second. The probe now checks only that the port is open, and a server has 10 minutes to start.
