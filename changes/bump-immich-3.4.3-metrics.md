+++
kind = "fixed"
packages = ["experimental/immich"]
+++
`immich` metrics work again. Immich 3.4.2 answered every request to its metrics ports, 8081 and 8082, with `400 Bad Request` unless `IMMICH_HOST` was set, so a `prometheus` dependency scraped nothing. Immich 3.4.3, which the package now installs, serves the metrics again.
