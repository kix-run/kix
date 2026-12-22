+++
kind = "changed"
packages = ["experimental/gateway-api"]
+++
`gateway-api` now installs Gateway API v1.7.1 (was v1.7.0). In the standard channel, which this package installs, only the `gateway.networking.k8s.io/bundle-version` annotation on the CustomResourceDefinitions and the safe-upgrades policy changes, so existing Gateways and routes keep working. Upstream released v1.7.1 to fix a request smuggling issue in the experimental `ExternalAuth` filter (GHSA-mgfg-vvp2-32xf, no CVE), and states that clusters running only standard-channel CustomResourceDefinitions are not affected. If you installed the experimental channel yourself and use `ExternalAuth`, follow the steps in that advisory, because upgrading Gateway API alone does not fix the issue. To go back to v1.7.0, run `kix rollback` or deploy the previous Kix version.
