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
  inherit (kix.contracts.loki.helpers) validTenant;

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
          Require a tenant ID on every request (`auth_enabled` in Loki). When
          enabled, Loki rejects requests without an `X-Scope-OrgID` header and
          stores each tenant's logs separately. When disabled, Loki stores and
          queries all logs under the tenant `fake`. Changing `tenants.enabled`
          on a store that holds logs hides them, because Loki then reads
          other tenants. With an `s3Bucket` dependency, the `bucket-guard`
          init container records the setting on the claim and refuses a
          change: the pod stays in `Init:Error`, then
          `Init:CrashLoopBackOff` as Kubernetes retries it, and the
          container's log says how to go ahead. Without a bucket, nothing refuses it.

          `X-Scope-OrgID` only identifies a tenant and does not authenticate
          callers: any workload that can reach Loki over the network can read
          or write any tenant, so network policies remain the access control.
          Consumers read this setting from `out.tenants.enabled`.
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
                  description = "Default log retention period for this tenant's streams not matched by `streams`, as a whole-day Prometheus duration (such as `\"720h\"`), or `\"0s\"` to keep logs indefinitely. Defaults to the instance's `retention.period` when `null`.";
                };
                streams = lib.mkOption {
                  type = lib.types.nullOr (lib.types.listOf streamType);
                  default = null;
                  description = "Per-stream retention rules for this tenant, using the same format as `retention.streams`. When non-null, this list replaces the instance's `retention.streams` for this tenant; `null` inherits the instance's `retention.streams`.";
                };
              };
              limits = lib.mkOption {
                type = lib.types.attrsOf lib.types.anything;
                default = { };
                example = {
                  ingestion_rate_mb = 8;
                };
                description = "Additional per-tenant limits using Loki `limits_config` keys (such as `ingestion_rate_mb`). Configure log retention under `retention` instead of setting `retention_period` or `retention_stream` here.";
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
          Per-tenant limit and retention overrides, keyed by tenant ID. Kix
          writes these entries to Loki's runtime config file
          (`runtime_config.file`), which Loki reloads on updates without
          restarting the pod. Retention durations must be whole multiples of
          24 hours, just like `retention`. When `tenants.enabled` is `false`,
          only the `"fake"` tenant is allowed.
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
          message = "${option t}.limits sets ${k} directly. Per-tenant retention goes in ${option t}.retention, where the build checks the duration.";
          fix = "Remove ${k} from ${option t}.limits and set ${option t}.retention.${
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
          message = "tenants.overrides contains an invalid Loki tenant ID (${builtins.toJSON t}). Tenant IDs must be 1 to 150 characters using only ASCII letters, digits, and !-_.*'(), and cannot be \".\" or \"..\".";
          fix = "Replace ${builtins.toJSON t} in tenants.overrides with a valid Loki tenant ID.";
        }) invalid
        ++ lib.optional (!enabled && notFake != [ ]) {
          option = "tenants.overrides";
          message = "tenants.overrides configures ${
            lib.concatMapStringsSep ", " builtins.toJSON notFake
          }, but tenants.enabled is false. In single-tenant mode, Loki stores all logs under the tenant \"fake\" and ignores overrides for other tenants.";
          fix = "Move those overrides under tenants.overrides.fake, or set tenants.enabled = true, which hides the logs Loki already holds (with a bucket, Loki's bucket-guard init container refuses the change, and its log gives the steps).";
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
