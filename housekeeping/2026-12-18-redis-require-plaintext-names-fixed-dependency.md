# 2026-12-18 · `kix/contracts/stable/redis.nix` · `redis.helpers.requirePlaintext` always names the dependency `redis`.

A package that takes the Redis contract under another name, or takes it twice, gets an error that names a dependency it does not have. The helper's signature is positional (`scope: dep:`), so it cannot take the dependency's name without a breaking change to every caller (harbor and immich). The smtp and oidc helpers take `arg` for this.
