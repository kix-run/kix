# 2026-12-18 · `kix/contracts/experimental/gatewayApi.nix` · `helpers.crdsFor` always names the dependency `gatewayApi`.

`errorsFor` puts `dependency = "gatewayApi"` on every error. A package that takes the Gateway API contract under another name gets an error that names a dependency it does not have. The callers are traefik, envoy-gateway, and envoy-gateway-controller. The smtp and oidc helpers take `arg` for this.

The cleaner fix may be the open design question in `ROADMAP.md` ("Contract helpers cannot learn the name of their dependency"). If the resolver tells each dependency the name its consumer took it under, no helper needs a name parameter, and adding one here may be wasted work.
