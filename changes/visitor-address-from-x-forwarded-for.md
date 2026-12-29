+++
kind = "changed"
packages = ["experimental/betterdb", "experimental/vaultwarden"]
+++

`vaultwarden` takes the visitor's address from X-Forwarded-For, the header that every controller sets. `betterdb` behind a Gateway takes it from the end of that header. The pods restart once. If a proxy or a CDN with a public address is in front of a Gateway, set `env.IP_HEADER_TRUSTED_PROXIES` for `vaultwarden` and `env.TRUST_PROXY` for `betterdb` to its addresses together with the private ranges of the cluster.
