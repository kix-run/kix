+++
kind = "fixed"
packages = ["valkey"]
+++
Restarting the pods of a `valkey` with Sentinel, as a deploy does when it changes them, no longer leaves two primaries or loses confirmed writes. A restarted pod could take an earlier primary for the current one, and the Service then sent writes to both. The next pod could also restart before the last one had all the data. Each pod now remembers the current primary on its data volume, hands its role over before it stops, and counts as ready only when it is in sync, so three pods take about a minute to restart instead of 20 seconds, and longer with much data. The package now needs Sentinel's `client-reconfig-script` for itself, so `sentinel.primarySettings` refuses it.
