+++
kind = "security"
packages = ["experimental/cdi"]
cve = ["CVE-2025-68121"]
+++
`cdi` now runs CDI v1.67.0 (was v1.66.1). Its images are built with Go 1.26, which fixes CVE-2025-68121 in the Go standard library that the v1.66 images carry. CDI v1.67.0 also stops the `cdi.kubevirt.io/storage.checkStaticVolume` annotation from skipping the permission check for a clone from another namespace, and no longer writes certificates to its log. The first deploy updates the operator, which then upgrades its operands, CRDs, and webhooks and restarts their pods once. Existing DataVolumes and their claims stay as they are. CDI refuses to downgrade, so going back to v1.66.1 means uninstalling CDI and installing it again.
