+++
kind = "fixed"
+++
Kix 0.10.0 could report a type error in a cluster, such as a function called with an argument it does not take, as "cluster uses a Kix library older than Kix" and tell you to run `kix upgrade`. `kix list packages` reported it as a cluster that is not defined. This happened on the first run after a change, because Nix 2.35 reports such an error as a missing attribute. Kix now shows the error itself, with the place in your files that raised it.
