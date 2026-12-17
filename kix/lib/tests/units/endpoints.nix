# Tests for kix.endpoints (kix/lib/vocab/endpoints.nix): parsing a store's
# URL or `host[:port]` and telling a Service host from one outside the
# cluster.

{ kixlib, ... }:

let
  inherit (kixlib.endpoints) parseUrl parseHostPort isClusterHost;
in
{
  # The port comes from the URL, else from the scheme; a bracketed IPv6
  # host and a path (path-style bucket addressing) are kept apart from it;
  # anything but http or https is null.
  endpoints-parse-url =
    let
      cases = {
        "https://s3.example.net" = {
          scheme = "https";
          host = "s3.example.net";
          port = 443;
        };
        "http://s3.example.net" = {
          scheme = "http";
          host = "s3.example.net";
          port = 80;
        };
        "http://garage.storage.svc.cluster.local:3900" = {
          scheme = "http";
          host = "garage.storage.svc.cluster.local";
          port = 3900;
        };
        "https://[2001:db8::1]:9000" = {
          scheme = "https";
          host = "[2001:db8::1]";
          port = 9000;
        };
        "https://s3.example.net/logs-bucket?x=1" = {
          scheme = "https";
          host = "s3.example.net";
          port = 443;
        };
        "s3://s3.example.net" = null;
        "https://" = null;
        "https://s3.example.net:" = null;
        "s3.example.net:9000" = null;
        "https://s3.example.net:port" = null;
      };
      wrong = builtins.filter (url: parseUrl url != cases.${url}) (builtins.attrNames cases);
    in
    (wrong == [ ] && parseUrl null == null)
    || throw "endpoints parseUrl: ${builtins.toJSON (map (u: { ${u} = parseUrl u; }) wrong)}";

  # `host[:port]` without a scheme, with the port null when it is left out.
  endpoints-parse-host-port =
    let
      cases = {
        "s3.example.net" = {
          host = "s3.example.net";
          port = null;
        };
        "minio.example.net:9000" = {
          host = "minio.example.net";
          port = 9000;
        };
        "[2001:db8::1]:9000" = {
          host = "[2001:db8::1]";
          port = 9000;
        };
        "https://s3.example.net" = null;
        "s3.example.net/bucket" = null;
        "" = null;
      };
      wrong = builtins.filter (a: parseHostPort a != cases.${a}) (builtins.attrNames cases);
    in
    wrong == [ ]
    || throw "endpoints parseHostPort: ${builtins.toJSON (map (a: { ${a} = parseHostPort a; }) wrong)}";

  # A host is inside the cluster when it ends in `.svc` or
  # `.<clusterDomain>` (any case, final dot or not), or when it has no dot
  # and is no IP literal. `<service>.<namespace>`, an IPv4 literal, and a
  # bracketed IPv6 literal count as outside.
  endpoints-cluster-host =
    let
      inside = h: isClusterHost "cluster.local" h;
    in
    inside "garage.storage.svc"
    && inside "garage.storage.svc.cluster.local"
    && inside "Garage.Storage.SVC.cluster.local."
    && inside "10-0-0-1.storage.pod.cluster.local"
    && inside "garage"
    && inside "localhost"
    && isClusterHost "example.internal." "garage.storage.svc.example.internal"
    && !inside "garage.storage.svc.example.internal"
    && !inside "garage.storage"
    && !inside "s3.example.net"
    && !inside "svc.example.net"
    && !inside "172.18.0.3"
    && !inside "[2001:db8::1]"
    && !inside "[::1]"
    && !inside "";

  # Egress counts as enforced only with an enforcer whose directions cover
  # egress. A platform intent covers pods when it sits in their namespace,
  # selects a subset of their labels, and has a rule to one of the targets
  # on the port or on every port.
  endpoints-enforcement-and-intents =
    let
      inherit (kixlib.endpoints) egressEnforced platformIntentCovers;
      intents = intent: { networkPolicy.platformIntents.store = intent; };
      intent = {
        namespace = "monitoring";
        podSelector."app.kubernetes.io/name" = "vmstorage";
        egress = [
          {
            to = "all-pods";
            ports = [ { port = 9000; } ];
          }
        ];
      };
      covers =
        clusterConfig: port:
        platformIntentCovers {
          inherit clusterConfig port;
          namespace = "monitoring";
          selectorLabels = {
            "app.kubernetes.io/name" = "vmstorage";
            "app.kubernetes.io/instance" = "vm";
          };
          targets = [ "all-pods" ];
        };
    in
    egressEnforced {
      networkPolicyEnforced = {
        ingress = true;
        egress = true;
      };
    }
    && !egressEnforced {
      networkPolicyEnforced = {
        ingress = true;
        egress = false;
      };
    }
    && !egressEnforced { networkPolicyEnforced = null; }
    && !egressEnforced { }
    && covers (intents intent) null
    && covers (intents intent) 9000
    && !covers (intents intent) 8080
    && covers (intents (removeAttrs intent [ "egress" ] // { egress = [ { to = "all-pods"; } ]; })) 8080
    && !covers (intents (intent // { namespace = "other"; })) null
    && !covers (intents (intent // { podSelector."app.kubernetes.io/name" = "vmselect"; })) null
    && !covers { } null;
}
