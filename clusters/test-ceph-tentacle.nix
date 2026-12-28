# clusters/test-ceph-tentacle.nix: Ceph 20.2 on kind. See ceph-on-kind.nix.

import ./ceph-on-kind.nix {
  name = "ceph-tentacle";
  release = "20.2";
}
