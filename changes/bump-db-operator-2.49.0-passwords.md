+++
kind = "fixed"
packages = ["experimental/db-operator"]
+++
`experimental/db-operator` accepts PostgreSQL passwords that contain a space, a single quote, or a backslash. With DB Operator 2.48.1, a Database whose credentials Secret held such a password never became ready. If you go back to a Kix version with DB Operator 2.48.1, a Database with such a password stops being ready again.
