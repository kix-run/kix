# 2026-12-31 · `scripts/upgrade-package.py` · `read` does not mark a change that upstream calls "BACKWARD INCOMPATIBLE".

The `marked` pattern in `read` finds `!:` titles and the word "breaking"
only. The notes of clickhouse-operator 0.28.2 mark a change to template
namespaces with "BACKWARD INCOMPATIBLE", and the summary said "MARKED
breaking by upstream: 0". An agent that trusts that count can miss a change
that users must act on.
