# 2026-10-02 · `kix/packages/experimental/smartctl-exporter` · smartctl-exporter fixes its Helm release name, so two instances in one namespace collide.

`releaseName = "smartctl-exporter"` (`default.nix`) fixes the rendered names. Deriving it from the instance name renames the DaemonSet, the Service, and the `service` label on every series for existing users, so it needs a change record and a note about the renamed series.
