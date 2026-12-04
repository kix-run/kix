+++
kind = "changed"
library = ["kix.guardArgs"]
+++
Packages that already build on Kix 0.10 or later need no changes. Kix removed the `[K5396]` migration error for `kix.guardArgs`, which Kix 0.10 replaced with `kix.mergeArgs`. A call to `kix.guardArgs` now fails with `attribute 'guardArgs' missing`. Call `kix.mergeArgs` instead, and assign what it returns directly.
