+++
kind = "changed"
packages = ["experimental/gateway-api"]
+++
`gateway-api` now installs Gateway API v1.7.0. Existing Gateways and routes work without changes because the CRDs serve the same API versions, and `HTTPRoute` rules now accept `retry` in the standard channel. The package requires `k8sVersion` 1.32 or newer and warns when `k8sVersion` is outside 1.33 to 1.37, the Kubernetes versions Gateway API tests v1.7.0 on. Its safe-upgrades `ValidatingAdmissionPolicy` blocks Gateway API CRDs older than v1.7.0; to downgrade later, delete the `ValidatingAdmissionPolicyBinding` named `safe-upgrades.gateway.networking.k8s.io`, then deploy the older version.
