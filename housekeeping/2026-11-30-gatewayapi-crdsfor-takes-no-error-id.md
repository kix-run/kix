# 2026-11-30 · `kix/contracts/experimental/gatewayApi.nix` · `crdsFor` cannot attach a change record's id to its refusals.

When a Gateway API implementation raises its `minVersion` or adds a kind, the
refusal of a provider that worked before needs an `error` record id. `crdsFor`
and `errorsFor` take no `id`, so `kix/packages/experimental/traefik/default.nix`
calls `errorsFor` twice (old and new requirements) and adds `K3665` itself.
Every implementation that raises its needs will copy that pattern.
