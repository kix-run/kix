+++
kind = "security"
packages = ["experimental/traefik"]
cve = ["GHSA-h422-c34x-hh7w", "GHSA-m3gr-xf9r-m4pm", "GHSA-mr26-95m4-7g93", "GHSA-wggr-xpvg-397w"]
workaround = "set the `traefik` instance's `image.tag` to `v3.8.2` and `image.digest` to `sha256:941d9c397e4e3a22376d0c7d188c441375f42ff6314330a67ab9ea5a21c32968`."
+++
`traefik` now runs Traefik 3.8.2 instead of 3.8.0. Traefik 3.8.1 fixes four advisories. GHSA-h422-c34x-hh7w is about entrypoint TLS options shared across routers, so that another provider's option with the same name could replace an mTLS option. GHSA-m3gr-xf9r-m4pm is about the file provider, which turned off client certificate checks when it could not read a CA file. GHSA-mr26-95m4-7g93 is about WASM plugin mounts that followed symbolic links out of the mounted folder. GHSA-wggr-xpvg-397w is about `crossProviderNamespaces: []`, which allowed every cross-provider reference instead of none. The package turns on neither the file provider nor plugins, so the last three apply only when you set them through `extraArgs`. Traefik 3.8.2 builds with Go 1.27.5 on Alpine 3.25. The first deploy after you upgrade restarts the Traefik pods once. Traefik keeps no state, so going back to the previous Kix release redeploys Traefik 3.8.0, which serves the same Gateways and routes.
