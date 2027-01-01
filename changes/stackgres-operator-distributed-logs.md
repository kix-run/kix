+++
kind = "changed"
packages = ["experimental/stackgres-operator"]
+++
From StackGres 1.19.9, an `SGDistributedLogs` uses the `timescaledb` extension instead of `timescaledb_tsl`. An existing one changes when its Pods restart, and keeps the installed version of the extension.
