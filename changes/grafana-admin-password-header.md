+++
kind = "note"
packages = ["grafana"]
+++

The header of `grafana` now gives the right way to change the administrator's password. With `storage`, a changed `grafanaAdmin` Secret and a restart are not enough: Grafana keeps the password in its database, so the old one stays valid until `grafana cli admin reset-admin-password` sets the new one. If you changed the Secret before, run the command from the header once.
