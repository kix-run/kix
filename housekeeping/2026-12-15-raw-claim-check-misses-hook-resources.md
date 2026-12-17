# 2026-12-15 · `kix/lib/eval/instance.nix` · `_rawClaimCheck` misses PersistentVolumeClaims added by workload interceptors or instance processors.

Kix rejects any `PersistentVolumeClaim` outside an instance's `root` resource with `[K5880]`. However, `_rawClaimCheck` inspects only `_partResourcesFromParts` and skips `_scopeInjectedResources` and `processorResources`, so a claim added by a hook would pass evaluation. No built-in hook adds a `PersistentVolumeClaim` today. Checking `_scopeInjectedResources` and `processorResources` as well would close the gap.
