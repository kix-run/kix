# 2026-12-05 · `kix/lib/eval/cluster.nix` · A change to diagnostics alone changes the Activation's `kix.run/built-via` annotation.

`kix.run/built-via` holds the store path of the build index
(`kix-activation-<cluster>.json`). The index names `kix-scorecard.json`, so
its path changes whenever the scorecard report does. Fixing a warning or
adding an `accept` entry to a package therefore changes an annotation on the
Activation, although no deployed workload differs. The Change kind check
then lists the Activation as a changed object, and the next deploy applies
the Activation again. Seen on `homelab-kind`: the manifests built before and
after accepted findings were added to the report differ in that one line.
