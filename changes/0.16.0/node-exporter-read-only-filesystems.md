+++
kind = "fixed"
packages = ["node-exporter"]
+++

The disk alerts of `node-exporter` leave out read-only filesystems, which can be full for good, and the exporter leaves out `erofs`, the read-only image format of some node operating systems. The pods restart once with this update.
