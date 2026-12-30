+++
kind = "added"
packages = ["grafana"]
+++
`grafana` takes an optional dependency `grafanaSecretKey`, a Secret with the key that encrypts the passwords Grafana stores. Without it, Grafana uses its public default key, and the build now warns (`package.grafana.defaultSecretKey`) when the instance has `storage`. If you add the key to an instance that already stores passwords, Grafana can no longer read them, so people have to enter the passwords of the datasources and contact points they made in the UI again. The header of the package has the steps.
