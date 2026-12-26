+++
kind = "security"
packages = ["experimental/cnpg-pooler"]
cve = ["CVE-2026-145678", "CVE-2026-145679", "CVE-2026-145680", "CVE-2026-145681", "CVE-2026-145682", "CVE-2026-145683", "CVE-2026-145684", "CVE-2026-145685", "CVE-2026-145686", "CVE-2026-145687"]
+++
`cnpg-pooler` runs PgBouncer 1.26.2 instead of 1.26.1, which fixes ten security issues. The fixes include CVE-2026-145682, where a client that logged in through `auth_query` could run queries with the privileges of the auth user, and CVE-2026-145683, which affects transaction and statement pooling and not the default session pooling. Two fixes change what a login accepts. PgBouncer used to accept the password `md5` for a role whose password was empty or expired, and now it refuses that login. A SCRAM login for a role with an empty stored password is refused too. The first deploy after you upgrade rolls out new pooler pods, so clients connected through the pooler reconnect once. Going back to 1.26.1 reopens these issues.
