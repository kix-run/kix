# Ruler rules for a Loki package: the `rules` option, the rule files it
# renders, and the ruler settings that read them and send what they
# produce. ../loki/default.nix holds the package's documentation.
#
# The ruler reads rules from local files, one directory per tenant under
# `rulesDir`, each file a rule namespace (`<dir>/<tenant>/<file>`, the
# local rule store in pkg/ruler/rulestore/local/local.go upstream). It
# reads them again every `ruler.poll_interval` (1m by default), so a
# change to the rules needs no restart. The package sets the store
# explicitly, because Loki otherwise applies `common.storage` to the ruler
# too, and with a bucket the ruler would look for rules there.
{ lib, kix }:
let
  # Label and annotation names: letters, digits, and `_`, not starting
  # with a digit.
  labelName = "[a-zA-Z_][a-zA-Z0-9_]*";
  namedAttrs =
    elemType:
    lib.types.addCheck (lib.types.attrsOf elemType) (
      a: builtins.all (n: builtins.match labelName n != null) (builtins.attrNames a)
    )
    // {
      description = "attribute set of ${elemType.description} values whose keys contain only ASCII letters, digits, and `_`, and do not start with a digit";
    };

  rule = lib.types.submodule {
    options = {
      alert = lib.mkOption {
        type = lib.types.nullOr lib.types.nonEmptyStr;
        default = null;
        description = "Alert name for an alerting rule. Set `alert` for an alerting rule or `record` for a recording rule.";
      };
      # Loki 3.7.11 refuses a file whose recording rule names a series
      # outside this pattern, or whose label or annotation names fall
      # outside `labelName` below.
      record = lib.mkOption {
        type = lib.types.nullOr (lib.types.strMatching "[a-zA-Z_:][a-zA-Z0-9_:]*");
        default = null;
        description = "Metric name written via remote write for a recording rule (ASCII letters, digits, `_`, and `:`, starting with a letter, `_`, or `:`). Set `record` for a recording rule or `alert` for an alerting rule.";
      };
      expr = lib.mkOption {
        type = lib.types.nonEmptyStr;
        example = ''sum by (namespace) (rate({namespace="shop"} |= "error" [5m])) > 1'';
        description = "LogQL metric query the rule evaluates.";
      };
      for = lib.mkOption {
        type = lib.types.nullOr kix.types.promDuration;
        default = null;
        description = "Duration the condition must stay true before the alert fires (for example, `\"10m\"`). Allowed on alerting rules only.";
      };
      labels = lib.mkOption {
        type = namedAttrs lib.types.str;
        default = { };
        description = "Labels added to the alert or the recorded series.";
      };
      annotations = lib.mkOption {
        type = namedAttrs lib.types.str;
        default = { };
        description = "Annotations attached to firing alerts, such as `summary` and `description`. Allowed on alerting rules only.";
      };
    };
  };

  group = lib.types.submodule {
    options = {
      name = lib.mkOption {
        type = lib.types.nonEmptyStr;
        description = "Group name, unique within its file.";
      };
      interval = lib.mkOption {
        type = lib.types.nullOr kix.types.promDuration;
        default = null;
        description = "How often the group's rules are evaluated. Defaults to `settings.ruler.evaluation_interval` (`1m` unless overridden).";
      };
      limit = lib.mkOption {
        type = lib.types.nullOr lib.types.ints.unsigned;
        default = null;
        description = "Maximum number of alerts or time series each rule in the group may produce per evaluation. `null` or `0` imposes no limit.";
      };
      rules = lib.mkOption {
        type = lib.types.listOf rule;
        description = "Rules in this group, evaluated sequentially in list order.";
      };
    };
  };

  file = lib.types.submodule {
    options.groups = lib.mkOption {
      type = lib.types.listOf group;
      description = "List of rule groups in this file.";
    };
  };

  # A tenant's rules become a ConfigMap and a volume named after it, so
  # its ID must also be a DNS label short enough for the volume name
  # (`rules-<tenant>`, at most 63 characters).
  dnsLabel =
    id: builtins.stringLength id <= 57 && builtins.match "[a-z0-9]([a-z0-9-]*[a-z0-9])?" id != null;
  # A ConfigMap key that is not a hidden file, which Kubernetes keeps for
  # its own links in the volume.
  fileName = f: builtins.match "[a-zA-Z0-9_-][a-zA-Z0-9._-]*" f != null;

  # Return the rendered form of one rule: no nulls, no empty maps.
  renderRule =
    r:
    lib.filterAttrs (_: v: v != null && v != { }) {
      inherit (r)
        alert
        record
        expr
        for
        labels
        annotations
        ;
    };
  renderGroup =
    g:
    lib.filterAttrs (_: v: v != null) {
      inherit (g) name interval limit;
      rules = map renderRule g.rules;
    };
in
{
  options = lib.mkOption {
    type = lib.types.attrsOf (lib.types.attrsOf file);
    default = { };
    example = {
      fake.shop = {
        groups = [
          {
            name = "shop-errors";
            rules = [
              {
                alert = "ShopErrors";
                expr = ''sum by (namespace) (rate({namespace="shop"} |= "error" [5m])) > 1'';
                for = "10m";
                labels.severity = "warning";
                annotations.summary = "The shop logs more than one error a second.";
              }
            ];
          }
        ];
      };
    };
    description = ''
      Alerting and recording rule files for Loki's ruler, keyed by tenant
      and file name (`rules.<tenant>.<file>`). Loki evaluates each tenant's
      rules against that tenant's logs; when `tenants.enabled` is `false`,
      all logs belong to the tenant `fake`. Because each tenant's rules are
      mounted from a ConfigMap volume named `rules-<tenant>`, tenant IDs in
      `rules` must be valid DNS labels of at most 57 characters (lowercase
      ASCII letters, digits, and `-`, starting and ending with a letter or
      digit).

      Alerting rules (`alert`) send notifications to `deps.alertmanager`
      (via DNS SRV discovery when the provider exposes `out.portName` and
      `out.fqdn`, or directly to `out.serviceUrl` on a `kix.mkImport`), or
      to `settings.ruler.alertmanager_url` when `deps.alertmanager` is not
      wired. Recording rules (`record`) send metrics via remote write to
      `out.remoteWriteUrl` on `deps.prometheusServer`, or to
      `settings.ruler.remote_write.clients` when no `remoteWriteUrl` is
      available. Kix validates the structure of every rule file during
      evaluation; Loki parses the LogQL `expr` strings when loading the
      files at runtime.
    '';
  };

  # Return what `rules` adds to config.yaml, as mergeSettings in config.nix
  # takes it, the `extraArgs` flags it owns, and `files`, each tenant's rule
  # files as ConfigMap data.
  configFor =
    {
      config,
      onBucket,
      dataPath,
      rulesDir,
      validTenant,
      alertmanager,
      prometheusServer,
    }:
    let
      rules = config.rules;
      tenants = builtins.attrNames rules;
      on = rules != { };
      allRules = lib.concatMap (
        t:
        lib.concatMap (f: lib.concatMap (g: g.rules) rules.${t}.${f}.groups) (builtins.attrNames rules.${t})
      ) tenants;
      alerting = builtins.any (r: r.alert != null) allRules;
      recording = builtins.any (r: r.record != null) allRules;

      # Each file of each tenant, as { tenant; file; groups; where; }.
      files = lib.concatMap (
        t:
        map (f: {
          tenant = t;
          file = f;
          inherit (rules.${t}.${f}) groups;
          where = "rules.${builtins.toJSON t}.${builtins.toJSON f}";
        }) (builtins.attrNames rules.${t})
      ) tenants;

      shapeProblems = lib.concatMap (
        f:
        let
          groupNames = map (g: g.name) f.groups;
          repeated = lib.unique (builtins.filter (n: lib.count (m: m == n) groupNames > 1) groupNames);
          ruleProblems = lib.concatMap (
            g:
            lib.concatMap (
              r:
              let
                what =
                  if r.alert != null then
                    "${f.where}, group ${builtins.toJSON g.name}, rule ${builtins.toJSON r.alert}"
                  else if r.record != null then
                    "${f.where}, group ${builtins.toJSON g.name}, rule ${builtins.toJSON r.record}"
                  else
                    "${f.where}, group ${builtins.toJSON g.name}, rule with expr ${builtins.toJSON r.expr}";
              in
              if (r.alert == null) == (r.record == null) then
                [
                  {
                    message = "${what} sets ${
                      if r.alert == null then "neither alert nor record" else "both alert and record"
                    }. Each rule must be either an alerting rule (alert) or a recording rule (record).";
                    fix =
                      if r.alert == null then
                        "Add alert = \"<AlertName>\" or record = \"<metric_name>\" to this rule."
                      else
                        "Keep either alert or record on this rule and remove the other.";
                  }
                ]
              else if r.record != null && (r.for != null || r.annotations != { }) then
                let
                  badFields = lib.optional (r.for != null) "for" ++ lib.optional (r.annotations != { }) "annotations";
                  badText = lib.concatStringsSep " and " badFields;
                in
                [
                  {
                    message = "${what} is a recording rule (record = ${builtins.toJSON r.record}) but sets ${badText}, which Loki only allows on alerting rules.";
                    fix = "Remove ${badText} from this rule, or replace record with alert to make it an alerting rule.";
                  }
                ]
              else
                [ ]
            ) g.rules
          ) f.groups;
        in
        lib.optional (!fileName f.file) {
          message = "${f.where} uses an invalid rule file name (${builtins.toJSON f.file}). Rule file names become ConfigMap keys mounted in the tenant's rule directory: they must start with an ASCII letter, digit, `_`, or `-`, and contain only those characters and `.`.";
          fix = "Rename ${builtins.toJSON f.file} under rules.${builtins.toJSON f.tenant} to a valid file name (such as \"alerts\" or \"shop.rules\").";
        }
        ++ map (n: {
          message = "${f.where} defines multiple rule groups named ${builtins.toJSON n}. Loki rejects rule files with duplicate group names.";
          fix = "Give each group in ${f.where}.groups a unique name, or merge the duplicate ${builtins.toJSON n} groups.";
        }) repeated
        ++ map (p: p // { option = "rules"; }) ruleProblems
      ) files;

      tenantProblems =
        map (t: {
          message = "rules.${builtins.toJSON t} uses a tenant ID (${builtins.toJSON t}) that cannot be used in the volume name \"rules-${t}\" and the ConfigMap name that ends with it. Tenant IDs in rules must be at most 57 characters of lowercase ASCII letters, digits, and \"-\", starting and ending with a letter or digit.";
          fix = "Rename tenant ${builtins.toJSON t} in rules to a lowercase DNS label of at most 57 characters.";
        }) (builtins.filter (t: !(validTenant t && dnsLabel t)) tenants)
        ++ lib.optional (!config.tenants.enabled && tenants != [ "fake" ] && on) {
          message = "rules defines rules for tenant ${
            lib.concatMapStringsSep ", " builtins.toJSON (builtins.filter (t: t != "fake") tenants)
          }, but tenants.enabled is false. In single-tenant mode, Loki stores all logs under the tenant \"fake\", so rules for other tenants never match any logs.";
          fix = "Move those rule files under rules.fake, or set tenants.enabled = true, which hides the logs Loki already holds (with a bucket, Loki's bucket-guard init container refuses the change, and its log gives the steps).";
        };

      inSettings = path: lib.hasAttrByPath path config.settings;

      # Alerts go to the dependency's Service. The alertmanager package's
      # Service is headless, so the ruler looks up its pods by DNS SRV
      # record, and Loki then requires the `_<port>._tcp.<host>` form
      # (pkg/ruler/base/notifier.go). A provider that names only a URL,
      # such as a kix.mkImport, gets its alerts at that URL.
      alertmanagerTarget =
        if !(alerting && alertmanager != null) then
          null
        else if alertmanager.out ? portName && alertmanager.out ? fqdn then
          {
            url = "http://_${alertmanager.out.portName}._tcp.${alertmanager.out.fqdn}/";
            discovery = true;
          }
        else if builtins.isString (alertmanager.out.serviceUrl or null) then
          {
            url = alertmanager.out.serviceUrl;
            discovery = false;
          }
        else
          false;
      alertmanagerUrl =
        if builtins.isAttrs alertmanagerTarget then alertmanagerTarget.url else alertmanagerTarget;
      remoteWriteUrl =
        if !(recording && prometheusServer != null) then
          null
        else
          prometheusServer.out.remoteWriteUrl or null;

      wiringProblems =
        lib.optional (alertmanagerUrl == false) {
          dependency = "alertmanager";
          message = "deps.alertmanager resolved to an instance whose `out` sets neither `portName` and `fqdn` nor a string `serviceUrl`, so Loki's ruler has no address for sending alerts.";
          fix = "Point deps.alertmanager at a packages.experimental.alertmanager instance, or set out.serviceUrl (for example, \"http://alertmanager.example.net:9093\") on your kix.mkImport.";
        }
        ++
          lib.optional
            (
              alerting
              && alertmanager == null
              && !inSettings [
                "ruler"
                "alertmanager_url"
              ]
            )
            {
              option = "rules";
              message = "rules defines at least one alerting rule, but no Alertmanager destination is configured: deps.alertmanager is not set and settings.ruler.alertmanager_url is not set.";
              fix = "Connect deps.alertmanager = ref.<namespace>.<instance>, or set settings.ruler.alertmanager_url.";
            }
        ++
          lib.optional
            (
              recording
              && remoteWriteUrl == null
              && !inSettings [
                "ruler"
                "remote_write"
                "clients"
              ]
            )
            {
              option = "rules";
              message = "rules defines at least one recording rule, but no remote-write destination is configured: ${
                if prometheusServer == null then
                  "deps.prometheusServer is not set"
                else
                  "deps.prometheusServer resolved to an instance without out.remoteWriteUrl (for example, the prometheus package does not accept remote write)"
              }, and settings.ruler.remote_write.clients is not set.";
              fix = "Connect deps.prometheusServer = ref.<namespace>.<instance> to a provider with out.remoteWriteUrl (such as victoria-metrics-cluster or a kix.mkImport), or configure settings.ruler.remote_write.clients.";
            };

      ruler = {
        storage = {
          type = "local";
          local.directory = rulesDir;
        };
        rule_path = "${dataPath}/rules-temp";
        wal.dir = "${dataPath}/ruler-wal";
      }
      // lib.optionalAttrs (builtins.isString alertmanagerUrl) {
        enable_alertmanager_discovery = alertmanagerTarget.discovery;
        alertmanager_url = alertmanagerUrl;
      }
      // lib.optionalAttrs recording {
        remote_write = {
          enabled = true;
        }
        // lib.optionalAttrs (remoteWriteUrl != null) {
          clients.prometheusServer.url = remoteWriteUrl;
        };
      };

      path = p: {
        path = p;
        use = "rules";
      };
    in
    {
      settings = lib.optionalAttrs on { inherit ruler; };
      locked = lib.optionals on (
        map path [
          [
            "ruler"
            "storage"
          ]
          [
            "ruler"
            "rule_path"
          ]
          [
            "ruler"
            "wal"
            "dir"
          ]
          # With it on, the ruler reads `ruler_storage` and misses these files.
          [
            "storage_config"
            "use_thanos_objstore"
          ]
        ]
        ++ lib.optionals (builtins.isString alertmanagerUrl) [
          {
            path = [
              "ruler"
              "alertmanager_url"
            ];
            use = "deps.alertmanager";
          }
          {
            path = [
              "ruler"
              "enable_alertmanager_discovery"
            ];
            use = "deps.alertmanager";
          }
        ]
        ++ lib.optional recording (path [
          "ruler"
          "remote_write"
          "enabled"
        ])
        ++ lib.optional (remoteWriteUrl != null) {
          path = [
            "ruler"
            "remote_write"
            "clients"
            "prometheusServer"
          ];
          use = "deps.prometheusServer";
        }
      );
      # Loki applies flags after the config file, so each flag that sets a
      # path above is refused too, under the same conditions.
      flags =
        lib.optional on {
          families = [ "-ruler.storage" ];
          names = [
            "-ruler.rule-path"
            "-ruler.wal.dir"
          ]
          # A bucket refuses it already.
          ++ lib.optional (!onBucket) "-use-thanos-objstore";
          reason = "it overrides the ruler storage paths configured for the rules option.";
        }
        ++ lib.optional (builtins.isString alertmanagerUrl) {
          names = [
            "-ruler.alertmanager-url"
            "-ruler.alertmanager-discovery"
          ];
          reason = "it overrides the Alertmanager target derived from deps.alertmanager.";
        }
        ++ lib.optional recording {
          names = [ "-ruler.remote-write.enabled" ];
          reason = "it overrides ruler.remote_write.enabled, which this package sets for recording rules.";
        };
      problems = map (p: { option = "rules"; } // p) (tenantProblems ++ shapeProblems) ++ wiringProblems;
      files = lib.mapAttrs (
        _: tenantFiles:
        lib.mapAttrs (_: f: builtins.toJSON { groups = map renderGroup f.groups; }) tenantFiles
      ) rules;
    };
}
