# 2026-12-18 · `kix/packages/experimental/loki/tenants.nix` · Changing `tenants.enabled` on a `loki` instance without a bucket hides its logs, and nothing refuses it.

With tenants off Loki stores every line under the tenant `fake`; with them on it reads only the tenants a request names, and the reverse holds too. With a bucket, `bucket-guard.py` records the setting on the claim and refuses a change. Without one the package runs no init container, so a one-pod instance on its claim takes the change and its stored logs stop showing up.
