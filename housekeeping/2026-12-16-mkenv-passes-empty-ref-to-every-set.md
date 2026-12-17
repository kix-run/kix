# 2026-12-16 · `kix/lib/env.nix` · `mkEnv` calls every namespace set with `ref = { }`, which no set can use.

`processSet` calls `setFn { ref = { }; inherit env; }`. The value is always empty, so a set function that reads `ref.<ns>.<name>` gets an attribute error instead of a reference. The argument looks like a feature and is dead. Either drop it or give it the real reference set.
