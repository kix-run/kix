# 2026-12-23 · `kix/packages/experimental/mariadb-cluster` · A new root password in the same deploy as a restart takes a MariaDB down until someone acts.

The operator changes the password in the database first
(`internal/controller/mariadb_controller_root_password.go`), and then restarts
servers whose agents still use the old one. On the test cluster two of three
servers restarted without end, the primary among them, seven seconds after
"Deploy complete". The header says to change the password in a deploy of its own.
Kix sees both changes in one plan and says nothing. The replication password has
a related fault: the operator never sets a changed one in the database.
