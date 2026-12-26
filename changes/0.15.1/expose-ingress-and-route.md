+++
kind = "added"
library = ["kix.expose", "kix.options.ingress"]
packages = ["experimental/glitchtip"]
+++
One instance can now have an Ingress and an HTTPRoute at the same time, so a running application can move from an ingress controller to a Gateway while its DNS record stays in place. Wire both `deps.ingressNginx` and `deps.gateway`, and set `config.ingress.primary` to `"ingress"` or `"gateway"`. The primary object gives the application its URL, and external-dns publishes only its address. `self.exposure` has two new fields, `writesIngress` and `writesHTTPRoute`, for packages that protect a path on every route. The how-to "Expose a service with Gateway API" describes the move in three deploys. A Gateway ignores the annotations of ingress-nginx. Kix now warns (`library.accessLimitIngressOnly`) when an HTTPRoute that `kix.expose` writes has one of the six that limit who gets in: `auth-url`, `auth-type`, `auth-tls-secret`, `whitelist-source-range`, `allowlist-source-range`, or `denylist-source-range`. It does not check nginx snippets or ModSecurity rules.
