# 2026-12-18 · `kix/contracts/stable/redis.nix` · `redis.helpers.requirePlaintext` always names the dependency `redis`.

A package that takes the Redis contract under another name, or takes it twice, gets an error that names a dependency it does not have. The callers are harbor and immich. A second helper that takes the name, `requirePlaintextAs name scope dep`, would match `require` and `requireAs` in `kix/lib/vocab/contract.nix`. It is an addition, so no caller has to change. The smtp and oidc helpers take `arg` for this.

The cleaner fix may be the open design question in `ROADMAP.md` ("Contract helpers cannot learn the name of their dependency"). If the resolver tells each dependency the name its consumer took it under, no helper needs a name parameter, and adding one here may be wasted work.
