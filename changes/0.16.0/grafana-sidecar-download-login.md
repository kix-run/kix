+++
kind = "silent"
packages = ["grafana"]
+++
If a `*.url` key in a dashboard or data source ConfigMap or Secret names a server that needs a login, write the login into the address before you upgrade: `https://<user>:<password>@<host>/<file>`. Write special characters in the user name or the password percent-encoded, such as `%40` for `@`. Without it, the server refuses the download, and the dashboard or data source is missing in `grafana`, although the deploy succeeds.
