# 2026-12-18 · `kix/lib/core/availability.nix` · The warning `library.availabilityUnverified` can no longer fire.

`resolve` raised it when an instance asked for more than an undeclared
substrate might give. `node` never exceeds an unknown substrate, and `zone`
without two declared zones now fails the build with [K8462], so the branch
is dead and the rule in `kix/lib/rules/registry.nix` names a warning nobody
sees. Removing it needs the registry's `removed` list and a change id, so a
cluster that sets `scorecard.levels."library.availabilityUnverified"` learns
why.
