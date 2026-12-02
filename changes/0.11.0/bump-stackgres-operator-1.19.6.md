+++
kind = "security"
packages = ["experimental/stackgres-operator"]
cve = ["CVE-2026-6460"]
+++
`experimental/stackgres-operator` moves from StackGres 1.19.5 to 1.19.6, which ships PostgreSQL 18.7, 17.12, 16.16, 15.20, and 14.25. These minors fix CVE-2026-6460, which lets a user who can create objects run code as the operating system user that runs PostgreSQL. Running clusters stay on their PostgreSQL minor, even after a restart. To get the fix, create an `SGDbOps` with `op: minorVersionUpgrade` and `minorVersionUpgrade.postgresVersion` set to the new minor (for example `"17.12"`) for each `SGCluster`. A new cluster whose `postgres.version` names a major starts on the new minor. The operator Pod restarts once, and each existing `SGCluster` reports `PendingRestart` until you restart it or upgrade its minor. 1.19.6 also moves the metrics exporter to postgres_exporter 0.21.1. After a cluster moves to a minor that only 1.19.6 ships, going back to the previous Kix release leaves that cluster serving, but the 1.19.5 operator stops reconciling it until you deploy 1.19.6 again.
