# 2026-12-24 · `kix/packages/experimental/rocketchat/default.nix` · Rocket.Chat works out its bucket egress by hand, not with `kix.contracts.s3Bucket.helpers.worldPort`.

`outsideEgress` puts the bucket's port and the mail server's port in one
policy. It also does not refuse a bucket URL inside the cluster that no Kix
instance provides, so under enforced egress such a bucket gets no rule and
uploads fail at run time. `loki`, `loki-microservices`, `mariadb-cluster` and
`harbor` refuse it at build time through the helper. Moving Rocket.Chat to
the helper would add that refusal, a change in behaviour, so it was left out
of the refactor that added the helper.
