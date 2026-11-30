+++
kind = "security"
packages = ["experimental/loki"]
cve = ["CVE-2026-95839"]
+++
`loki` 3.7.11 updates its containerd module from 2.2.9 to 2.2.10, which fixes CVE-2026-95839. Upstream's advisory says containerd crashes when it pulls or imports an image whose child descriptor has the `io.containerd.manifest.subject` annotation and a malformed digest. The module is an indirect dependency of Loki, and the fix needs the new image.
