+++
kind = "added"
packages = ["valkey"]
+++
The password of a `valkey` can change without a client being refused. While the `valkeyPassword` secret also declares the key `second-password`, Valkey accepts both passwords, so its clients can move to the new one in turn. The Valkey guide lists the three deploys.
