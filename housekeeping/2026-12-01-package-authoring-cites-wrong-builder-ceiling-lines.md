# 2026-12-01 · `.claude/skills/package-authoring/SKILL.md` · The skill cites `kix/lib/scope/builders.nix:231-285` for builder ceilings, and those lines hold cloud identity helpers.

Line 218 of the skill sends the reader to that range for the `availability.max` ceiling of a workload builder. The ceiling code is in `sealWorkload` and `workloadCeilingOf`, several hundred lines further down. The range was already wrong before 2026-12-01, so an author who follows it reads unrelated code.
