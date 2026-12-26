+++
kind = "added"
packages = ["harbor"]
+++
`harbor` publishes the address it uses for its bucket as `out.bucketEndpoint` (`host` and `port`; null without `deps.s3Bucket`). The registry always puts the bucket name in the path of the URL, whatever the bucket's `pathStyle` says, so the host is the one in the bucket's `out.url` and never `<bucket>.<host>`. If you write a policy or a firewall rule that names the bucket's host, use this host. With redirects on, when a policy lets core reach only `<bucket>.<host>`, a push uploads every layer and then fails on its manifest with HTTP 500.
