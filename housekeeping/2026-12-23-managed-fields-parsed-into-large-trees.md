# 2026-12-23 · `cli/kix/src/cluster/inventory.rs` · The `managedFields` of live objects take almost half of the memory a listing needs.

Kix parses `fieldsV1` into a JSON tree of nested, mostly empty maps. For 2,393 live objects, the parsed listing takes 60 MiB, and 26 MiB of that is `fieldsV1`, although it is only 2.3 MB of the 7.7 MB of JSON. Kix reads one object's fields at a time, to check drift and ownership, but holds the trees of all objects until the plan is done. Every command that reads the cluster and the operator pay for it.
