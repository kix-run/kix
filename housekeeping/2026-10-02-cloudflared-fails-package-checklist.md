# 2026-10-02 · `kix/packages/experimental/cloudflared` · cloudflared's `replicas` option accepts 0 or a negative number.

`replicas` is `types.int` (`default.nix`), and most packages use `types.ints.positive`. Changing the type refuses a value the package accepts today, so it needs an `error` change record with an id that the refusal prints, and the module system's type error cannot carry one. Either refuse `replicas < 1` with `scope.fail` and an id, or decide that 0 (a stopped connector) is a value users may set and document it.
