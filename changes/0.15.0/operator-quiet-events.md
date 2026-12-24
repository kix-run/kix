+++
kind = "changed"
+++
The Kix operator no longer posts a `ResourceReady` Event or writes a `Resource ready` log line for an object that it did not change and that is ready. The operator still posts Events and writes log lines for objects that it applied, replaced, or deleted, and for objects that failed, timed out, or were cancelled. When a deploy or drift repair finishes, one log line gives the number of unchanged objects. Before, a drift repair of a cluster with about 2,400 objects sent about 2,400 Event requests and wrote about 650 KB of log every five minutes, also when nothing had changed. To log unchanged objects again, set `RUST_LOG=info,kix_operator=debug` on the operator.
