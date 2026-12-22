+++
kind = "changed"
packages = ["experimental/external-secrets"]
+++
With External Secrets Operator v3.0.0, `external-secrets` no longer adds finalizers to the namespaces a ClusterExternalSecret selects, so deleting such a namespace no longer waits for the controller. The controller removes the finalizers that v2.15.0 added, including those left on namespaces that no ClusterExternalSecret selects any more. Its `ClusterRole` now grants `patch` on `namespaces` instead of `update`. A webhook pod now keeps serving for 10 seconds after Kubernetes starts to stop it, so writes of ExternalSecrets and stores do not fail while the webhook restarts. When an ExternalSecret's name is longer than 27 characters, a label or annotation you remove from `spec.target.template.metadata` is now also removed from the Secret. An ExternalSecret with `deletionPolicy: Delete` now deletes a Secret only when that Secret's controller owner reference names the ExternalSecret.
