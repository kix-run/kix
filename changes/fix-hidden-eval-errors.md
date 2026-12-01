+++
kind = "fixed"
+++
When a cluster has a type error, such as calling a function with an unexpected argument, Kix now shows that error and where it happened in your files. In Kix 0.10.0, on the first run after a change, commands that build or check a cluster could report that the cluster "uses a Kix library older than Kix" and tell you to run `kix upgrade --to <version>`. `kix list packages <cluster>` reported that the cluster is not defined in this project.
