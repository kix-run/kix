+++
kind = "note"
packages = ["experimental/db-operator"]
+++
After `db-operator` moves to DB Operator 2.48.1, the operator runs its steps once more for every Database and DbUser, because 2.48 computes the `checksum/spec` annotation differently. The steps leave existing databases, roles, and data as they are, and you do not need to do anything. Going back to 2.47.0 runs them once more in the same way.
