# 2026-12-22 · `kix/lib/core/resource.nix` · An object name of about 180 characters or more fails with an error about a store path.

Kubernetes allows most object names 253 characters. Kix names the store path of
an object `k8s-<kind>-<namespace>-<name>`, and Nix allows 211 characters for
that. A longer name stops the build with "is not a valid store path: name ...
must be no longer than 211 characters", which names no instance, option, or fix.
Seen with a KafkaTopic whose name was 209 characters. `kafka-topic` shortens its
object names to stay below the limit.
