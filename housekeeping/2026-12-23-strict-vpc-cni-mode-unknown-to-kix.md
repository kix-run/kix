# 2026-12-23 · `kix/lib/flavors/eks.nix` · Kix has no setting for the VPC CNI's `strict` mode, so it reports a start-up window that is closed and does not say which policies are missing.

In `strict` mode a pod without a NetworkPolicy has no traffic at all. Measured
on a live cluster: 0 of 12 new pods could connect before their policy applied,
against 12 of 12 in `standard` mode. Kix still reports `pod-start-egress-open`.
It writes no policies in `kube-system`, so the user must write them for
CoreDNS, the EBS CSI controller, and other platform pods first. Three policies
were enough on the test cluster. The docs only say that `strict` mode blocks
such pods.
