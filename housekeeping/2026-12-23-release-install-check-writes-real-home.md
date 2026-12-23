# The release skill's install check writes to the real home folder

The release skill's last check (`.claude/skills/release/SKILL.md`, "Confirm
the release") runs `curl -fsSL https://kix.run/install | KIX_VERSION=<version> sh`.
That installer writes the person's own `~/.local/share/kix/receipt.json`.

On 2026-12-23 the 0.14.1 release agent ran it with `KIX_INSTALL_DIR` set to a
scratch folder. The receipt's `link` then named the scratch copy, and the
receipt no longer described the Kix in `~/.local/bin`. The receipt had to be
written back by hand.

The installer honours `HOME` and `XDG_DATA_HOME` (`data_dir` in
`cli/kix/src/installs.rs`; `web/scripts/test-install.sh` already sets `HOME`).
The skill should run the check with both pointed at a new temporary folder,
for example `HOME=$(mktemp -d) XDG_DATA_HOME= sh`, and delete it afterwards.
