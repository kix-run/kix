+++
kind = "fixed"
packages = ["experimental/db-operator"]
+++
`experimental/db-operator` accepts a PostgreSQL password that contains a single quote. This affects you only if you set the password yourself in the Secret that a Database names in `spec.secretName`, because the passwords DB Operator generates contain no quotes. With DB Operator 2.48.1, such a Database failed with an SQL syntax error and did not become ready. If you go back to a Kix version with DB Operator 2.48.1, the error returns.
