+++
kind = "silent"
packages = ["experimental/betterdb", "experimental/vaultwarden"]
+++
If a proxy or a CDN with a public address is in front of a Gateway that serves `betterdb` or `vaultwarden`, set `env.TRUST_PROXY` for `betterdb` and `env.IP_HEADER_TRUSTED_PROXIES` for `vaultwarden` to the proxy's addresses together with the private ranges of the cluster. Otherwise both take the address of the proxy for the address of every visitor. `betterdb` behind a Gateway now takes the visitor's address from the end of the X-Forwarded-For header, and `vaultwarden` reads that header, which every controller sets. The pods restart once.
