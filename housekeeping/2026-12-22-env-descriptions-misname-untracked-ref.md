# 2026-12-22 · `kix/packages` · Six packages describe the values of `env` wrongly.

The `env` description in `cnpg-operator`, `rabbitmq-operator`,
`stackgres-operator`, `immich`, `immich-machine-learning`, and `mayastor`
says that a value is "a string, a `fieldRef`, or `kix.untrackedRef`".
`kix.untrackedRef` only marks a name, so a user who sets a variable to it gets the Secret's name as the value.
The option takes a string, a `fieldRef` source, or a `secretKeyRef` source
whose `name` may be `kix.untrackedRef "<secret>"` (`kix.options.env` in
`kix/lib/vocab/options.nix`). `percona-mongodb-operator` and `external-dns` have the
right text.
