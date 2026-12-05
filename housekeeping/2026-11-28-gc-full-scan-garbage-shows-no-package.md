# 2026-11-28 · `cli/kix-cli/src/commands/gc/plan.rs` · `kix gc --full-scan` names no package for garbage this Kix wrote.

`judge_hard` takes a garbage object's package from its live `kix.run/package` note unless the object is a package instance record. Kix no longer sends that note, so garbage written by this Kix shows no package, and only objects an older Kix wrote still show one.

The kept-orphans revision names objects but no package instance, so nothing gc reads today holds the package of such an object. A fix needs the revision (or the record) to keep it.

Decision required from Adam: record the instance on each kept-orphans entry (an additive field on the revision), or split the kept-orphans list into one revision per instance.
