# Tenants for a Loki package: the `tenants` options, whether Loki requires
# a tenant on every request (`auth_enabled`), and the per-tenant limits it
# reads from its runtime config file. ../loki/default.nix holds the
# package's documentation.
#
# Loki reloads the runtime config file every
# `runtime_config.period` (10s by default) without a restart, so the pod
# template carries no checksum of the ConfigMap that holds it.
{ lib, kix }:
let
  # Loki's rule for a tenant ID: at most 150 characters of letters, digits,
  # and `!-_.*'()`, and neither "." nor ".." (ValidTenantID in
  # vendor/github.com/grafana/dskit/tenant/tenant.go at Loki 3.7.11). The
  # character set leaves out `|`, which separates tenants in a query across
  # several.
  validTenant =
    id:
    builtins.stringLength id <= 150
    && builtins.match "[a-zA-Z0-9!_.*'()-]+" id != null
    && id != "."
    && id != "..";

  # The limits the `retention` options set.
  retentionKeys = [
    "retention_period"
    "retention_stream"
  ];
in
{
  inherit validTenant;

  # Return the `tenants` options. `streamType` is the type of one
  # `retention.streams` entry.
  options =
    { streamType }:
    {
      enabled = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = ''
          Require a tenant on every request (Loki's `auth_enabled`). Loki
          then refuses a request without an `X-Scope-OrgID` header, and
          keeps each tenant's logs apart. With it off, Loki stores and reads
          everything as the tenant `fake`. A store must be read with the
          setting it was written with, or its logs are not found.

          The header names a tenant and authenticates no one: anything that
          reaches Loki can read or write any tenant, so network policy stays
          the access control. Consumers read this setting from the
          instance's `out.tenants`.
        '';
      };

      overrides = lib.mkOption {
        type = lib.types.attrsOf (
          lib.types.submodule {
            options = {
              retention = {
                period = lib.mkOption {
                  type = lib.types.nullOr kix.types.promDuration;
                  default = null;
                  example = "720h";
                  description = "How long Loki keeps this tenant's streams that no `streams` entry matches, as a whole-day Prometheus duration, or `\"0s\"` to keep them indefinitely. Null keeps the instance's `retention.period`.";
                };
                streams = lib.mkOption {
                  type = lib.types.nullOr (lib.types.listOf streamType);
                  default = null;
                  description = "Per-stream retention rules for this tenant, as in the instance's `retention.streams`. They replace the instance's rules for this tenant. Null keeps the instance's `retention.streams`.";
                };
              };
              limits = lib.mkOption {
                type = lib.types.attrsOf lib.types.anything;
                default = { };
                example = {
                  ingestion_rate_mb = 8;
                };
                description = "Other limits for this tenant, as `limits_config` keys. Set retention with `retention` instead.";
              };
            };
          }
        );
        default = { };
        example = {
          team-a.retention.period = "720h";
          team-b.limits.ingestion_rate_mb = 8;
        };
        description = ''
          Limits for one tenant, keyed by tenant ID, over the instance's own
          (`limits_config`). The package writes them to Loki's runtime
          config file (`runtime_config.file`), which Loki reloads without a
          restart. The retention periods must be whole days, as in
          `retention`. Without `tenants.enabled`, the only tenant is `fake`.
        '';
      };
    };

  # Return what the `tenants` options add to config.yaml, as mergeSettings
  # in config.nix takes it, and `runtime`, the runtime config file's
  # content, or null without overrides. `runtimeFile` is where the package
  # mounts that file.
  configFor =
    { config, runtimeFile }:
    let
      inherit (config.tenants) enabled overrides;
      names = builtins.attrNames overrides;
      invalid = builtins.filter (t: !validTenant t) names;
      notFake = builtins.filter (t: t != "fake") names;
      option = t: "tenants.overrides.${builtins.toJSON t}";
      retentionInLimits = lib.concatMap (
        t:
        map (k: {
          option = "${option t}.limits.${k}";
          message = "${option t}.limits sets ${k}, which the tenant's retention options set, so Kix can check it.";
          fix = "Remove it from limits, and set ${option t}.retention.${
            if k == "retention_period" then "period" else "streams"
          } instead.";
        }) (builtins.filter (k: overrides.${t}.limits ? ${k}) retentionKeys)
      ) names;
      render =
        _: o:
        o.limits
        // lib.optionalAttrs (o.retention.period != null) { retention_period = o.retention.period; }
        // lib.optionalAttrs (o.retention.streams != null) { retention_stream = o.retention.streams; };
    in
    {
      settings = lib.optionalAttrs (overrides != { }) { runtime_config.file = runtimeFile; };
      locked = lib.optional (overrides != { }) {
        path = [
          "runtime_config"
          "file"
        ];
        use = "tenants.overrides";
      };
      problems =
        map (t: {
          option = "tenants.overrides";
          message = "tenants.overrides names the tenant ${builtins.toJSON t}, which Loki refuses as a tenant ID. A tenant ID has at most 150 characters of letters, digits, and !-_.*'(), and is neither \".\" nor \"..\".";
          fix = "Rename the tenant.";
        }) invalid
        ++ lib.optional (!enabled && notFake != [ ]) {
          option = "tenants.overrides";
          message = "tenants.overrides names ${
            lib.concatMapStringsSep ", " builtins.toJSON notFake
          }, but tenants.enabled is false, so Loki stores every log as the tenant \"fake\" and never applies those limits.";
          fix = "Set tenants.enabled = true, or key the limits under \"fake\".";
        }
        ++ retentionInLimits;
      retentions = map (t: {
        option = "${option t}.retention";
        inherit (overrides.${t}.retention) period;
        streams =
          if overrides.${t}.retention.streams == null then [ ] else overrides.${t}.retention.streams;
      }) names;
      runtime = if overrides == { } then null else { overrides = lib.mapAttrs render overrides; };
    };
}
