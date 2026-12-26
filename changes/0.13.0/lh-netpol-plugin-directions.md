+++
kind = "silent"
+++
On a platform cluster with `consumers` and `networkPolicy.directions = "egress"`, set `networkPolicy.directions = "both"` (which enforces ingress across every workload) if you still want to restrict granted `Service` pods to consumer namespaces. Kix no longer generates consumer ingress policies (`kix-consumer-<consumer>-<instance>`) when `networkPolicy.directions` is `"egress"`, so any pod can reach those `Service` pods after upgrading. Previously, Kix still created ingress policies for granted `Service`s even though ingress enforcement was turned off.
