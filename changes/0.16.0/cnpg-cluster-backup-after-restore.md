+++
kind = "fixed"
packages = ["cnpg-cluster"]
+++

The steps to go back to a backup, in the package header, now also delete the ScheduledBackup, so the restored database gets a base backup at once. Before, the first one came at the next scheduled time.
