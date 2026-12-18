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
      description = "attribute set of ${elemType.description} whose names are letters, digits, and `_`, not starting with a digit";
    };

  rule = lib.types.submodule {
    options = {
      alert = lib.mkOption {
        type = lib.types.nullOr lib.types.nonEmptyStr;
        default = null;
        description = "Name of the alert this rule raises. Set exactly one of `alert` and `record`.";
      };
      # Loki 3.7.11 refuses a file whose recording rule names a series
      # outside this pattern, or whose label or annotation names fall
      # outside `labelName` below.
      record = lib.mkOption {
        type = lib.types.nullOr (lib.types.strMatching "[a-zA-Z_:][a-zA-Z0-9_:]*");
        default = null;
        description = "Name of the series this recording rule writes through remote write: letters, digits, `_`, and `:`, not starting with a digit. Set exactly one of `alert` and `record`.";
      };
      expr = lib.mkOption {
        type = lib.types.nonEmptyStr;
        example = ''sum by (namespace) (rate({namespace="shop"} |= "error" [5m])) > 1'';
        description = "LogQL metric query the rule evaluates.";
      };
      for = lib.mkOption {
        type = lib.types.nullOr kix.types.promDuration;
        default = null;
        description = "How long the alert's condition holds before it fires. Alerts only.";
      };
      labels = lib.mkOption {
        type = namedAttrs lib.types.str;
        default = { };
        description = "Labels added to the alert or the recorded series.";
      };
      annotations = lib.mkOption {
        type = namedAttrs lib.types.str;
        default = { };
        description = "Annotations on the alert, such as `summary` and `description`. Alerts only.";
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
        description = "How often the group's rules run. Null uses the ruler's `evaluation_interval` (1m).";
      };
      limit = lib.mkOption {
        type = lib.types.nullOr lib.types.ints.unsigned;
        default = null;
        description = "Most alerts or series one run of a rule may produce. Null or 0 sets no limit.";
      };
      rules = lib.mkOption {
        type = lib.types.listOf rule;
        description = "The group's rules, run in order.";
      };
    };
  };

  file = lib.types.submodule {
    options.groups = lib.mkOption {
      type = lib.types.listOf group;
      description = "Rule groups, in Prometheus rule file format.";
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
      Rules for Loki's ruler, as `rules.<tenant>.<file>`, each file a set
      of rule groups. The ruler runs each tenant's rules over that
      tenant's logs. Without `tenants.enabled` the only tenant is `fake`.
      A tenant ID here is also the name of a ConfigMap and a volume, so it
      is lowercase letters, digits, and `-`, at most 57 characters.

      An alerting rule (`alert`) sends to the `alertmanager` dependency,
      found by DNS SRV record, or to its `out.serviceUrl` when the
      provider names no `portName` and `fqdn`, such as a `kix.mkImport`.
      Without the dependency it sends to `settings.ruler.alertmanager_url`. A recording
      rule (`record`) writes through remote write to the `prometheusServer`
      dependency's `out.remoteWriteUrl`, or to the clients in
      `settings.ruler.remote_write.clients` without one. The build checks
      each file's shape. It does not parse the LogQL in `expr`, which Loki
      checks when it loads the file.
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
                ruleName =
                  if r.alert != null then
                    r.alert
                  else if r.record != null then
                    r.record
                  else
                    r.expr;
                what = "${f.where}, group ${builtins.toJSON g.name}, rule ${builtins.toJSON ruleName}";
              in
              if (r.alert == null) == (r.record == null) then
                [
                  {
                    message = "${what} sets ${
                      if r.alert == null then "neither alert nor record" else "both alert and record"
                    }. A rule is either an alerting rule or a recording rule.";
                    fix = "Set exactly one of alert and record on the rule.";
                  }
                ]
              else if r.record != null && (r.for != null || r.annotations != { }) then
                [
                  {
                    message = "${what} is a recording rule and sets ${
                      if r.for != null then "for" else "annotations"
                    }, which only an alerting rule takes. Loki refuses the file.";
                    fix = "Remove it from the rule, or make the rule an alerting rule with alert.";
                  }
                ]
              else
                [ ]
            ) g.rules
          ) f.groups;
        in
        lib.optional (!fileName f.file) {
          message = "${f.where} is not a usable file name. The ruler reads each file of a tenant's rule directory, and a name must start with a letter, a digit, `_`, or `-`, and hold only those and `.`.";
          fix = "Rename the file.";
        }
        ++ map (n: {
          message = "${f.where} has more than one group named ${builtins.toJSON n}. Loki refuses a file that repeats a group name.";
          fix = "Rename one of the groups.";
        }) repeated
        ++ map (p: p // { option = "rules"; }) ruleProblems
      ) files;

      tenantProblems =
        map (t: {
          message = "rules names the tenant ${builtins.toJSON t}, which cannot name the ConfigMap and volume that hold its rules. A tenant here is lowercase letters, digits, and -, at most 57 characters, starting and ending with a letter or digit.";
          fix = "Use a tenant ID of that form.";
        }) (builtins.filter (t: !(validTenant t && dnsLabel t)) tenants)
        ++ lib.optional (!config.tenants.enabled && tenants != [ "fake" ] && on) {
          message = "rules names ${
            lib.concatMapStringsSep ", " builtins.toJSON (builtins.filter (t: t != "fake") tenants)
          }, but tenants.enabled is false, so every log belongs to the tenant \"fake\" and the ruler would run those rules over nothing.";
          fix = "Set tenants.enabled = true, or key the rules under \"fake\".";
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
          message = "deps.alertmanager resolved to an instance whose out has no portName and fqdn, and no serviceUrl, so the ruler has no address to send alerts to.";
          fix = "Wire an alertmanager instance from packages.experimental.alertmanager, or give the kix.mkImport out.serviceUrl, the Alertmanager's base URL.";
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
              message = "rules holds an alerting rule, but nothing receives its alerts: this instance has no alertmanager dependency and settings.ruler.alertmanager_url is not set.";
              fix = "Wire an alertmanager instance with deps.alertmanager = ref.<namespace>.<instance>, or set settings.ruler.alertmanager_url.";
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
              message = "rules holds a recording rule, but its series have nowhere to go: ${
                if prometheusServer == null then
                  "this instance has no prometheusServer dependency"
                else
                  "deps.prometheusServer resolved to an instance without out.remoteWriteUrl, which takes no remote write (the prometheus package does not)"
              }, and settings.ruler.remote_write.clients is not set.";
              fix = "Wire an instance that takes Prometheus remote write, such as a victoria-metrics-cluster, with deps.prometheusServer = ref.<namespace>.<instance>, or set settings.ruler.remote_write.clients.";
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
          reason = "it overrides the ruler storage this package sets for `rules`.";
        }
        ++ lib.optional (builtins.isString alertmanagerUrl) {
          names = [
            "-ruler.alertmanager-url"
            "-ruler.alertmanager-discovery"
          ];
          reason = "it overrides ruler.alertmanager_url, which this package derives from deps.alertmanager.";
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
