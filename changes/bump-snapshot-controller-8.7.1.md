+++
kind = "security"
packages = ["experimental/snapshot-controller"]
cve = ["CVE-2026-97054", "CVE-2026-111943"]
+++
`snapshot-controller` now runs external-snapshotter 8.7.1 instead of 8.7.0. Version 8.7.1 is built with Go 1.26.11, which fixes CVE-2026-97054 and CVE-2026-111943, and it updates its Go dependencies, including grpc and golang.org/x/net. The CRDs, flags, and permissions do not change. The first deploy after you upgrade replaces the controller pod once, and the new controller keeps the VolumeSnapshots and VolumeSnapshotContents it finds. To go back, deploy the previous Kix version.
