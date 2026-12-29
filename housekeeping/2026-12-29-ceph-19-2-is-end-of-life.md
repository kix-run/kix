# 2026-12-29 · `ceph-cluster` · The package still offers Ceph 19.2, which gets no more fixes.

Ceph's release notes for 19.2.9 say that the series "reaches its end of life
(EOL), and no further updates are planned, including security fixes". The
build accepts `release = "19.2"` without a warning, for new clusters too. The
guide and a change record say it, but a user who reads neither does not learn
it. A build warning that names `release = "20.2"` would tell every user of the
series. Removing 19.2 can follow when Rook stops supporting it. The table
`[ceph-squid]` in `.github/bump/sources.toml` can go at the same time.
