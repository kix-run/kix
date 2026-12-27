# 2026-10-01 · `kix/packages/cluster-issuer` · The package has its own walk of a CRD schema, beside the one every custom resource gets.

`cluster-issuer` walks its ClusterIssuer spec against the `openAPIV3Schema`
of cert-manager's vendored CRD (`certManager.out.clusterIssuerSpecSchema`) and
refuses unknown fields, wrong types, and missing required fields. Check 29
(`kix/lib/eval/validate-schema.nix`) now does the first two for every custom
resource. The package's walk still reports required fields and names the
option in its messages. Sharing one walk between the two would remove about
sixty lines from the package.
