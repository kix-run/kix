# 2026-11-29 · `kix/lib/eval/validate.nix` · A hand-written NetworkPolicy with the derived label skips check 12.

Check 12 skips every NetworkPolicy labelled `kix.run/derived: "true"`, and anyone can set that label. A package that writes the label on its own policy turns the check off with no review. The kix-migration skill (`.claude/skills/kix-migration/SKILL.md`, "Writing one of Kix's own annotations") shows `labels.${kix.keys.derived} = "true";` as an example of a key to write, which invites this.
