+++
kind = "security"
packages = ["experimental/immich"]
+++
Immich 4.0.1, which `immich` now installs, fixes two security problems in the server. It refuses requests to change data, and WebSocket connections, that another website makes with a signed-in user's session cookie, and it removes credentials from its request logs. Upstream has published no CVE or advisory for either fix.
