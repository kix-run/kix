+++
kind = "note"
packages = ["valkey"]
+++
The first deploy after the upgrade restarts every pod of each `valkey` once, because its scripts changed. A standalone `valkey` is down while its pod restarts. With Sentinel, the pods of this one restart still stop the old way, so it can still leave two primaries. After the deploy, check that one pod is the primary: run `valkey-cli ROLE` in the `valkey` container of each pod, or look for the alert `ValkeyPrimaryCount`. If two pods answer `master`, delete the one that Sentinel does not name (`valkey-cli -p 26379 --user sentinel-admin SENTINEL GET-PRIMARY-ADDR-BY-NAME primary`), and it comes back as a replica.
