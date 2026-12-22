+++
kind = "added"
+++
`kix self verify` checks that installed versions of Kix still match their signed releases, and names each file that differs. Installs now keep the release's signed `SHA256SUMS` and archive for this check, and `kix self install` checks a version that is already installed instead of trusting it, with `--reinstall` to replace it. Versions installed before this release cannot be checked. `kix self install` uses them with a warning, and `kix self verify` fails for them. Run `kix self install --reinstall <version>` to replace them.
