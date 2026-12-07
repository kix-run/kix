+++
kind = "fixed"
+++
`kix upgrade --dry-run` no longer says the upgrade will stop for every config change in the range. A config change stops the upgrade only if your clusters use what it changes, and a dry run builds nothing, so it cannot tell which ones apply. It now says that, and says that behavior and data changes need review only if your clusters use what they change. `kix upgrade` and `kix upgrade --dry-run` now list changes to `kix` commands and flags under `Command changes (check scripts and CI)` instead of with the config changes, because they never make a build fail.
