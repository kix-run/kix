+++
kind = "error"
id = "K0481"
permanent = true
packages = ["valkey"]
+++
`valkey` no longer accepts `client-reconfig-script` in `sentinel.primarySettings`, and the build stops with `[K0481]`. Remove the setting. Sentinel runs one such script, and the package now needs it to save the current primary on the data volume. To react to a new primary, subscribe to the `+switch-master` event of Sentinel from a program of your own.
