+++
kind = "security"
packages = ["experimental/vaultwarden"]
workaround = "Set the vaultwarden options image.tag to 1.38.0-alpine and image.digest to sha256:2a74f1a9c84a5c51a516e506628b0ceadc4b86d59612857a724f4a0f91aa9707. This migrates the database too, so back it up first, as the breaking change for Vaultwarden 1.38.0 describes."
+++
`vaultwarden` now runs Vaultwarden 1.38.0 instead of 1.37.5. This release fixes two security issues that upstream rates medium: GHSA-mjm7-vhfm-hjp7 (role changes in the admin panel) and GHSA-9f85-5g8x-mrr8 (enrollment in account recovery). Neither has a CVE id yet, and upstream has not published the details. Bitwarden clients from 2026.12.0 need this release. The first deploy after you upgrade restarts the Vaultwarden pod once and migrates its database, so follow the backup steps in the breaking change for Vaultwarden 1.38.0 first.
