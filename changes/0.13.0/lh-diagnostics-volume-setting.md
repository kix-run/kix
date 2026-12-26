+++
kind = "error"
id = "K4515"
library = ["scorecard.levels", "scorecard.exceptions", "kix.rules"]
remove-in = "0.14"
removed = true
+++
Remove `reliability.volumeHasSource` from `scorecard.levels`, `scorecard.exceptions`, and any custom rule set built from `kix.rules`. Kix replaced that scorecard rule with the always-on validation check `validation.volumeHasSource`, which cannot be disabled or reconfigured. Referencing `reliability.volumeHasSource` in `scorecard.levels` or `scorecard.exceptions` now fails the build with `[K4515]`, and reading `kix.rules.reliability.volumeHasSource` fails with `attribute 'volumeHasSource' missing`.
