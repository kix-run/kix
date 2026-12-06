+++
kind = "changed"
packages = ["experimental/tailscale"]
+++
`tailscale` no longer renders the Role and RoleBinding `<instance>-proxies`, which let every proxy read and write every Secret in the operator's namespace. The 1.106 operator gives each Service, Ingress, Connector, and PeerRelay proxy a ServiceAccount and Role of its own, which grants access only to that proxy's Secrets. The `proxies` ServiceAccount stays, and the operator copies its image pull secrets onto the ServiceAccounts it creates. The operator's ClusterRole adds `update` on the finalizers of DNSConfig, ProxyGroup, Recorder, and Service, which clusters that enforce owner reference permissions, such as OpenShift, require. The CRDs add ProxyClass liveness and readiness probes for ProxyGroup proxies, PeerRelay `ipFamilyPolicy` and `ipFamilies`, and static endpoints in the Connector status.
