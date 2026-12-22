# 2026-12-22 · `kix/packages/experimental/traefik` · The option reference gives the wrong default for `replicas` at availability `zone`.

The `defaultText` of `replicas` says "1, 2, 2, or 3" for the levels `none`, `pod`, `node`, and `zone`. The `default` beside it picks 2 at `zone`. A reader who plans for three replicas in three zones gets two.
