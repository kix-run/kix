# 2026-12-25 · `kix/packages/experimental/envoy-gateway-controller` · A deploy reports success when Envoy Gateway refuses a policy.

Envoy Gateway writes `Accepted=False` on a policy it does not apply, for
example when an older `ClientTrafficPolicy` already targets the same Gateway.
`kix deploy` still prints `Deploy complete`, so the client certificate check or
IP limit in that policy can be off without anyone noticing. The same is true of
an HTTPRoute that its Gateway refuses.

Kix does not wait because the package declares no readiness for these kinds, and
no readiness rule can describe them. A policy has one entry in
`status.ancestors` for each Gateway or listener, and a route has one in
`status.parents`. A `condition` rule reads only `status.conditions`. A `path`
rule needs a fixed position, and the position of `Accepted` changes: on kind
with Envoy Gateway 1.10.1, `Overridden` came first on one policy.

Decision required from the maintainers. The options are:

1. **A rule for a list of conditions**, such as
   `everyCondition = { in = "/status/ancestors"; type = "Accepted"; status = "True"; }`.
   It is ready when the list is not empty and every entry has the condition, and
   `failed` needs the same form, so that a refused policy stops the deploy at
   once. This changes the check in `kix/lib/core/kind-decl.nix` and the reader in
   `cli/kix/src/cluster/readiness/declared.rs`. It also covers routes and
   `BackendTLSPolicy`. An older CLI ignores a rule it cannot read, so there
   nothing changes.
2. **A Job in the `envoy-gateway` package** that reads the status of the
   package's own policies and fails when one is refused. Kix itself does not
   change. The Job needs an image, a Role, and network access to the API server,
   and it does not see the policies and routes that applications create.
3. **A CEL expression as a readiness rule.** It covers every shape of status, and
   needs a CEL engine in the CLI. Kix can no longer tell from the rule which
   value to quote when the wait fails.

Option 1 is the smallest change that also protects an application's own
`SecurityPolicy`.
