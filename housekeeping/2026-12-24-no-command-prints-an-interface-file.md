# 2026-12-24 · `cli/kix-cli` · No `kix` command prints the interface file a platform writes for a consumer.

`kix status` and the `[K8306]` errors tell people to copy the platform's
current interface file, and none of them says how to get it. It takes
`nix eval` on `legacyPackages.<system>.kixClusters.<platform>.activationIndex`
and `jq` on `interfaces.<consumer>` ("Platforms and consumers" in
`docs/src/content/docs/reference/cluster-configuration.mdx`). A project that
uses the nix builder also finds it in the `cluster-<platform>-activation`
output.
