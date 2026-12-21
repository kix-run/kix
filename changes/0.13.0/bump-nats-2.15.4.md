+++
kind = "security"
packages = ["experimental/nats"]
cve = [
  "CVE-2026-97048",
  "CVE-2026-97050",
  "CVE-2026-97049",
  "CVE-2026-97053",
  "CVE-2026-97044",
  "CVE-2026-97047",
]
workaround = "Set `image.tag` to `2.15.4-alpine` and `image.digest` to `sha256:fa092d225d8f01cf6a2e8dd0cb51f2dc9457a4cabc47996c18eb1c0bd79aa523` on the `nats` instance."
+++
`nats` now runs NATS 2.15.4 (was 2.15.3). The release builds with Go 1.27.5, which fixes CVE-2026-97048, CVE-2026-97050, CVE-2026-97049, CVE-2026-97053, CVE-2026-97044, and CVE-2026-97047 in the Go standard library. NATS 2.15.4 also fixes many JetStream bugs, including consumers that stalled or lost acknowledgement state and stream data that could reappear or be lost after filestore recovery. The first deploy restarts each NATS pod once. Streams, consumers, and key-value buckets stay in place. Going back to 2.15.3 works by deploying the earlier release of the package.
