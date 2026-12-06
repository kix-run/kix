# 2026-12-06 · `kix status` · With revisions it cannot read, `kix status` lists import markers as missing.

When a newer Kix has written revisions in a format this Kix cannot read, `kix status` warns and falls back to what it can read. It then lists every import marker, such as `PackageInstance.kix.run kube-system/dns-import`, as `missing` and tells the user to run `kix deploy` to restore them. Kix never writes markers to the cluster, so the advice is wrong, and deploying with the older Kix fails anyway. Seen on kind with Kix from main against revision format 3.
