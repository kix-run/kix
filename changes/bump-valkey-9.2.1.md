+++
kind = "silent"
packages = ["valkey"]
touches-data = true
+++
`valkey` now runs Valkey 9.2.1 instead of 9.1.3. Valkey 9.2 reads the data files of 9.1, so the first deploy after you upgrade restarts the pods once and keeps the data. A standalone instance is down while its pod restarts. Valkey 9.2 then writes its data files in format version 81, which Valkey 9.1 refuses to load, so going back to 9.1, for example with `kix rollback`, leaves the pods failing to start. To go back, first run `BGREWRITEAOF` on every pod, then deploy the older version with `settings.rdb-version-check = "relaxed"` on the instance. Valkey 9.1 then loads the files, unless they hold a path hash (a key written with the `PH*` commands that Valkey 9.2 adds). Back up the data volume before you upgrade if you might need to go back. Valkey 9.2 also counts keys and hash fields that expire as changes, so `save` points can start background saves more often.
