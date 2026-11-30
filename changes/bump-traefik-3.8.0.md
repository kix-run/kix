+++
kind = "security"
packages = ["experimental/traefik"]
cve = ["GHSA-3rh5-223h-cpwr", "GHSA-42x2-976f-ph52", "GHSA-9657-c2gv-wjpj"]
workaround = "Set the `traefik` instance's `image.tag` to `v3.7.20` and `image.digest` to `sha256:8301d6f60957a422f98918aacf2b01482abde3e74ead3719aabdb7c64045fe28`. Traefik 3.7.20 fixes the same three advisories."
+++
`traefik` now runs Traefik 3.8.0 instead of 3.7.19. This release fixes three advisories. GHSA-3rh5-223h-cpwr is a memory exhaustion in the Compress middleware's Brotli writer. GHSA-42x2-976f-ph52 is about provider credentials that appeared in debug logs and support dumps. GHSA-9657-c2gv-wjpj is about hosts with a trailing dot, which escaped the check for conflicting TLS options. The first deploy after you upgrade restarts the Traefik pods once. Traefik keeps no state, so going back to the previous Kix release redeploys Traefik 3.7.19, which serves the same Gateways and routes.
