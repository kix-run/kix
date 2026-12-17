+++
kind = "security"
packages = ["grafana"]
cve = ["CVE-2026-88965"]
workaround = "Keep user signup turned off. Grafana turns it off by default, and instances without signup are not affected."
+++
`grafana` runs Grafana 13.4.0 (was 13.3.2). Grafana 13.4.0 fixes CVE-2026-88965. On an instance with user signup turned on, an attacker without an account could complete signup for an email address they did not control, and receive the role of a pending invitation to that address. Grafana 13.4.0 does not fix CVE-2026-111006, which 13.3.2 also has: anyone who can reach Grafana can read credentials embedded in the URL of a plugin set in `[plugins] preinstall`, `preinstall_sync`, or `GF_INSTALL_PLUGINS`. Grafana's advisory lists 13.3.3 as fixed and no 13.4 release yet. Until a 13.4 release fixes it, keep credentials out of plugin URLs. Grafana 13.4.0 adds a column to the annotation table when it starts. Grafana 13.3.2 still reads the database afterwards, so you can go back by deploying the previous package.
