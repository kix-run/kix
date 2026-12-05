+++
kind = "added"
library = ["kix.contracts.experimental.gatewayApi"]
+++
Package authors can pass `previous = { id; kinds; minVersion; }` to `kix.contracts.experimental.gatewayApi.helpers.crdsFor` and `errorsFor` when a Gateway API implementation raises the Gateway API version or the kinds it needs. An error that only the new needs cause then starts with the change record's id, so a cluster whose Gateway API CRDs met the old needs is pointed at the record that says how to upgrade them. `kinds` and `minVersion` in `previous` default to the current values. `traefik` now uses it for `[K3665]`.
