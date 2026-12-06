+++
kind = "added"
packages = ["experimental/infisical-operator"]
+++
`infisical-operator` accepts `spec.gcpIdToken.workloadIdentity` on an InfisicalAuth, from Infisical operator 0.11.20. With it, the operator signs in to Infisical as the Google service account that a Kubernetes service account names in its `iam.gke.io/gcp-service-account` annotation, instead of as its own service account. If you set `workloadIdentity` and later go back to an older `infisical-operator`, the older CRD drops the field the next time the InfisicalAuth is written, and the operator signs in as its own service account. Delete or change those InfisicalAuths before you go back.
