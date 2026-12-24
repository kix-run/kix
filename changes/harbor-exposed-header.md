+++
kind = "note"
packages = ["harbor"]
+++
The `harbor` package header has a new section, "Exposed to the internet". It shows the `core.settings` to consider when Harbor's address is public: admin-only project creation, shorter token and session lifetimes, and forwarding the audit log to syslog. It also shows the network rule core needs to reach the syslog server, because core exits at start when it cannot reach it.
