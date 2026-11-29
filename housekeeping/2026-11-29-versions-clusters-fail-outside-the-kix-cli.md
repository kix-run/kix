# 2026-11-29 · `kix/lib/mkFlake.nix`, `setup-kix` · A cluster on a `[versions]` input other than `kix` works only through the `kix` command.

Field report kix-run/kix#398, section 4. Only `kix` replaces the input `kix` with a cluster's own input before it evaluates. Every other tool fails on these clusters:

- Plain `nix flake check` never passes in a project with two Kix libraries. `packages.<system>.cluster-<name>` and the checks of a cluster on another input fail during evaluation (`onItsLibrary` in `kix/lib/mkFlake.nix`).
- `nix ... --override-input kix <other input>` builds the clusters listed under `kix` with the other input's library, and no error appears. `onItsLibrary` compares store paths, and an override hides the original `kix`. Comparing `inputs.kix.narHash` with the `narHash` that `flake.lock` records for each input would detect this exactly.
- `nix ... --inputs-from . --override-input kix kix-stable` names the locked revision of `kix-stable` with no rebuilt flake reference. The current fix line still says `<locked-kix-stable-ref>`.
- setup-kix installs one version and sets `KIX_AUTO_INSTALL=0`. A job then refuses every cluster whose input locks another version. Kix has no command that lists or installs the versions a project's `flake.lock` pins (`kix doctor` prints them only as text for people).

Decision required from Adam: whether to support `[versions]` outside the `kix` command, and in which shape:
- (a) `kix self install` with no version installs every release the project pins (the `kix` input and each `[versions]` input). setup-kix calls it, and the signature check stays in Kix.
- (b) A Kix command prints the versions the project pins, and setup-kix runs `kix self install <version>` for each one.
- (c) setup-kix reads each input's tag from `flake.lock` with `jq`, and Kix stays as it is.

Fixing plain Nix is separate from these three. `packages` and `checks` would hold only the clusters of the library that evaluates, with `nix flake check` run once per input.
