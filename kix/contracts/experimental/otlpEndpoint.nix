# Define the OTLP endpoint contract for packages that answer the `otlp` alias
# and receive OpenTelemetry traces, metrics, or logs (`kix.contracts.experimental.otlpEndpoint`).
#
# Provider packages call `check`, which requires every field. Consumers
# validate their `otlp` dependency with `deps.<name>.contract`, which requires only the
# `required` fields so a `kix.mkImport` stand-in only needs to publish the two
# base URLs.
{
  lib,
  mkContract,
  ...
}:
let

  # Return true when `v` is an `http://` or `https://` base URL without a path.
  # The OpenTelemetry exporter specification appends `v1/<signal>` to an
  # OTLP/HTTP base URL. It does not say what a gRPC exporter does with a path,
  # so a gRPC endpoint stays at scheme, host, and port.
  isBaseUrl = v: builtins.isString v && builtins.match "https?://[^/]+" v != null;

  fields = {
    otlpGrpcUrl = {
      required = true;
      shape = "the OTLP/gRPC base URL, scheme://host:port with no path (port 4317 by convention)";
      test = isBaseUrl;
    };
    # HTTP exporters append the signal path (such as `/v1/traces`) to this base.
    otlpHttpUrl = {
      required = true;
      shape = "the OTLP/HTTP base URL, scheme://host:port with no path (port 4318 by convention)";
      test = isBaseUrl;
    };
    tls = {
      required = false;
      shape = "true or false for whether the receivers serve TLS, or null when the provider cannot tell";
      test = v: v == null || builtins.isBool v;
    };
  };
in
mkContract {
  name = "OTLP endpoint";
  alias = "otlp";
  remedyNoun = "endpoint";
  inherit fields;
}
