+++
kind = "changed"
packages = ["experimental/loki"]
+++
`loki` refuses query times outside `1970-01-01T00:00:00Z` to `2262-01-01T00:00:00Z` with a 400 error. Before, a time before 1970 was accepted, and a time after 2262 read as a different time, so a query could cover the wrong range. Check the times your queries send. A fractional time is read as seconds, so a time in milliseconds such as `1700000000000.5` is refused.
