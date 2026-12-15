+++
kind = "added"
packages = ["experimental/infisical-operator"]
+++
`infisical-operator` now runs Infisical operator 0.11.22 instead of 0.11.20. The package adds the CRD for the new v1beta1 kind InfisicalDynamicSecretLease, which leases credentials from an Infisical dynamic secret and writes them to Kubernetes Secrets, and grants the operator the rules upstream gives it for that kind. The package has no builder for it yet, so set `metadata` on each target, or the operator copies the custom resource's labels and annotations onto the Secret. InfisicalStaticSecret templates can now read a secret's tag slugs as `.Tags`. The operator reads the objects 0.11.20 wrote, and the first deploy after you upgrade replaces the operator pod once. Before you go back to 0.11.20, delete each InfisicalDynamicSecretLease while 0.11.22 still runs, so the operator revokes its lease.
