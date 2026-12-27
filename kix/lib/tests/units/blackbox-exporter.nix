# Tests for the blackbox-exporter package: the scrape each probe becomes, the
# alerts, the module configuration, and what it refuses.
# Loaded by ../default.nix with the other files in this directory.

{
  lib,
  mkCluster,
  manifests,
  ofKind,
  byName,
  alertRulesOf,
  allSelect,
  prometheusStub,
  eval,
  evalFails,
  ...
}:

let
  exporter = import ../../../packages/experimental/blackbox-exporter;
  secretPackage = import ../../../packages/stable/secret;
  ciliumPackage = import ../../../packages/experimental/cilium;

  clusterWith =
    {
      config ? { },
      prometheus ? true,
      modules ? [ ],
      instances ? { },
    }:
    mkCluster (
      [
        {
          instances.monitoring = {
            blackbox-exporter = {
              package = exporter;
              inherit config;
            };
          }
          // lib.optionalAttrs prometheus { prometheus.package = prometheusStub; }
          // instances;
        }
      ]
      ++ modules
    );

  # Cilium as the enforcer, on a cluster whose environment runs it.
  netpolOn = {
    cluster.roles.cni = {
      binding = "shadowable";
      provider = "cilium (environment)";
    };
    networkPolicy.enable = true;
    instances.net.cilium.package = ciliumPackage;
    instances.net.platform-cilium.package = eval.mkImport {
      roles = [ "cni" ];
      out.helmChartConfig = null;
    };
  };

  probes = {
    website.target = "https://www.example.com/$1";
    entrance = {
      target = "https://gateway.edge.svc/";
      hostname = "www.example.com";
      interval = "2m";
    };
    database = {
      target = "db.example.com:5432";
      module = "tcp_connect";
    };
  };

  monitorOf =
    args: byName "blackbox-exporter" (ofKind "ServiceMonitor" (manifests (clusterWith args)));
  rulesOf = args: alertRulesOf "PrometheusRule" "blackbox-exporter" (manifests (clusterWith args));
  configOf =
    args:
    builtins.fromJSON
      (byName "blackbox-exporter" (ofKind "ConfigMap" (manifests (clusterWith args))))
      .data."blackbox.yml";
in
{
  # Each probe is one endpoint on /probe with its module, target, and host
  # name as parameters, and labels a "$" in the target cannot break. The
  # exporter's own metrics are the first endpoint.
  blackbox-exporter-endpoints =
    let
      endpoints = (monitorOf { config = { inherit probes; }; }).spec.endpoints;
      labelOf =
        e: label: (lib.findFirst (r: r.targetLabel == label) null (e.relabelings or [ ])).replacement;
      probing = builtins.filter (e: e.path == "/probe") endpoints;
      endpoint = name: lib.findFirst (e: labelOf e "probe" == name) null probing;
    in
    (
      (builtins.head endpoints).path == "/metrics"
      && builtins.length probing == 3
      &&
        (endpoint "website").params == {
          module = [ "http_2xx" ];
          target = [ "https://www.example.com/$1" ];
        }
      && labelOf (endpoint "website") "instance" == "https://www.example.com/$$1"
      && (endpoint "entrance").params.hostname == [ "www.example.com" ]
      && (endpoint "entrance").interval == "2m"
      && (endpoint "database").params.module == [ "tcp_connect" ]
    )
    || throw "blackbox-exporter endpoints: ${builtins.toJSON endpoints}";

  # The alerts select the instance's own series, one absent() stands for each
  # probe, and the certificate threshold follows the option. Nothing renders
  # without probes, without a provider, or with metrics off.
  blackbox-exporter-alerts =
    let
      rules = rulesOf {
        config = {
          inherit probes;
          certificateWarnDays = 7;
        };
      };
    in
    (
      builtins.attrNames rules == [
        "BlackboxCertificateExpiresSoon"
        "BlackboxProbeFailed"
        "BlackboxProbeMissing"
      ]
      && allSelect ''job="blackbox-exporter",namespace="monitoring"'' rules
      && lib.hasSuffix "< 7 * 86400" rules.BlackboxCertificateExpiresSoon.expr
      && builtins.all (p: lib.hasInfix ''probe="${p}"'' rules.BlackboxProbeMissing.expr) (
        builtins.attrNames probes
      )
      && rulesOf { } == null
      &&
        rulesOf {
          config = { inherit probes; };
          prometheus = false;
        } == null
      &&
        rulesOf {
          config = {
            inherit probes;
            metrics.enabled = false;
          };
        } == null
    )
    || throw "blackbox-exporter alerts: ${builtins.toJSON rules}";

  # A module of the cluster joins the package's, and one of the same name
  # replaces it.
  blackbox-exporter-modules =
    let
      modules =
        (configOf {
          config.modules = {
            http_2xx.prober = "http";
            health = {
              prober = "http";
              http.bearer_token_file = "/etc/blackbox_exporter_credentials/token";
            };
          };
        }).modules;
    in
    (
      builtins.attrNames modules == [
        "health"
        "http_2xx"
        "tcp_connect"
        "tcp_tls"
      ]
      && !(modules.http_2xx ? http)
      && modules.tcp_tls.tcp.tls
    )
    || throw "blackbox-exporter modules: ${builtins.toJSON modules}";

  blackbox-exporter-refuses-unknown-module = evalFails (clusterWith {
    config.probes.website = {
      target = "https://www.example.com";
      module = "http_3xx";
    };
  });

  # The modules land in a ConfigMap. Every setting of a module that holds a
  # credential in clear text is refused, and its file form is not.
  blackbox-exporter-refuses-inline-credentials =
    let
      refused = lib.mapAttrs (
        _: module:
        evalFails (clusterWith {
          config.modules.health = module;
        })
      );
      http = settings: {
        prober = "http";
        http = settings;
      };
      file = "/etc/blackbox_exporter_credentials/value";
      inline = refused {
        password = http { basic_auth.password = "example"; };
        credentials = http { authorization.credentials = "example"; };
        bearerToken = http { bearer_token = "example"; };
        clientSecret = http { oauth2.client_secret = "example"; };
        clientKey = http { oauth2.client_certificate_key = "example"; };
        tlsKey = http { tls_config.key = "example"; };
        tcpTlsKey = {
          prober = "tcp";
          tcp.tls_config.key = "example";
        };
        header = http { headers.Authorization = "Bearer example"; };
        headerInOtherCase = http { headers.PROXY-authorization = "Basic example"; };
        headerSecrets = http { http_headers.X-Api-Key.secrets = [ "example" ]; };
        proxyHeader = http { proxy_connect_header.Proxy-Authorization = [ "Basic example" ]; };
        proxyUrl = http { proxy_url = "http://user:example@proxy.example.com:3128"; };
        grpcMetadata = {
          prober = "grpc";
          grpc.metadata.authorization = [ "Bearer example" ];
        };
      };
      accepted = refused {
        password = http {
          basic_auth = {
            username = "probe";
            password_file = file;
          };
        };
        credentials = http { authorization.credentials_file = file; };
        tlsKey = http { tls_config.key_file = file; };
        header = http { headers.Accept = "text/html"; };
        headerFiles = http { http_headers.X-Api-Key.files = [ file ]; };
        proxyUrl = http { proxy_url = "http://proxy.example.com:3128"; };
      };
      wrong =
        builtins.attrNames (lib.filterAttrs (_: r: !r) inline)
        ++ builtins.attrNames (lib.filterAttrs (_: r: r) accepted);
    in
    wrong == [ ] || throw "blackbox-exporter credentials judged wrongly: ${toString wrong}";

  # A target is a label of the probe's series.
  blackbox-exporter-refuses-login-in-target =
    let
      refuses =
        target:
        evalFails (clusterWith {
          config.probes.website = { inherit target; };
        });
    in
    refuses "https://user:example@www.example.com/"
    && !(refuses "https://www.example.com/@user?to=a@example.com");

  blackbox-exporter-controls =
    !(evalFails (clusterWith {
      config = { inherit probes; };
    }));

  # A module needs one of the exporter's probers.
  blackbox-exporter-refuses-unknown-prober = evalFails (clusterWith {
    config.modules.health.prober = "https";
  });

  # Outside the cluster the policy opens the ports the probes name, and 443
  # beside a plain HTTP one. A module that is not plain TCP opens every port,
  # and a target inside the cluster none.
  blackbox-exporter-egress =
    let
      portsOf =
        config:
        let
          policy = lib.findFirst (r: r.metadata.name == "blackbox-exporter-targets") null (
            manifests (clusterWith {
              inherit config;
              modules = [
                netpolOn
                {
                  networkPolicy.platformIntents.probe-targets = {
                    namespace = "monitoring";
                    podSelector."app.kubernetes.io/name" = "blackbox-exporter";
                    egress = [ { to = "pods"; } ];
                  };
                }
              ];
            })
          );
          rule = builtins.head policy.spec.egress;
        in
        if policy == null then
          null
        else if !(rule ? toPorts) then
          "any"
        else
          map (p: p.port) (builtins.concatMap (t: t.ports) rule.toPorts);
      found = {
        named = portsOf { inherit probes; };
        plainHttp = portsOf { probes.site.target = "http://www.example.com:8080/"; };
        dns = portsOf {
          probes.resolver = {
            target = "192.0.2.53";
            module = "resolver";
          };
          modules.resolver = {
            prober = "dns";
            dns.query_name = "www.example.com";
          };
        };
        inside = portsOf { probes.app.target = "http://app.team.svc/"; };
      };
    in
    found == {
      named = [
        "443"
        "5432"
      ];
      plainHttp = [
        "443"
        "8080"
      ];
      dns = "any";
      inside = null;
    }
    || throw "blackbox-exporter egress: ${builtins.toJSON found}";

  # Under default deny a target inside the cluster is refused until a platform
  # intent opens the exporter's way to it. Without an enforcer it passes.
  blackbox-exporter-inside-target =
    let
      inside =
        modules:
        clusterWith {
          config.probes.app.target = "http://app.team.svc/";
          inherit modules;
        };
      intentWith = namespace: rule: {
        networkPolicy.platformIntents.probe-targets = {
          inherit namespace;
          podSelector."app.kubernetes.io/name" = "blackbox-exporter";
          egress = [ ({ to = "pods"; } // rule) ];
        };
      };
      intentIn = namespace: intentWith namespace { };
    in
    evalFails (inside [ netpolOn ])
    && evalFails (inside [
      netpolOn
      (intentIn "team")
    ])
    && !(evalFails (inside [
      netpolOn
      (intentIn "monitoring")
    ]))
    # A rule that names the target's namespace passes, and another one does not.
    && !(evalFails (inside [
      netpolOn
      (intentWith "monitoring" { namespace = "team"; })
    ]))
    && evalFails (inside [
      netpolOn
      (intentWith "monitoring" { namespace = "shop"; })
    ])
    && !(evalFails (inside [ ]));

  # The secret is mounted whole, one file for each key.
  blackbox-exporter-credentials =
    let
      deployment = byName "blackbox-exporter" (
        ofKind "Deployment" (
          manifests (clusterWith {
            instances.probe-login = {
              package = secretPackage;
              aliases = [ "probeCredentials" ];
              config.stringData.password = "test value";
            };
          })
        )
      );
      pod = deployment.spec.template.spec;
      mount = lib.findFirst (m: m.name == "credentials") null (builtins.head pod.containers).volumeMounts;
    in
    (mount.mountPath or null) == "/etc/blackbox_exporter_credentials"
    || throw "blackbox-exporter credentials: ${builtins.toJSON pod.volumes}";
}
