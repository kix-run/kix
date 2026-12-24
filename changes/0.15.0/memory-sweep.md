+++
kind = "fixed"
+++
Kix needs less memory on clusters with many objects. On a test cluster with about 2,400 objects, the operator now settles below 300 MiB, where it used to grow with every repair and passed 3 GiB. `kix plan` and `kix deploy` need about 20% less, `kix plan --read-only`, `kix diff`, and `kix snapshot` 30% to 45% less, and `kix graph` about half as much.
