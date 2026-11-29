+++
kind = "changed"
packages = ["experimental/gateway-api"]
+++
`gateway-api` now installs Gateway API v1.7.0. The CRDs keep the same API versions, so existing Gateways and routes keep working, and HTTPRoute rules accept `retry` in the standard channel. Upstream tests this release on Kubernetes 1.33 to 1.37. The package refuses a cluster whose `k8sVersion` is below 1.32, and warns when it is outside 1.33 to 1.37. Its safe-upgrades `ValidatingAdmissionPolicy` now refuses Gateway API CRDs older than v1.7.0, so deploying an older `gateway-api` fails its dry run. To go back, delete the `ValidatingAdmissionPolicyBinding` named `safe-upgrades.gateway.networking.k8s.io`, then deploy the older version.
