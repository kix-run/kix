+++
kind = "changed"
packages = ["cnpg-cluster"]
+++
With two or more instances and a backup, `cnpg-cluster` keeps more WAL for a standby that is behind: a tenth of the volume, at least 512 MB and at most 4 GB. Before, it was 512 MB for every size. Volumes up to 5 GiB see no change. Nothing restarts. The option `walKeepSize` sets another value.

Check the free space before you deploy. The kept WAL can grow by up to 3.5 GB as the database writes, and PostgreSQL stops when the volume is full. `KubePersistentVolumeFillingUp` in `prometheus-default-rules` warns while less than 15% is free and the volume would fill within four days, and is critical below 3%, which can be late. If less than a tenth of the volume is free, set `walKeepSize = "512Mi"` or enlarge the volume first.

If the same upgrade brings a new PostgreSQL image, `kix plan` shows `Can't change image name and configuration at the same time`, and a deploy stops before it changes anything. A new digest of the same version counts as a new image. Set `walKeepSize = "512Mi"` for that deploy, then remove the line and deploy again.

The new alert `CNPGWALArchiveBehind` warns when half of the kept amount waits to be archived for five minutes.
