+++
kind = "security"
packages = ["experimental/cloudflared"]
cve = ["CVE-2026-97044", "CVE-2026-97047"]
+++
`cloudflared` 2026.12.1 updates `golang.org/x/net` to v0.64.0, which fixes CVE-2026-97044 (excessive CPU use in IDNA processing) and CVE-2026-97047 (excessive CPU use in `ReverseProxy` with many trailers) in that library. The Go standard library in the image, built with Go 1.27.4, still has both issues. Upstream lists them as ignored until it moves to Go 1.27.5.
