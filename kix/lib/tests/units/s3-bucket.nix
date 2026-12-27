# Tests for the S3 bucket contract (kix/contracts/stable/s3Bucket.nix):
# `check` on the provider side and `assertions` on the consumer side.

{
  lib,
  kixlib,
  ...
}:

let
  contract = kixlib.contracts.s3Bucket;
  # A consumer or provider scope whose `fail` throws.
  scope.fail = kixlib.fail;

  # A secret stand-in that reads both keys.
  credentials.out = {
    keyRef = key: {
      secretKeyRef = {
        name = "bucket-key";
        inherit key;
      };
    };
    keys = [
      "accessKeyId"
      "secretAccessKey"
    ];
  };

  # What a kix.mkImport stand-in must publish.
  importOut = {
    url = "https://s3.example.net";
    bucket = "media";
    region = "us-east-1";
    inherit credentials;
  };

  # What a provider package publishes.
  providerOut = importOut // {
    pathStyle = true;
  };

  depOf = out: {
    inherit out;
    _meta = {
      namespaceName = "apps";
      instanceName = "media";
    };
  };

  messagesOf = assertions: map (a: a.message) (builtins.filter (a: !a.assertion) assertions);
  checks = out: (builtins.tryEval (contract.check scope out)).success;
in
{
  # A provider out with every field passes `check`; one without
  # `pathStyle`, with a path, query, or bad port in the URL, with an empty
  # bucket, or with a secret that lacks `secretAccessKey` is refused.
  s3-bucket-check-requires-every-field =
    checks providerOut
    && checks (providerOut // { url = "http://garage.storage.svc.cluster.local:3900"; })
    && !checks importOut
    && !checks (providerOut // { url = "https://s3.example.net/media"; })
    && !checks (providerOut // { url = "https://s3.example.net:"; })
    && !checks (providerOut // { url = "https://s3.example.net:abc"; })
    && !checks (providerOut // { url = "https://s3.example.net?x=1"; })
    && !checks (providerOut // { bucket = ""; })
    # A provider may leave expireAfterDays out (unknown), or give null or a
    # positive number of days; another value is refused.
    && checks (providerOut // { expireAfterDays = null; })
    && checks (providerOut // { expireAfterDays = 30; })
    && !checks (providerOut // { expireAfterDays = 0; })
    && !checks (providerOut // { expireAfterDays = "30"; })
    # `permissions` may be left out, or hold some of read, write, and owner
    # as booleans; another key or value is refused.
    && checks (
      providerOut
      // {
        permissions = {
          read = true;
          write = false;
          owner = false;
        };
      }
    )
    && checks (providerOut // { permissions.write = true; })
    && !checks (providerOut // { permissions.write = "yes"; })
    && !checks (providerOut // { permissions.delete = true; })
    && !checks (providerOut // { permissions = [ "read" ]; })
    && !checks (
      providerOut
      // {
        credentials.out = credentials.out // {
          keys = [ "accessKeyId" ];
        };
      }
    );

  # A consumer's assertion accepts an import without `pathStyle`, and
  # refuses one without `region` with a message naming the instance and
  # the field.
  s3-bucket-assertions-name-instance-and-field =
    let
      missing = messagesOf (contract.assertions (depOf (builtins.removeAttrs importOut [ "region" ])));
    in
    messagesOf (contract.assertions (depOf importOut)) == [ ]
    && builtins.length missing == 1
    && lib.hasInfix "apps/media" (builtins.head missing)
    && lib.hasInfix "region is missing" (builtins.head missing);

  # An optional field is still checked when present.
  s3-bucket-assertions-check-present-fields =
    let
      found = messagesOf (contract.assertions (depOf (importOut // { pathStyle = "yes"; })));
    in
    builtins.length found == 1 && lib.hasInfix "pathStyle is not" (builtins.head found);

  # `helpers.worldPort`: the URL's port for a host outside the cluster;
  # null inside it where Kix derives the policy or egress is not enforced;
  # a refusal for a host inside it with no edge under enforced egress.
  s3-bucket-world-port =
    let
      enforced = scope // {
        networkPolicyEnforced.egress = true;
      };
      open = scope // {
        networkPolicyEnforced = null;
      };
      portOf =
        s: url:
        contract.helpers.worldPort {
          scope = s;
          clusterDomain = "cluster.local";
          dep.out = importOut // {
            inherit url;
          };
        };
      # A string with context stands for a URL that carries an edge.
      withEdge =
        "http://garage.storage.svc.cluster.local:3900" + builtins.substring 0 0 "${./s3-bucket.nix}";
    in
    (
      portOf enforced "https://s3.example.net" == 443
      && portOf enforced "http://10.1.2.3:7070" == 7070
      && portOf open "http://s3.store.svc.cluster.local:9000" == null
      && portOf enforced withEdge == null
      && !(builtins.tryEval (portOf enforced "http://s3.store.svc.cluster.local:9000")).success
    )
    || throw "s3Bucket worldPort";

  # `helpers.egress`: the port to any address, or with `out.egress = "host"`
  # the store's two host names, and nothing for a bucket inside the cluster.
  # `worldPort` cannot keep to a host and refuses.
  s3-bucket-egress =
    let
      args = more: {
        scope = scope // {
          networkPolicyEnforced.egress = true;
        };
        clusterDomain = "cluster.local";
        dep.out =
          importOut
          // {
            url = "https://s3.example.net:7070";
            bucket = "media";
          }
          // more;
      };
      egressOf = more: contract.helpers.egress (args more);
      none = {
        worldPorts = [ ];
        egressIntents = [ ];
      };
      byPort = {
        worldPorts = [ 7070 ];
        egressIntents = [ ];
      };
      got = {
        default = egressOf { };
        port = egressOf { egress = "port"; };
        host = egressOf { egress = "host"; };
        inside = egressOf {
          egress = "host";
          url = "http://garage.storage.svc.cluster.local:3900" + builtins.substring 0 0 "${./s3-bucket.nix}";
        };
      };
      want = {
        default = byPort;
        port = byPort;
        host = none // {
          egressIntents = [
            {
              to = "hosts";
              hosts = [
                "s3.example.net"
                "media.s3.example.net"
              ];
              ports = [
                {
                  port = 7070;
                  protocol = "TCP";
                }
              ];
            }
          ];
        };
        inside = none;
      };
      worldPort = more: (builtins.tryEval (contract.helpers.worldPort (args more))).success;
    in
    (
      got == want
      && worldPort { egress = "port"; }
      && !(worldPort { egress = "host"; })
      && messagesOf (contract.assertions (depOf (importOut // { egress = "host"; }))) == [ ]
      &&
        builtins.length (messagesOf (contract.assertions (depOf (importOut // { egress = "hosts"; })))) == 1
    )
    || throw "s3Bucket egress: ${builtins.toJSON got}";
}
