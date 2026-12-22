# 2026-12-22 · `kix/packages/experimental/clickhouse-database` · Two instances can get the same default database and user.

The default database and user name is the namespace and the instance name,
joined by an underscore, with each dash replaced by an underscore. `chat` in
namespace `team-a` and `a-chat` in namespace `team` both become
`team_a_chat`. On one ClickHouse server, the two instances then share a
database, and the user has the password of whichever instance's Job ran last,
so the other application cannot log in. The build does not report it.

`identifier` does not allow dashes, so the name cannot keep them as
`percona-mongodb-database` does. A short hash of the namespace and the instance name at
the end would keep the names apart, but it renames the database of every
existing instance that uses the default. Refusing two instances with one
database and user on one server renames nothing: `percona-mongodb-database` does that by
naming the Job's ConfigMap after the user it creates.
