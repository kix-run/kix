+++
kind = "note"
packages = ["harbor"]
+++
`harbor` now uses the image `httpd:2.4.72-alpine` (was `2.4.68-alpine`) in the init container of the registry pod. The first deploy restarts the registry pods once. The init container only runs the image's `htpasswd` program and never starts the web server, so the security fixes in these httpd releases do not concern Harbor.
