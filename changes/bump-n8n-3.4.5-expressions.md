+++
kind = "changed"
packages = ["experimental/n8n"]
+++
In n8n 3.4.5, which `n8n` (`packages.experimental.n8n`) now deploys, three expression engine settings are on by default. n8n evaluates simple expressions itself instead of in the expression engine, creates an engine isolate only when an expression needs one, and reuses V8's compile cache. To turn any of them off, set `env.N8N_EXPRESSION_ENGINE_NATIVE_EVALUATION`, `env.N8N_EXPRESSION_ENGINE_LAZY_ACQUIRE`, or `env.N8N_EXPRESSION_ENGINE_COMPILE_CACHE` to `"false"`.
