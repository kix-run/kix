+++
kind = "silent"
packages = ["experimental/envoy-gateway-controller"]
+++
Envoy Gateway v1.10.1, which `envoy-gateway-controller` now runs, turns on its `DynamicResolverProtection` runtime flag by default. A `DynamicResolver` Backend can no longer route to loopback, unspecified, or cloud instance-metadata addresses, and Envoy answers such requests with a 503. Upstream calls this a breaking change. If a route needs one of those addresses, add `DynamicResolverProtection` to `runtimeFlags.disabled` in the instance's `settings`. A `DynamicResolver` route also answers 403 to a request that sends the host-rewrite header more than once. Cross-namespace telemetry `backendRefs` in an EnvoyProxy keep working without a ReferenceGrant and log a warning, because the new `PermissiveTelemetryReferenceGrant` flag is on by default. Clusters with no `DynamicResolver` Backend need no change.
