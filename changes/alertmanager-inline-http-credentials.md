+++
kind = "changed"
packages = ["victoria-metrics-alert", "experimental/alertmanager"]
+++
`settings` refuses two more credentials written inline: `client_certificate_key` under `oauth2`, and `secrets` under `http_headers`. Mount the value and name its file with `client_certificate_key_file` or `files`.
