# Define the Loki contract for packages that answer the `loki` alias and
# serve Loki's HTTP API (`kix.contracts.loki`). The `loki` and
# `loki-microservices` packages provide it, and a `kix.mkImport` can stand
# in for a Loki that Kix does not run.
# Consumers take it as their `loki` dependency: `loki-logs` pushes to it,
# and `grafana` reads it as a data source. `otel-collector` takes it as
# `otlpLogs` and pushes OTLP to it.
#
# Provider packages call `check`, which requires every field. Consumers
# validate their dependency with `deps.<name>.contract`, which requires only
# `serviceUrl`, so an import that sets only `serviceUrl` keeps working.
# A consumer reads an optional field with `or`, and treats a missing one
# as "the provider does not say".
{
  lib,
  mkContract,
  ...
}:
let
  isUrl = v: builtins.isString v && builtins.match "https?://.+" v != null;

  fields = {
    # Push, query, rules, delete, and tail all answer under this URL. The
    # check is no stricter than the consumers were before the contract, so
    # an import that worked keeps working.
    serviceUrl = {
      shape = "a non-empty string giving the base URL of Loki's HTTP API, such as \"http://loki.example.net:3100\"";
      test = v: builtins.isString v && v != "";
    };
    # A writer appends /loki/api/v1/push. It uses `serviceUrl` when the
    # provider leaves this out.
    pushUrl = {
      required = false;
      shape = "an http:// or https:// base URL for Loki's push API";
      test = isUrl;
    };
    version = {
      required = false;
      shape = "a version string such as \"3.7.11\", or null when the image tag does not include a version";
      test = v: v == null || builtins.isString v;
    };
    # `enabled` is Loki's `auth_enabled`: with it on, Loki refuses a
    # request without an X-Scope-OrgID header. `multiTenantQueries` is
    # `querier.multi_tenant_queries_enabled`, which a query across tenants
    # (X-Scope-OrgID "a|b") needs. A provider may leave it out.
    tenants = {
      required = false;
      shape = "an attribute set { enabled = true | false; } with optional multiTenantQueries = true | false and no other keys";
      test =
        v:
        builtins.isAttrs v
        && builtins.isBool (v.enabled or null)
        && (!(v ? multiTenantQueries) || builtins.isBool v.multiTenantQueries)
        && lib.all (
          k:
          builtins.elem k [
            "enabled"
            "multiTenantQueries"
          ]
        ) (builtins.attrNames v);
    };
  };
in
mkContract {
  name = "Loki";
  alias = "loki";
  remedyNoun = "Loki instance";
  inherit fields;

  helpers = {
    # Return whether the Loki behind `dep` requires a tenant on every
    # request: true or false, or null when the provider does not say.
    tenantsEnabled = dep: dep.out.tenants.enabled or null;

    # Return whether `id` is a tenant ID Loki accepts: at most 150
    # characters of letters, digits, and `!-_.*'()`, and neither "." nor
    # ".." (ValidTenantID in vendor/github.com/grafana/dskit/tenant/tenant.go
    # at Loki 3.7.11). The character set leaves out `|`, which separates
    # tenants in a query across several.
    validTenant =
      id:
      builtins.stringLength id <= 150
      && builtins.match "[a-zA-Z0-9!_.*'()-]+" id != null
      && id != "."
      && id != "..";
  };
}
