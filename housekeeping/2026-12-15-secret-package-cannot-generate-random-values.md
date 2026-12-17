# 2026-12-15 · `kix/packages/stable/secret` · A package that needs an internal random token makes the user create and encrypt one.

`experimental/datadog-agent` needs a token of at least 32 characters that
its node agents and its Cluster Agent share. Nobody outside the instance
reads the token, yet the package takes it as the `clusterAgentToken`
secret dependency, because `secret` accepts only `stringData` or a SOPS
`source`. Each cluster author has to generate a random string, encrypt it
to the cluster's keys, and wire a second instance.

The Datadog Operator can generate the token itself, but then it keeps a
copy in the DatadogAgent's status, which Kix shows unredacted
(`2026-12-15-custom-resource-status-secrets-are-not-redacted.md`), so the
package names a Secret instead.

A way to ask for a random value that Kix creates once in the cluster and
then leaves alone (a `secret` mode, or a helper a package calls) would
remove the dependency. Other packages with internal-only shared keys
would use it too.
