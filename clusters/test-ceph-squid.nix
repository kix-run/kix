# clusters/test-ceph-squid.nix: Ceph 19.2 on kind. See ceph-on-kind.nix.

import ./ceph-on-kind.nix {
  name = "ceph-squid";
  release = "19.2";
}
