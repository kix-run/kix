# 2026-12-17 · `scripts/check-bump.sh` · It lists a ROADMAP line that names the previous version as a leftover.

The datadog-agent bump keeps `ROADMAP.md` line 533 at "upgraded from Agent 7.86.1", a deliberate record of the previous version. The script prints it under "still appears" and passes, so every bump that cites its old version in ROADMAP gets the same note. Look at whether the script's `history` exclusions should cover ROADMAP lines that name the previous version.
