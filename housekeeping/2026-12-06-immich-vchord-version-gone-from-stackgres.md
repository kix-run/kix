# 2026-12-06 · `kix/packages/experimental/immich` · The StackGres extension repository no longer offers vchord 0.5.3, so a new Immich database never starts.

The `immich` package requires the extension `vchord` at version 0.5.3
(`requiredExtensions` in `kix/packages/experimental/immich/default.nix`).
On a fresh `homelab-k3s` deploy on 2026-12-06, the StackGres operator
refused the SGCluster `data/postgres` in a loop with "Extension was not
found: vchord 0.5.3 (available 1.1.1)". It created no pods, and the deploy
timed out waiting for the condition `Bootstrapped`. Nothing about this is
specific to k3s, so `homelab-kind` likely fails the same way. Moving to
vchord 1.x needs a check of which VectorChord versions the packaged Immich
release supports, and of how StackGres upgrades the extension in an
existing database.
