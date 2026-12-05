# 2026-10-02 · `kix/packages/node-exporter` · node-exporter cannot read /run/udev/data, so diskstats metrics carry no udev device properties.

On kind (kind/w9-ludo) the exporter logs `level=ERROR source=diskstats_linux.go:255 msg="Failed to open directory, disabling udev device properties" collector=diskstats path=/run/udev/data` at start. The package mounts the host's /, /proc, and /sys but not /run/udev/data, and passes no `--collector.diskstats.device-include` or udev path flag, so labels such as the disk serial are missing.

Cannot be settled on kind (checked 2026-12-05): a kind node has no `/run/udev` at all, so the exporter logs this error there whatever the package mounts. The package already mounts the host's `/` at `/host/root`, but it sets no `--path.udev.data`, and it refuses `--path.*` flags in `extraArgs`, so a user cannot point the exporter at `/host/root/run/udev/data`. Check on a node that runs udev.
