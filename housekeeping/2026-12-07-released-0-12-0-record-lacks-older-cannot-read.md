# 2026-12-07 · `changes/0.12.0/imports-and-gc-package.md` · `kix upgrade` across 0.12.0 does not list the revision format 3 record first.

The record that makes older Kix unable to read 0.12.0 revisions predates the `older-cannot-read` field, and shipped records may not change, so the published `kix-0.12.0-changes.json` lacks the flag. A project that upgrades from 0.11 or older still sees it as one note among many.

Decision required from Adam: leave it, or republish the 0.12.0 changes asset with the flag set (and allow that one field to change on shipped records).
