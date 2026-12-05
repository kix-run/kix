# infisical-operator cannot use GCP ID token sign-in under egress enforcement

The `gcp-id-token` method of an InfisicalAuth reads an ID token from the GKE
metadata server at `169.254.169.254` on port 80. A `workloadIdentity` block
without `audience` (from operator 0.11.20) also reads the cluster's pool from
that server. The package's network intent in
`kix/packages/experimental/infisical-operator/default.nix` opens only TCP 443
to `world`, so a GKE cluster with `networkPolicy.enable` and egress enforced
blocks these sign-ins. GKE also asks for egress to `169.254.169.252` on port
988 when Workload Identity runs with network policy.

Not tested: the kind test cluster has no metadata server. The header says
nothing about this, and `egress.nix` checks only `address`.

Options: document a `networkPolicy.platformIntents` entry in the header, or
add an option that opens the metadata server ports when the cluster runs on
GKE.
