+++
kind = "added"
library = ["kix.contracts.experimental.gatewayApi"]
+++
Existing clusters and packages need no changes. When a package requires a newer Gateway API version or additional CRD kinds, package authors can now pass `previous = { id = "K0001"; kinds = [ ... ]; minVersion = "..."; }` to `kix.contracts.experimental.gatewayApi.helpers.crdsFor` and `errorsFor`. In `previous`, `kinds` and `minVersion` are optional and default to the current `kinds` and `minVersion`. If a cluster's `gatewayApi` provider met the previous requirements and fails only the new ones, both helpers attach `previous.id` to the error (printed as `[K0001]`) so operators can find the upgrade steps in the changelog. Providers that already failed the previous requirements keep their original error. `traefik` now uses `previous` for `[K3665]`, with no change to its behavior.
