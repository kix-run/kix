# 2026-12-05 · `kix/lib/rules/reliability.nix` · An `accept` entry matches a rule and a container, so it also covers a part of the finding that its reason does not mention.

`reliability.boundedResources` reports one finding for each container and
lists every missing setting in it. The descheduler, coredns, and
envoy-gateway-controller packages accept it because upstream sets no CPU
limit. When an instance also removes the memory limit
(`resources.limits.memory = null`), the same entry accepts the finding for
the missing memory limit too. `reliability.hasProbes` has the same gap: the
cert-manager controller's entry is written for its missing readiness probe,
and it would also cover a liveness probe that a later change removed.
