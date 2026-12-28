# 2026-12-28 · `clusters/test-rook-ceph.nix` · The update agents cannot test a Ceph upgrade.

The update job deploys each package to kind, but `clusters/test-rook-ceph.nix`
and `ROADMAP.md` say never to deploy Ceph to kind, because kind nodes share the
host's `/dev` and Ceph takes over disks. The cluster needs three virtual
machines, and the arm64 runner has no `/dev/kvm`. It also has no `.kind.json`,
so `scripts/kind-for-test.sh rook-ceph` stops with "no kind data" and does not
give the reason. Every bump of `ceph-cluster` or `rook-ceph-operator` therefore
ends without a test of the upgrade through Rook.

Decision required from the maintainers: where Ceph bumps are tested, such as a
runner that can start virtual machines.
