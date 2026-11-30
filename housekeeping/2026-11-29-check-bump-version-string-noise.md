# 2026-11-29 · `scripts/check-bump.sh` · The review list names every Kix version string that matches the old package version.

The check greps the bare old version (`0.8.1`) across the repository. A Spegel bump from 0.8.1 therefore lists 16 lines to review, and 14 of them are Kix's own version in `cli/kix-core/` and `CLAUDE.prose.md`, not Spegel. Reviewers must read each one to rule it out. Search for the package's own pin, such as `release = "v0.8.1"`, or exclude `cli/` and `CLAUDE.prose.md`.
