# Tests for the monitoring packages: prometheus-operator, prometheus,
# alertmanager, grafana, node-exporter, kube-state-metrics, and
# prometheus-default-rules.
# Each cluster puts the package under test in `monitoring` beside a real
# prometheus-operator; the refusals are paired with a cluster that differs
# only in the refused value.

{
  lib,
  kixlib,
  mkCluster,
  baseInstances,
  netpolOn,
  manifests,
  ofKind,
  byName,
  evalFails,
  eval,
  storageClassImport,
  ...
}:

let
  pkg = name: (import ../../../packages/by-level.nix { inherit lib; }).byName.${name};

  show = builtins.toJSON;

  # What node-exporter's DaemonSet uses beyond the Pod Security floor. The
  # tests run it as `node-exporter` or `nx`.
  nodeExporterApproval = {
    hostNetwork = true;
    hostPID = true;
    hostPath = [ "/" ];
  };
  approveNodeExporter = lib.mapAttrs (
    name: instance:
    if name == "node-exporter" || name == "nx" then
      { approve = nodeExporterApproval; } // instance
    else
      instance
  );

  clusterWith =
    {
      instances ? { },
      extra ? { },
    }:
    mkCluster [
      { instances.dns = baseInstances.instances.dns; }
      {
        instances.monitoring = approveNodeExporter (
          lib.recursiveUpdate {
            prometheus-operator.package = pkg "prometheus-operator";
          } instances
        );
      }
      extra
    ];

  # The server instance is not named `prometheus`: an instance name answers
  # a dependency of that name, and `prometheus` is the operator's alias.
  server = config: {
    prometheus-server = {
      package = pkg "prometheus";
      inherit config;
    };
  };

  one = name: config: {
    ${name} = {
      package = pkg name;
      inherit config;
    };
  };

  grafanaAdmin = keys: {
    grafana-admin = {
      package = pkg "secret";
      aliases = [ "grafanaAdmin" ];
      config.stringData = lib.genAttrs keys (_: "test-only");
    };
  };
  grafanaWith =
    config:
    clusterWith {
      instances =
        one "grafana" config
        // grafanaAdmin [
          "admin-user"
          "admin-password"
        ];
    };

  kindIn = kind: cluster: ofKind kind (manifests cluster);
  prometheusCr = cluster: builtins.head (kindIn "Prometheus" cluster);
  alertmanagerCr = cluster: builtins.head (kindIn "Alertmanager" cluster);
  grafanaDeployment = cluster: byName "grafana" (kindIn "Deployment" cluster);
  grafanaIni = cluster: (byName "grafana-config" (kindIn "ConfigMap" cluster)).data."grafana.ini";
  ruleNamed = name: cluster: byName name (kindIn "PrometheusRule" cluster);
in
{
  # The config-reloader's pull policy comes from the Prometheus or
  # Alertmanager resource, so setting it on the operator is refused.
  monitoring-stack-operator-reloader-pull-policy-refused =
    (
      !(evalFails (clusterWith { }))
      && evalFails (clusterWith {
        instances.prometheus-operator.config.operandImages.prometheus-config-reloader.pullPolicy = "Always";
      })
    )
    || throw "the reloader pullPolicy refusal did not fire";

  # The CRDs and ClusterRole are vendored from one release; another minor
  # version is refused, a patch of the same minor is not.
  monitoring-stack-operator-tag-minor-refused =
    (
      !(evalFails (clusterWith {
        instances.prometheus-operator.config.image.tag = "v0.96.9";
      }))
      && evalFails (clusterWith {
        instances.prometheus-operator.config.image.tag = "v0.97.0";
      })
    )
    || throw "the image.tag minor refusal did not fire";

  # extraArgs appends flags and refuses the ones the package owns. It
  # refuses --kubelet-endpointslice when its last setting is true, in any
  # spelling Go's flag package reads.
  monitoring-stack-operator-owned-flags =
    let
      args =
        cluster:
        (builtins.head (byName "prometheus-operator" (kindIn "Deployment" cluster))
        .spec.template.spec.containers).args;
      plus = clusterWith { instances.prometheus-operator.config.extraArgs = [ "--log-level=debug" ]; };
    in
    (
      lib.last (args plus) == "--log-level=debug"
      && evalFails (clusterWith {
        instances.prometheus-operator.config.extraArgs = [ "--kubelet-service=default/k" ];
      })
      && !(evalFails (clusterWith {
        instances.prometheus-operator.config.extraArgs = [ "--kubelet-endpointslice=false" ];
      }))
      && evalFails (clusterWith {
        instances.prometheus-operator.config.extraArgs = [ "--kubelet-endpointslice" ];
      })
      && evalFails (clusterWith {
        instances.prometheus-operator.config.extraArgs = [ "--kubelet-endpointslice=true" ];
      })
      && !(evalFails (clusterWith {
        instances.prometheus-operator.config.extraArgs = [ "-kubelet-endpointslice=0" ];
      }))
      && !(evalFails (clusterWith {
        instances.prometheus-operator.config.extraArgs = [
          "--kubelet-endpointslice"
          "--kubelet-endpointslice=false"
        ];
      }))
      && evalFails (clusterWith {
        instances.prometheus-operator.config.extraArgs = [
          "--kubelet-endpointslice=false"
          "-kubelet-endpointslice"
        ];
      })
    )
    || throw "operator args: ${show (args plus)}";

  # Prometheus names the Alertmanager it binds, and only then; a dependency
  # that is not an alertmanager instance is refused.
  monitoring-stack-prometheus-alerting-from-dependency =
    let
      alone = prometheusCr (clusterWith {
        instances = server { };
      });
      paired = prometheusCr (clusterWith {
        instances = server { } // one "alertmanager" { };
      });
      imported =
        out:
        clusterWith {
          instances = server { } // {
            external-am = {
              package = eval.mkImport { inherit out; };
              aliases = [ "alertmanager" ];
            };
          };
        };
    in
    (
      !(alone.spec ? alerting)
      && alone.spec.enableAdminAPI == false
      &&
        paired.spec.alerting.alertmanagers == [
          {
            name = "alertmanager";
            namespace = "monitoring";
            port = "web";
            apiVersion = "v2";
          }
        ]
      && !(evalFails (imported {
        name = "am";
        namespace = "monitoring";
        portName = "web";
      }))
      && evalFails (imported {
        name = "am";
        serviceUrl = "http://am.example.com:9093";
      })
    )
    || throw "prometheus alerting: ${show paired.spec}";

  # Each instance renders its own governing Service over its own pods, so
  # two instances in one namespace do not share a Service, a self-scrape
  # target, or an Alertmanager.
  monitoring-stack-two-instances-in-one-namespace =
    let
      cluster = clusterWith {
        instances = {
          prom-a.package = pkg "prometheus";
          prom-b.package = pkg "prometheus";
          am-a.package = pkg "alertmanager";
          am-b.package = pkg "alertmanager";
        };
        # Each Prometheus binds one Alertmanager.
        extra =
          { ref, ... }:
          {
            instances.monitoring = {
              prom-a.deps.alertmanager = ref.monitoring.am-a;
              prom-b.deps.alertmanager = ref.monitoring.am-b;
            };
          };
      };
      ms = manifests cluster;
      svc = n: byName n (ofKind "Service" ms);
      cr = kind: n: byName n (ofKind kind ms);
      monitorSelector = n: (byName n (ofKind "ServiceMonitor" ms)).spec.selector.matchLabels;
    in
    (
      (svc "prom-a").spec.selector."operator.prometheus.io/name" == "prom-a"
      && (svc "prom-b").spec.selector."operator.prometheus.io/name" == "prom-b"
      && (svc "am-b").spec.selector.alertmanager == "am-b"
      && (svc "am-a").spec.publishNotReadyAddresses
      && (cr "Prometheus" "prom-a").spec.serviceName == "prom-a"
      && (cr "Alertmanager" "am-b").spec.serviceName == "am-b"
      && monitorSelector "prom-a" != monitorSelector "prom-b"
      && (builtins.head (cr "Prometheus" "prom-b").spec.alerting.alertmanagers).name == "am-b"
      && byName "prometheus-operated" (ofKind "Service" ms) == null
    )
    || throw "two instances: ${show (map (m: m.metadata.name) (ofKind "Service" ms))}";

  # The governing Service selects pods no Kix workload renders; its
  # operand-of annotation keeps the serviceSelectorFromWorkload rule quiet.
  monitoring-stack-operand-service-not-flagged =
    let
      cluster = clusterWith { instances = server { } // one "alertmanager" { }; };
      findings = builtins.filter (f: lib.hasSuffix "serviceSelectorFromWorkload" (f.rule or "")) (
        (cluster.scorecardReport or { findings = [ ]; }).findings
      );
    in
    findings == [ ] || throw "serviceSelectorFromWorkload findings: ${show findings}";

  # extraSpec reaches the resource; the paths the package sets are refused.
  monitoring-stack-prometheus-extra-spec =
    let
      spec =
        (prometheusCr (clusterWith {
          instances = server { extraSpec.retention = "30d"; };
        })).spec;
    in
    (
      spec.retention == "30d"
      && evalFails (clusterWith {
        instances = server { extraSpec.replicas = 3; };
      })
      && evalFails (clusterWith {
        instances = server { } // one "alertmanager" { };
        extra.instances.monitoring.prometheus-server.config.extraSpec.alerting = { };
      })
      && evalFails (clusterWith {
        instances = server { extraSpec.serviceName = "prometheus-operated"; };
      })
      && evalFails (clusterWith {
        instances = server { extraSpec.topologySpreadConstraints = [ ]; };
      })
    )
    || throw "prometheus extraSpec: ${show spec}";

  # Another scheduler may not apply the spread, so at `node` a Prometheus
  # or Alertmanager with several replicas may not name one in extraSpec.
  monitoring-stack-operand-scheduler-checked =
    let
      atNode = instances: {
        inherit instances;
        extra = {
          cluster.capabilities.multiNode = true;
          cluster.availability.default = "node";
        };
      };
      other.extraSpec.schedulerName = "other";
    in
    (
      evalFails (clusterWith (atNode (server other)))
      && evalFails (clusterWith (atNode (server { } // one "alertmanager" other)))
      && !evalFails (clusterWith (atNode (server { } // one "alertmanager" { })))
      && !evalFails (
        clusterWith (
          atNode (server {
            extraSpec.schedulerName = "default-scheduler";
          })
        )
      )
    )
    || throw "prometheus or alertmanager with another scheduler built at node";

  # With shards, each shard's replicas stay apart: the spread asks the
  # operator to add the shard label to its selector. The two replicas fit
  # two zones at `zone`.
  monitoring-stack-prometheus-shards =
    let
      zoned = {
        cluster.capabilities.multiNode = true;
        cluster.capabilities.availabilityZones = [
          "a"
          "b"
          "c"
        ];
      };
      specOf =
        config:
        (prometheusCr (clusterWith {
          instances = server config;
          extra = zoned;
        })).spec;
      sharded = specOf { extraSpec.shards = 2; };
      plain = specOf { };
      oneZone = {
        cluster.capabilities.multiNode = true;
        cluster.capabilities.availabilityZones = [
          "a"
          "b"
        ];
        cluster.availability.default = "zone";
      };
    in
    (
      builtins.all (c: c.additionalLabelSelectors == "OnShard") sharded.topologySpreadConstraints
      && builtins.all (c: !(c ? additionalLabelSelectors)) plain.topologySpreadConstraints
      && sharded.shards == 2
      && !evalFails (clusterWith {
        instances = server { };
        extra = oneZone;
      })
    )
    || throw "prometheus shards: ${show sharded.topologySpreadConstraints}";

  # storage.size gives a claim template, in the storageClasses
  # dependency's class when there is one.
  monitoring-stack-prometheus-storage =
    let
      specWith =
        instances:
        (prometheusCr (clusterWith {
          inherit instances;
        })).spec;
      withClass = specWith (
        server { storage.size = "20Gi"; }
        // {
          fast = storageClassImport "fast" // {
            aliases = [ "storageClasses" ];
          };
        }
      );
      withoutClass = specWith (server {
        storage.size = "20Gi";
      });
    in
    (
      withClass.storage.volumeClaimTemplate.spec == {
        accessModes = [ "ReadWriteOnce" ];
        resources.requests.storage = "20Gi";
        storageClassName = "fast";
      }
      && !(withoutClass.storage.volumeClaimTemplate.spec ? storageClassName)
      && !((specWith (server { })) ? storage)
    )
    || throw "prometheus storage: ${show withClass}";

  # The receivers in settings decide the world egress ports: the keys each
  # integration dials, then `global`'s, then its built-in address. Links in
  # the message (icon_url, client_url, Pushover's url) are not read. The
  # derivation is checked through its pure function and the policy through
  # its presence.
  monitoring-stack-alertmanager-receiver-ports =
    let
      portsOf = import ../../../packages/stable/victoria-metrics-alert/alertmanager-receiver-ports.nix {
        inherit lib;
        inherit (import ../../core/error.nix { inherit lib; }) fail;
      };
      fails = settings: !(builtins.tryEval (builtins.deepSeq (portsOf settings) true)).success;
      only = name: configs: {
        receivers = [ ({ inherit name; } // configs) ];
      };
      routed = {
        global.smtp_smarthost = "smtp.example.com:25";
        receivers = [
          { name = "null"; }
          {
            name = "team";
            slack_configs = [ { api_url_file = "/etc/alertmanager/secrets/slack/url"; } ];
            webhook_configs = [ { url = "http://[fd00::1]:8080/alert"; } ];
            pagerduty_configs = [ { routing_key_file = "/etc/alertmanager/secrets/pd/key"; } ];
            email_configs = [
              { to = "ops@example.com"; }
              {
                to = "dev@example.com";
                smarthost = "mail.example.com:587";
              }
            ];
          }
        ];
      };
      am =
        settings:
        clusterWith {
          instances = one "alertmanager" { inherit settings; };
          extra = netpolOn // {
            cluster.availability.default = "none";
          };
        };
      egress = cluster: byName "alertmanager-egress" (manifests cluster);
    in
    (
      portsOf routed == [
        25
        443
        587
        8080
      ]
      && portsOf { receivers = [ { name = "null"; } ]; } == [ ]
      # A Slack webhook from a file, beside an icon on another port.
      &&
        portsOf (
          only "slack" {
            slack_configs = [
              {
                api_url_file = "/etc/alertmanager/secrets/s/url";
                icon_url = "https://cdn.example.com:8443/icon.png";
              }
            ];
          }
        ) == [ 443 ]
      # PagerDuty's documented templated client_url is a link, not an address.
      &&
        portsOf (
          only "pd" {
            pagerduty_configs = [
              {
                routing_key_file = "/etc/alertmanager/secrets/pd/key";
                client_url = ''{{ template "pagerduty.default.clientURL" . }}'';
              }
            ];
          }
        ) == [ 443 ]
      &&
        portsOf (
          {
            global.pagerduty_url = "https://events.example.com:8443/v2/enqueue";
          }
          // only "pd" { pagerduty_configs = [ { routing_key_file = "/k"; } ]; }
        ) == [ 8443 ]
      &&
        portsOf (
          only "push" {
            pushover_configs = [
              {
                user_key_file = "/u";
                token_file = "/t";
                url = "https://status.example.com:9999";
              }
            ];
          }
        ) == [ 443 ]
      && egress (am null) == null
      && egress (am routed) != null
      && fails (only "mail" { email_configs = [ { to = "ops@example.com"; } ]; })
      && fails (only "hook" { webhook_configs = [ { url = "hooks.example.com/alert"; } ]; })
      && fails (only "hook" { webhook_configs = [ { url = "https://{{ .x }}:8443/alert"; } ]; })
      && fails (only "hook" { webhook_configs = [ { send_resolved = true; } ]; })
      && fails (only "x" { carrier_pigeon_configs = [ { } ]; })
    )
    || throw "alertmanager receiver ports: ${show (portsOf routed)}";

  # A credential written inline in settings is refused; its `_file` form is
  # not.
  monitoring-stack-alertmanager-inline-secrets =
    let
      am =
        receiver:
        clusterWith {
          instances = one "alertmanager" {
            settings = {
              route.receiver = "r";
              receivers = [ ({ name = "r"; } // receiver) ];
            };
          };
        };
    in
    (
      !(evalFails (am {
        slack_configs = [
          {
            api_url_file = "/etc/alertmanager/secrets/slack/url";
            http_config.basic_auth = {
              username = "u";
              password_file = "/etc/alertmanager/secrets/slack/password";
            };
          }
        ];
      }))
      && evalFails (am {
        slack_configs = [ { api_url = "https://hooks.slack.com/services/x"; } ];
      })
      && evalFails (am {
        email_configs = [
          {
            to = "ops@example.com";
            smarthost = "smtp.example.com:587";
            auth_password = "x";
          }
        ];
      })
      && evalFails (am {
        webhook_configs = [
          {
            url = "https://hooks.example.com/";
            http_config.basic_auth.password = "x";
          }
        ];
      })
    )
    || throw "the inline-credential refusal did not fire";

  # The configuration Secret is the resource's configSecret, and extraSpec
  # may not replace it.
  monitoring-stack-alertmanager-config-secret =
    let
      spec =
        (alertmanagerCr (clusterWith {
          instances = one "alertmanager" { };
        })).spec;
    in
    (
      spec.configSecret == "alertmanager-config"
      && evalFails (clusterWith {
        instances = one "alertmanager" { extraSpec.configSecret = "other"; };
      })
      && evalFails (clusterWith {
        instances = one "alertmanager" { extraSpec.alertmanagerConfiguration.name = "other"; };
      })
      && evalFails (clusterWith {
        instances = one "alertmanager" { extraSpec.serviceName = "alertmanager-operated"; };
      })
    )
    || throw "alertmanager configSecret: ${show spec}";

  # The administrator's secret must declare both keys.
  monitoring-stack-grafana-admin-keys =
    (
      !(evalFails (grafanaWith { }))
      && evalFails (clusterWith {
        instances = one "grafana" { } // grafanaAdmin [ "admin-password" ];
      })
    )
    || throw "the grafanaAdmin key check did not fire";

  # A datasource may not reuse the name or uid of a wired one.
  monitoring-stack-grafana-datasource-clash =
    let
      withProm =
        datasources:
        clusterWith {
          instances =
            one "grafana" { inherit datasources; }
            // server { }
            // grafanaAdmin [
              "admin-user"
              "admin-password"
            ];
        };
    in
    (
      !(evalFails (withProm [
        {
          name = "Tempo";
          type = "tempo";
          uid = "tempo";
        }
      ]))
      && evalFails (withProm [
        {
          name = "Other";
          type = "prometheus";
          uid = "prometheus";
        }
      ])
    )
    || throw "the datasource clash check did not fire";

  # A secureJsonData value must be a reference Grafana expands, because the
  # datasources ConfigMap is not secret.
  monitoring-stack-grafana-datasource-inline-secret =
    let
      withSecure =
        secureJsonData:
        grafanaWith {
          datasources = [
            {
              name = "Tempo";
              type = "tempo";
              inherit secureJsonData;
            }
          ];
        };
    in
    (
      !(evalFails (withSecure {
        httpHeaderValue1 = "Bearer $TEMPO_TOKEN";
        tlsClientKey = "$__file{/etc/secrets/tempo/key}";
      }))
      && evalFails (withSecure {
        httpHeaderValue1 = "Bearer abc";
      })
    )
    || throw "the inline datasource secret refusal did not fire";

  # A wired datasource from a kix.mkImport needs out.serviceUrl.
  monitoring-stack-grafana-imported-datasources =
    let
      withImport =
        alias: out:
        clusterWith {
          instances =
            one "grafana" { }
            // grafanaAdmin [
              "admin-user"
              "admin-password"
            ]
            // {
              external = {
                package = eval.mkImport { inherit out; };
                aliases = [ alias ];
              };
            };
        };
    in
    (
      !(evalFails (withImport "alertmanager" { serviceUrl = "http://am.example.com:9093"; }))
      && evalFails (withImport "alertmanager" { name = "am"; })
      && !(evalFails (withImport "prometheusServer" { serviceUrl = "http://prom.example.com:9090"; }))
      && evalFails (withImport "prometheusServer" { name = "prom"; })
    )
    || throw "the imported datasource checks did not fire";

  # The Prometheus datasource names the interval at which the server scrapes,
  # and leaves it out for an import that does not say.
  monitoring-stack-grafana-scrape-interval =
    let
      interval =
        prometheus:
        let
          cluster = clusterWith {
            instances =
              one "grafana" { }
              // prometheus
              // grafanaAdmin [
                "admin-user"
                "admin-password"
              ];
          };
          sources = builtins.fromJSON (
            builtins.unsafeDiscardStringContext
              (byName "grafana-datasources" (kindIn "ConfigMap" cluster)).data."datasources.yaml"
          );
        in
        (lib.findFirst (d: d.uid == "prometheus") null sources.datasources).jsonData.timeInterval or null;
      imported = out: {
        external = {
          package = eval.mkImport {
            out = {
              serviceUrl = "http://prom.example.com:9090";
            }
            // out;
          };
          aliases = [ "prometheusServer" ];
        };
      };
      found = map interval [
        (server { })
        (server { extraSpec.scrapeInterval = "1m"; })
        (imported { scrapeInterval = "45s"; })
        (imported { })
      ];
    in
    found == [
      "30s"
      "1m"
      "45s"
      null
    ]
    || throw "the datasource's scrape interval: ${show found}";

  # Grafana's pod gets the class of deps.priorityClass, and none without it.
  monitoring-stack-grafana-priority-class =
    let
      podClass =
        deps:
        let
          cluster = clusterWith {
            instances =
              one "grafana" { }
              // {
                shown-first = {
                  package = pkg "priority-class";
                  config.value = 1000;
                };
              }
              // grafanaAdmin [
                "admin-user"
                "admin-password"
              ];
            extra =
              { ref, ... }:
              {
                instances.monitoring.grafana.deps = deps ref;
              };
          };
        in
        (byName "grafana" (kindIn "Deployment" cluster)).spec.template.spec.priorityClassName or null;
      found = [
        (podClass (_: { }))
        (podClass (ref: {
          priorityClass = ref.monitoring.shown-first;
        }))
      ];
    in
    found == [
      null
      "shown-first"
    ]
    || throw "Grafana's priority class: ${show found}";

  # The Loki datasource sends lokiDatasource.tenants as X-Scope-OrgID, one
  # tenant or several joined with `|`. It is required when the provider has
  # tenants on, refused when it has them off, and refused for several when
  # the provider has queries across tenants off. A provider that leaves
  # `tenants` out, such as an import with only serviceUrl, takes any.
  monitoring-stack-grafana-loki-tenants =
    let
      withLoki =
        out: tenants:
        clusterWith {
          instances =
            one "grafana" { lokiDatasource.tenants = tenants; }
            // grafanaAdmin [
              "admin-user"
              "admin-password"
            ]
            // {
              loki.package = eval.mkImport { inherit out; };
            };
        };
      url = "http://loki.example.net:3100";
      on = across: {
        serviceUrl = url;
        tenants = {
          enabled = true;
          multiTenantQueries = across;
        };
      };
      off = {
        serviceUrl = url;
        tenants.enabled = false;
      };
      lokiDs =
        cluster:
        lib.findFirst (d: d.type == "loki") null
          (builtins.fromJSON
            (byName "grafana-datasources" (kindIn "ConfigMap" cluster)).data."datasources.yaml"
          ).datasources;
      one' = lokiDs (withLoki (on false) [ "team-a" ]);
      both = lokiDs (
        withLoki (on true) [
          "team-a"
          "team-b"
        ]
      );
      plain = lokiDs (withLoki { serviceUrl = url; } [ ]);
    in
    (
      one'.jsonData.httpHeaderName1 == "X-Scope-OrgID"
      && one'.secureJsonData.httpHeaderValue1 == "team-a"
      && both.secureJsonData.httpHeaderValue1 == "team-a|team-b"
      && !(plain ? jsonData)
      && !(plain ? secureJsonData)
      && plain.url == url
      && evalFails (withLoki (on false) [ ])
      && evalFails (withLoki off [ "team-a" ])
      && !(evalFails (withLoki off [ ]))
      && evalFails (
        withLoki (on false) [
          "team-a"
          "team-b"
        ]
      )
      && !(evalFails (
        withLoki { serviceUrl = url; } [
          "team-a"
          "team-b"
        ]
      ))
      && evalFails (withLoki { serviceUrl = url; } [ "a|b" ])
      && evalFails (withLoki { serviceUrl = ""; } [ ])
    )
    || throw "grafana loki tenants: ${
      builtins.toJSON [
        one'
        both
        plain
      ]
    }";

  # The sidecars need a source to read.
  monitoring-stack-grafana-sidecar-sources =
    let
      noSources = {
        configMaps = false;
        secrets = false;
      };
    in
    (
      !(evalFails (grafanaWith {
        sidecar = {
          sources = noSources;
          dashboards.enabled = false;
          datasources.enabled = false;
        };
      }))
      && evalFails (grafanaWith {
        sidecar.sources = noSources;
      })
    )
    || throw "the sidecar source assertion did not fire";

  # settings merges over the package's grafana.ini, null removes a key, and
  # the keys the package owns are refused.
  monitoring-stack-grafana-settings =
    let
      ini = grafanaIni (grafanaWith {
        settings = {
          server.root_url = "https://grafana.example.com";
          log.mode = null;
        };
      });
    in
    (
      lib.hasInfix "root_url = https://grafana.example.com" ini
      && !(lib.hasInfix "mode = console" ini)
      && lib.hasInfix "reporting_enabled = false" ini
      && evalFails (grafanaWith {
        settings.paths.data = "/data";
      })
      && evalFails (grafanaWith {
        settings.security.admin_password = "x";
      })
      && evalFails (grafanaWith {
        env.GF_SECURITY_ADMIN_PASSWORD = "x";
      })
      # A line break would add sections past the locks.
      && evalFails (grafanaWith {
        settings.server.domain = "x\n[security]\nadmin_password = y";
      })
      && evalFails (grafanaWith {
        settings."auth]\n[security" = { };
      })
      && evalFails (grafanaWith {
        settings.server."a = b" = "c";
      })
    )
    || throw "grafana.ini: ${ini}";

  # With the datasources sidecar off, the ConfigMap is mounted directly and
  # carries no sidecar label.
  monitoring-stack-grafana-datasources-without-sidecar =
    let
      cluster = grafanaWith { sidecar.datasources.enabled = false; };
      volumes = (grafanaDeployment cluster).spec.template.spec.volumes;
      cm = byName "grafana-datasources" (kindIn "ConfigMap" cluster);
    in
    (
      builtins.any (v: (v.configMap.name or null) == "grafana-datasources") volumes
      && !((cm.metadata.labels or { }) ? grafana_datasource)
    )
    || throw "grafana volumes: ${show volumes}";

  # The rules name the scrape targets' jobs; the Alertmanager group needs an
  # Alertmanager, and an unknown alert in ruleOverrides is refused. An alert
  # that is off takes its group along when it is the only one there.
  monitoring-stack-default-rules-jobs =
    let
      rules =
        instances:
        clusterWith {
          instances = one "prometheus-default-rules" { } // instances;
          # The bridge Services live in kube-system, which an instance there
          # declares.
          extra.instances.kube-system.placeholder = {
            package = pkg "secret";
            config.stringData.unused = "test-only";
          };
        };
      full = rules (
        server { }
        // one "alertmanager" { }
        // {
          ksm.package = pkg "kube-state-metrics";
          nx.package = pkg "node-exporter";
        }
      );
      text = cluster: name: builtins.toJSON (ruleNamed "prometheus-default-rules-${name}" cluster);
      alertsOff = rules (
        one "prometheus-default-rules" {
          ruleOverrides = {
            ConfigReloaderSidecarErrors.enabled = false;
            KubeletClientCertificateExpiration.enabled = false;
          };
        }
      );
      kubelet = text alertsOff "kubernetes-system-kubelet";
    in
    (
      lib.hasInfix ''job=\"ksm\"'' (text full "kube-state-metrics")
      && lib.hasInfix ''job=\"nx\"'' (text full "node-exporter")
      && !(lib.hasInfix ''job=\"node-exporter\"'' (text full "node-exporter"))
      && lib.hasInfix ''job=\"prometheus-server\",namespace=\"monitoring\"'' (text full "prometheus")
      && lib.hasInfix ''job=\"alertmanager\",namespace=\"monitoring\"'' (text full "alertmanager.rules")
      && lib.hasInfix ''job=\"prometheus-operator\",namespace=\"monitoring\"'' (
        text full "prometheus-operator"
      )
      && ruleNamed "prometheus-default-rules-alertmanager.rules" (rules { }) == null
      && evalFails (
        rules (one "prometheus-default-rules" { ruleOverrides.NoSuchAlert.labels.severity = "info"; })
      )
      && evalFails (rules (one "prometheus-default-rules" { ruleOverrides.NoSuchAlert.enabled = false; }))
      && lib.hasInfix "KubeletServerCertificateExpiration" kubelet
      && !(lib.hasInfix "KubeletClientCertificateExpiration" kubelet)
      && lib.hasInfix "(reloader_last_reload_successful" (text (rules { }) "config-reloaders")
      && ruleNamed "prometheus-default-rules-config-reloaders" alertsOff == null
      && !(evalFails (
        rules (one "prometheus-default-rules" { ruleOverrides.Watchdog.labels.severity = "info"; })
      ))
    )
    || throw "default rules: ${text full "kube-state-metrics"}";

  # A monitor's endpoint merges over the package's, and the port and path
  # the bridge Service and the rules read are refused.
  monitoring-stack-default-rules-endpoint-lock =
    let
      rules =
        endpoint:
        clusterWith {
          instances = one "prometheus-default-rules" { monitors.coredns = { inherit endpoint; }; };
          extra.instances.kube-system.placeholder = {
            package = pkg "secret";
            config.stringData.unused = "test-only";
          };
        };
      monitor = byName "prometheus-default-rules-coredns" (
        kindIn "ServiceMonitor" (rules {
          interval = "1m";
        })
      );
    in
    (
      (builtins.head monitor.spec.endpoints).interval == "1m"
      && evalFails (rules {
        port = "metrics";
      })
      && evalFails (rules {
        path = "/other";
      })
    )
    || throw "default-rules endpoint: ${show monitor}";

  # A control-plane monitor turned off takes the rule groups that read only
  # its series with it. A managed coredns that scrapes itself drops the
  # CoreDNS bridge monitor, which would scrape the same pods again.
  monitoring-stack-default-rules-monitor-off =
    let
      placeholder.instances.kube-system.placeholder = {
        package = pkg "secret";
        config.stringData.unused = "test-only";
      };
      rules =
        config:
        clusterWith {
          instances = one "prometheus-default-rules" config;
          extra = placeholder;
        };
      names = kind: cluster: map (m: m.metadata.name) (kindIn kind cluster);
      on = rules { };
      off = rules {
        monitors.kubeScheduler.enabled = false;
        monitors.etcd.enabled = false;
      };
      withCoredns =
        metrics:
        mkCluster [
          {
            instances.kube-system.coredns = {
              package = pkg "coredns";
              config = {
                clusterIP = "10.96.0.10";
                metrics.enabled = metrics;
              };
            };
            instances.monitoring = {
              prometheus-operator.package = pkg "prometheus-operator";
            }
            // one "prometheus-default-rules" { };
          }
        ];
      bridged =
        cluster: builtins.elem "prometheus-default-rules-coredns" (names "ServiceMonitor" cluster);
    in
    (
      builtins.elem "prometheus-default-rules-kubernetes-system-scheduler" (names "PrometheusRule" on)
      && builtins.elem "prometheus-default-rules-etcd" (names "PrometheusRule" on)
      && !(builtins.elem "prometheus-default-rules-kubernetes-system-scheduler" (
        names "PrometheusRule" off
      ))
      && !(builtins.elem "prometheus-default-rules-kube-scheduler.rules" (names "PrometheusRule" off))
      && !(builtins.elem "prometheus-default-rules-etcd" (names "PrometheusRule" off))
      && !(builtins.elem "prometheus-default-rules-kube-scheduler" (names "ServiceMonitor" off))
      && builtins.elem "prometheus-default-rules-kubernetes-system" (names "PrometheusRule" off)
      && bridged on
      && !(bridged (withCoredns true))
      && bridged (withCoredns false)
    )
    || throw "default-rules monitors off: ${show (names "PrometheusRule" off)}";

  # The monitoring module gives Loki the claim `loki-storage` while Loki
  # runs one replica: without a bucket, or with one at availability
  # `none`. With `monitoring.loki.s3Bucket` above `none`, Loki runs three
  # replicas on claims of `storageSize`, and the module adds no claim.
  monitoring-stack-module-loki-shapes =
    let
      packages = import ../../../packages { inherit lib; };
      withLoki =
        {
          bucket,
          level ? "node",
          # The loki instance's own level, which overrides the cluster's.
          lokiLevel ? null,
        }:
        manifests (mkCluster [
          ../../../modules/experimental/monitoring.nix
          (
            { ref, ... }:
            {
              _module.args.packages = packages;
              cluster.availability.default = level;
              monitoring = {
                enabled = true;
                grafana.enabled = false;
                loki = {
                  enabled = true;
                  storageSize = "4Gi";
                }
                // lib.optionalAttrs bucket { s3Bucket = "logs-bucket"; };
                lokiLogs.enabled = false;
              };
              cluster.roles.storageClasses.binding = "shadowable";
              instances.kube-system.platform-storage.package = eval.mkImport {
                kind = "StorageClass";
                apiVersion = "storage.k8s.io/v1";
                roles = [ "storageClasses" ];
                out = {
                  name = "standard";
                  storageClassName = "standard";
                };
              };
              instances.monitoring-system = {
                node-exporter.approve = nodeExporterApproval;
              }
              // lib.optionalAttrs bucket {
                loki = {
                  config.bucketFrom = "2024-01-01";
                }
                // lib.optionalAttrs (lokiLevel != null) { availability = lokiLevel; };
                logs-bucket-key = {
                  package = pkg "secret";
                  config.stringData = {
                    accessKeyId = "test-only";
                    secretAccessKey = "test-only";
                  };
                };
                logs-bucket.package = eval.mkImport {
                  scope = "namespace";
                  out = {
                    url = "https://s3.example.net";
                    bucket = "logs";
                    region = "eu-west-1";
                    credentials = ref.monitoring-system.logs-bucket-key;
                  };
                };
              };
            }
          )
        ]);
      shape =
        ms:
        let
          sts = byName "loki" (ofKind "StatefulSet" ms);
        in
        {
          inherit (sts.spec) replicas;
          claim = (byName "loki-storage" (ofKind "PersistentVolumeClaim" ms)) != null;
          templateSize =
            (builtins.head (sts.spec.volumeClaimTemplates or [ { spec.resources.requests.storage = null; } ]))
            .spec.resources.requests.storage;
        };
      got = {
        plain = shape (withLoki {
          bucket = false;
        });
        bucket = shape (withLoki {
          bucket = true;
        });
        bucketAtNone = shape (withLoki {
          bucket = true;
          level = "none";
        });
        # The instance held at one pod, as for the delete API, on a cluster
        # at `node`.
        bucketInstanceAtNone = shape (withLoki {
          bucket = true;
          lokiLevel = "none";
        });
        # The instance raised above a cluster at `none`.
        bucketInstanceAtPod = shape (withLoki {
          bucket = true;
          level = "none";
          lokiLevel = "pod";
        });
      };
    in
    got == {
      plain = {
        replicas = 1;
        claim = true;
        templateSize = null;
      };
      bucket = {
        replicas = 3;
        claim = false;
        templateSize = "4Gi";
      };
      bucketAtNone = {
        replicas = 1;
        claim = true;
        templateSize = null;
      };
      bucketInstanceAtNone = {
        replicas = 1;
        claim = true;
        templateSize = null;
      };
      bucketInstanceAtPod = {
        replicas = 3;
        claim = false;
        templateSize = "4Gi";
      };
    }
    || throw "monitoring module loki shapes: ${show got}";

  # The monitoring module turns off the monitors whose targets kind and a
  # managed control plane hide.
  monitoring-stack-module-unreachable-monitors =
    let
      packages = import ../../../packages { inherit lib; };
      monitorsOn =
        cluster:
        map (m: m.metadata.name) (
          kindIn "ServiceMonitor" (mkCluster [
            ../../../modules/experimental/monitoring.nix
            {
              _module.args.packages = packages;
              monitoring = {
                enabled = true;
                grafana.enabled = false;
                defaultRules.enabled = true;
              };
              instances.monitoring-system.node-exporter.approve = nodeExporterApproval;
              instances.kube-system.placeholder = {
                package = pkg "secret";
                config.stringData.unused = "test-only";
              };
            }
            cluster
          ])
        );
      kind = monitorsOn { cluster.provider = "kind"; };
      managed = monitorsOn { cluster.capabilities.managedControlPlane = true; };
      plain = monitorsOn { };
      has = name: ms: builtins.elem "default-rules-${name}" ms;
    in
    (
      builtins.all (n: has n plain) [
        "kube-etcd"
        "kube-scheduler"
        "kube-controller-manager"
        "kube-proxy"
      ]
      && !(builtins.any (n: has n kind) [
        "kube-etcd"
        "kube-scheduler"
        "kube-controller-manager"
        "kube-proxy"
      ])
      && !(builtins.any (n: has n managed) [
        "kube-etcd"
        "kube-scheduler"
        "kube-controller-manager"
      ])
      && has "kube-proxy" managed
      && has "coredns" kind
    )
    || throw "monitoring module monitors: kind ${show kind}, managed ${show managed}";

  # node-exporter renders its disk alerts unless the cluster runs the
  # default rules, which carry alerts of the same names.
  monitoring-stack-node-exporter-alerts =
    let
      alertsOf =
        cfg:
        let
          rules = ruleNamed "nx-alerts" (clusterWith {
            instances.nx = {
              package = pkg "node-exporter";
              config = cfg;
            };
          });
        in
        map (r: r.alert) (builtins.head rules.spec.groups).rules;
      down = ruleNamed "nx-alerts" (clusterWith {
        instances.nx = {
          package = pkg "node-exporter";
          config.metrics.hostAlerts = false;
        };
      });
    in
    (
      alertsOf { } == [
        "NodeExporterDown"
        "NodeFilesystemAlmostOutOfSpace"
        "NodeFilesystemSpaceFillingUp"
      ]
      && alertsOf { metrics.hostAlerts = false; } == [ "NodeExporterDown" ]
      &&
        (builtins.head (builtins.head down.spec.groups).rules).expr
        == ''sum by (namespace, service) (up{namespace="monitoring", service="nx"}) == 0 or absent(up{namespace="monitoring", service="nx"})''
    )
    || throw "node-exporter alerts: ${show (alertsOf { })}";

  # kube-state-metrics refuses the flags its probes and Service read.
  monitoring-stack-kube-state-metrics-owned-flags =
    (
      !(evalFails (clusterWith {
        instances = one "kube-state-metrics" { extraArgs = [ "--resources=pods" ]; };
      }))
      && evalFails (clusterWith {
        instances = one "kube-state-metrics" { extraArgs = [ "--port=9000" ]; };
      })
    )
    || throw "the kube-state-metrics flag refusal did not fire";

  # node-exporter refuses the flags its probes, Service, and host mounts
  # read.
  monitoring-stack-node-exporter-owned-flags =
    let
      withArgs = extraArgs: clusterWith { instances = one "node-exporter" { inherit extraArgs; }; };
    in
    (
      !(evalFails (withArgs [ "--collector.systemd" ]))
      && evalFails (withArgs [ "--web.listen-address=:9200" ])
      && evalFails (withArgs [ "--path.sysfs=/sys" ])
      && evalFails (withArgs [ "--collector.textfile.directory=/tmp" ])
    )
    || throw "the node-exporter flag refusal did not fire";

  # A cluster that declares a Kubernetes version older than the
  # prometheus-operator CRDs accept is refused, and upstream states no newest
  # version, so a newer one is accepted. The meta check is
  # called directly, because a failed meta assertion fails the cluster
  # before its messages can be read.
  monitoring-stack-operator-k8s-range =
    let
      metaLib = import ../../meta.nix { inherit lib; };
      meta =
        (import ../../../packages/experimental/prometheus-operator {
          inherit lib;
          kix = kixlib;
          scope = {
            instanceName = "prometheus-operator";
            namespaceName = "monitoring";
          };
        }).meta;
      refusals =
        k8sVersion:
        map (a: a.message) (
          builtins.filter (a: !a.assertion) (
            (metaLib.checkMetaStatic {
              packageMeta = meta;
              instanceName = "prometheus-operator";
              namespaceName = "monitoring";
              clusterConfig = { inherit k8sVersion; };
              resolvedDepMeta = { };
              resolutionIndex.byKey = { };
            }).assertions
          )
        );
      refused = v: builtins.any (lib.hasInfix "requires Kubernetes 1.29 or later") (refusals v);
    in
    (refused "1.28" && refusals "1.38.0" == [ ] && refusals "1.29" == [ ] && refusals null == [ ])
    || throw "prometheus-operator k8s range: 1.28 ${show (refusals "1.28")}, 1.29 ${show (refusals "1.29")}, 1.38.0 ${show (refusals "1.38.0")}";
}
