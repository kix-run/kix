# User-facing text

Claude Code loads this file together with `CLAUDE.md`. Other documents cite
these sections as `CLAUDE.md` § Copywriting / positioning and `CLAUDE.md` §
User-facing text.

## Copywriting / positioning

When editing homepage, README, pitch, or positioning copy, preserve strong
existing copy unless the user explicitly asks for a full rewrite. Prefer minimal
surgical edits over replacing concise positioning with explanatory prose.

For Kix public copy:

- Lead with: "Kix is a Kubernetes compiler."
- Keep "verifiable cluster artifact" as canonical language unless the user asks
  to test alternatives.
- Do not lead with "emits standard Kubernetes resources"; that is an
  interoperability reassurance, not the core pitch.
- Default flow is: define -> evaluate/check -> preview -> deploy.
- Local/pre-commit feedback comes before PR/CI feedback.
- Avoid sentence-ending "with confidence"; prefer "know what will happen before
  they change Kubernetes."

Before writing ANY prose (including code comments and docstrings), read
`CLAUDE.prose.md` for
Adam's accumulated writing corrections (no em dashes, banned words, AI-tell
constructions, messaging constraints). Add to it when he corrects style.

## User-facing text: writing messages

Text a person reads includes errors, warnings, and log lines in `cli/` and
`kix/`, docs pages, skills, and change records in `changes/`. Before you
open a pull request that adds or rewrites such text, follow the
`writing-messages` skill (`.claude/skills/writing-messages/SKILL.md`). It
gives approved messages to copy and the steps to write one. Its checks, run by
subagents, confirm that every claim is true in the code and that a reader with
no context knows what to do next. After the last edit, run the tests again,
because some tests check message text word for word.

For an important message, such as a refusal that stops a deploy or a build,
put it in the pull request description as it appears on screen, before and
after your change. A new message has only the after.
