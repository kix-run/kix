+++
kind = "error"
packages = ["experimental/volsync"]
id = "K4469"
permanent = true
+++

`volsync.out.mkReplicationSource` stops with an error when `extraSpec.restic.retain` is not set. VolSync without it keeps only the newest snapshot, so each backup deleted the one before. Set what to keep, such as `extraSpec.restic.retain = { daily = 7; weekly = 4; }`. To keep only the newest snapshot as before, set `extraSpec.restic.retain.last = "1"`.
