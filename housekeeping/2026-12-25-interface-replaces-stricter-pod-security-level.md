# 2026-12-25 · `kix/lib/eval/consumers.nix` · A platform's interface replaces a stricter Pod Security level that the consumer sets, without a word.

The platform grants a consumer's namespace `baseline`. The consumer sets
`namespaces.<name>.podSecurity = "restricted"`, which is stricter and allowed.
The build writes `baseline`, with no error and no warning. `stamp` puts the
interface's settings over the cluster's own.

The consumer believes that the namespace refuses more than it does. The
namespace should get the stricter of the two levels. A consumer that sets a
looser level than the platform grants should get an error that names the
platform. Look at `resourceQuota` and `limitRange` in the same function: they
are replaced the same way. Nobody has checked whether a stricter value of the
consumer should win there too.
