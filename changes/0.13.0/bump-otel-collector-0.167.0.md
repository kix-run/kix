+++
kind = "changed"
packages = ["experimental/otel-collector"]
+++
`otel-collector` now runs OpenTelemetry Collector Contrib 0.167.0 instead of 0.166.0. The package's own configuration works the same way. At startup the collector now logs a warning that the `batch` processor is deprecated, because upstream deprecated it in favour of batching in the exporters. The pipelines keep working. To go back, set `image.tag` and `image.digest` to the 0.166.0 image, or deploy the previous Kix version.
