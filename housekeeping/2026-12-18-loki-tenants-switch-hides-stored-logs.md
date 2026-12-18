# 2026-12-18 · `kix/packages/experimental/loki/tenants.nix` · Changing `tenants.enabled` on a Loki that holds logs hides them, and nothing refuses it.

With tenants off Loki stores every line under the tenant `fake`; with them on it reads only the tenants a request names, and the reverse holds too. The package header says so, and the build accepts the change. `bucket-guard.py` already records `bucketFrom` on the claim; the setting could be recorded beside it and a change refused, as the guard refuses a changed `bucketFrom`.
