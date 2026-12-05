# 2026-12-05 · `kix/packages/experimental/tailscale/builders.nix` · `mkBackendPolicy` puts the policy in the caller's namespace, not the Service's.

`backendPolicy` builds the policy with `consumerScope.mkResource`, so a Service from another namespace gets a policy in the calling instance's namespace. A NetworkPolicy selects pods only in its own namespace, so that policy selects none of the Service's pods, and Tailscale proxies cannot reach them under default deny. Check 12 does not report it, because the policy carries `kix.run/derived`.
