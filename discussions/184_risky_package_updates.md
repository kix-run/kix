# 184: Risky package updates without a person as the gate

Status: built on the branch `bump-risky-updates`, 2026-12-04. Not yet run on GitHub.

## The question

The bump workflow moved n8n from 2.49.9 to 3.4.4 (pull request 457), a major
version with a database migration upstream calls one way. The pull request
looked like any other bump, and a maintainer labelled it `bump:needs-person`
by hand. The owner's direction: the process should handle a risky update
itself, with no person as the gate.

Five steps were proposed: (1) classify the risk, (2) test the upgrade and not
only the install, (3) write the upgrade steps for users, (4) have a second
agent review, (5) merge on evidence. An update is risky here when it crosses
a major version, when the new version writes stored data the old one cannot
read, or when it removes or renames something a user may have set.

## What the workflow already did

| Step | Before this change |
|---|---|
| 1 Classify | "Choose the model" sends a package that keeps data, vendors CRDs, or jumps a major version to Opus. The agent classifies through the change record kind: the brief defines `silent` with `touches-data = true` for a migration the old version cannot read. Nothing asked the agent to state the risk. |
| 2 Test the upgrade | Brief step 3 and 5, and the skill section "The upgrade deploy": deploy the old version, use it, write state, deploy the new one over it, check the state, test going back. |
| 3 Steps for users | The brief says a `silent` record tells users to back up, how to restore, and quotes upstream on going back. |
| 4 Second review | Nothing. |
| 5 Merge on evidence | `upgraded` already required a tested way back for a one-way migration, and `needs-decision` covered "a data migration you could not test going back from". `batch.py` merges every `upgraded` bump whose checks pass. |

The transcript of the real n8n run (run 47372678669, 21 minutes, $3.42)
confirms it. The agent created an owner, a credential, and a workflow on
2.49.9, took a `pg_dump`, upgraded, checked all three, went back two ways
(the old package on the migrated database, and a restore of the dump), and
wrote a `silent` record with the backup steps. The valkey 9.2.1 run (pull
request 424) did the same for a data file format change. Steps 1, 2, 3, and
5 were already being done. The pull request had no line that said so.

## The trials

Both ran on this machine with Opus, each in its own worktree and kind
cluster, with the workflow's brief plus the draft wording below.

**Trial 1, n8n 2.49.9 to 3.4.4** (replay from before pull request 457; 26
minutes). `upgraded`, `Risk: risky`, the same test as the real run. With the
draft sentence "give only steps you ran, or that upstream documents", it ran
the Migration Report on 2.49.9 before telling users to, and it found that
`pg_restore --clean` fails on the migrated database, so the record says to
drop and recreate the database first.

**Trial 2, metabase 0.63.19 to 0.65.7** (the package set back two major
versions, earlier records removed; 26 minutes). `upgraded`, `Risk: risky`.
It wrote a data source, a question, and a dashboard, upgraded, saw 0.63.19
refuse the migrated database, ran upstream's `migrate down`, and went back
with the data intact. It did not read the earlier bump in git history.

**Second review**, run three times by a fresh Opus agent that got only the
commits, the report, and upstream's sources (about 3 minutes and 100,000 to
115,000 tokens each):

| Reviewed | Verdict | What it found |
|---|---|---|
| Real n8n run (457) | agree | Two small text points: no setting named for two changed defaults, and 3.x was already stable from 3.4.1, so 3.4.4 is not its first stable release. |
| Trial 1, n8n | agree | The record names the Deployments `n8n` and `n8n-worker`, which is wrong for an instance with another name. GraphicsMagick removal not mentioned. |
| Trial 2, metabase | fix-text | The record did not say that Metabot now sends query results to the AI provider by default. Upstream has an advisory with a one-flag workaround that the `security` record lacked. |

No review found a wrong classification or a missing test. One in three found
a gap that hurts a user: data leaves the cluster after the upgrade and the
record did not say so. The metabase review was run again with the brief that
was built (`review.md`). It found the same gap on its own, corrected both
records, and committed, and the record and path checks still passed.

## Decision per step

1. **Classify: needed, simpler.** One line in the report, `Risk: routine` or
   `Risk: risky` with the reason. It shows the judgement in the pull request
   and tells the workflow whether to run the review.
2. **Test the upgrade: already there.** Three sentences in the brief say how
   the test gets harder for a risky update.
3. **Steps for users: already there, sharpened.** The record gives the steps
   in order, and only steps the agent ran or upstream documents.
4. **Second review: needed, simpler.** It runs only for a risky update. It
   corrects the text and commits. It sends the update to a person only when
   a record's kind is wrong or the report shows no upgrade test.
5. **Merge on evidence: already there.** `upgraded` now spells out what the
   test must have shown. A risky update that passes merges with the rest.

## What was built

- `.github/bump/brief.md`: a section "Risky updates", the `Risk:` line in the
  report, a definition of a passed upgrade test under `upgraded`, and "an
  upgrade test that failed or that you could not run" under `needs-decision`.
- `.github/bump/review.md`: the second agent's brief.
- `.github/workflows/bump-agent.yml`: after the first agent, when the outcome
  is `upgraded` and the report does not say `Risk: routine`, the same job
  runs the second agent (Opus, 20 minutes). A missing `Risk:` line counts as
  risky. Its commits pass through the same verify and publish jobs.
- `.claude/skills/package-authoring/SKILL.md`: the same rules for the state
  to write and the record's steps.

A risky update reaches a person only when the upgrade test failed or could
not run, when the second agent finds the kind wrong or the test missing, or
when the second agent did not finish.

## What was left out

- No label or hold for risky updates, and no change to `batch.py`.
- No per-package data checks and no test framework. In four runs the agent
  chose state that exercised the migration without one.
- No review of routine updates. The gaps found were in text that only a
  risky update has.
- The other reasons for a person stay (an image from a new repository, an
  unsupported upgrade path, an image with no arm64 build).

## Limits of the evidence

- Two trials and three reviews, all on Opus, all web applications on
  PostgreSQL. No operator, no package with CRDs, and no failing upgrade.
- The first run of `review.md` sent the metabase update to a person because
  the record also gave an untested second way back. That was too strict. The
  rule now asks for one tested way back, and has not been run again.
- The workflow step was tested with a stand-in for the agent only, and the
  pull request's cost line does not count the review.
