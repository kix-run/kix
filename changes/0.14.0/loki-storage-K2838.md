+++
kind = "error"
packages = ["experimental/loki"]
id = "K2838"
permanent = true
+++
The `storage` dependency of `loki` is now optional to Kix, because several replicas take a claim per pod instead. Kix therefore no longer adds a `persistent-volume-claim` instance from `availablePackages` for Loki, and no longer switches on a `storage` instance declared with `optional = true`. A one-replica instance without a bound `storage` dependency now fails the build with `[K2838]`. Declare the claim as an instance in Loki's namespace and set `deps.storage = ref.<namespace>.<claim>` on the `loki` instance. If Kix created the claim before, declare it under the name it had (by default `persistent-volume-claim`) so it keeps its data. Instances that declare their claim, and `kix.modules.experimental.monitoring`, are not affected.
