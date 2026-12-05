# 2026-12-05 · `.github/workflows/docs-captures.yml` · A breaking change to the library is not checked against `kix-examples` until the docs pin moves or a release is cut.

Pull request 470 made `holdsData` required on every CRD a package declares. `how-to/composition/custom-resource-package.nix` in `kix-examples` declares two CRDs without it, so `kix check how-to-composition` failed with `[K0951]` from that merge on. No check on pull request 470 ran that example. The failure showed four pull requests later, when pull request 474 moved the `kix-examples` revision in `docs/flake.lock` and the Documentation captures job ran every capture.

The captures job runs for a pull request only when it changes a capture sidecar, the capture tool, the pinned `kix-examples` revision, or the version in `cli/Cargo.toml`. A pull request that changes the library, the CLI, or a package does not run it. The docs site build evaluates the snippets of the examples and does not build each example cluster. So an `error` change record can merge while the public examples no longer build with main, and the release pull request is where it is found.

`kix-examples` has no CI of its own. Its `flake.lock` followed a Kix commit from 2026-11-15 until `kix-examples` pull request 18 moved it.
