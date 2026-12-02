+++
kind = "changed"
packages = ["experimental/otel-collector"]
+++
`otel-collector` now runs OpenTelemetry Collector Contrib 0.166.0 instead of 0.165.0. The package's configuration reads the same way, so you do not need to change anything. To go back, set `image.tag` and `image.digest` to the 0.165.0 image, or deploy the previous Kix version.
