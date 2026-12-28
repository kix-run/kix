# clusters/test-ceph-umbrella.nix: Ceph 21.2 on kind. See ceph-on-kind.nix.

import ./ceph-on-kind.nix {
  name = "ceph-umbrella";
  release = "21.2";
}
