+++
kind = "security"
packages = ["experimental/immich", "experimental/immich-machine-learning"]
+++
`immich` and `immich-machine-learning` install Immich 3.4.3 instead of 3.4.2. Immich 3.4.3 fixes a critical security issue: a user who could upload a file could run commands on the server through the JSON metadata that exiftool read from it. The server now tells exiftool to skip that metadata group. Upstream has published no CVE or advisory for the fix yet. The database schema stays the same, and the first deploy after you upgrade restarts the server and machine-learning pods once.
