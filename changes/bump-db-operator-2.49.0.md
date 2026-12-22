+++
kind = "security"
packages = ["experimental/db-operator"]
cve = ["GHSA-qwxc-jhqr-gw5r", "CVE-2026-97044", "CVE-2026-97047", "CVE-2026-97048", "CVE-2026-97049", "CVE-2026-97053", "CVE-2026-97054"]
+++
`experimental/db-operator` now runs DB Operator 2.49.0, up from 2.48.1. The new version fixes GHSA-qwxc-jhqr-gw5r. In 2.48.1, a Database can set `spec.existingUser` to a name that contains a double quote and more SQL, and the operator runs that SQL on the PostgreSQL server with the DbInstance's admin login. A person who can create a Database in one namespace can then change database roles that belong to another namespace. DB Operator 2.49.0 quotes the names and passwords it puts into PostgreSQL and MySQL statements. It also no longer writes a PostgreSQL password to its log when a password change fails. The image is built with Go 1.27.5, up from 1.26.10, which fixes CVE-2026-97044, CVE-2026-97047, CVE-2026-97048, CVE-2026-97049, CVE-2026-97053, and CVE-2026-97054. The first deploy restarts the controller and webhook pods once. Existing databases, roles, grants, and passwords stay as they are. To go back, deploy the previous Kix version.
