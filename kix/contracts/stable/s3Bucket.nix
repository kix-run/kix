# Define the S3 bucket contract (`kix.contracts.s3Bucket`):
# one bucket on an S3-compatible store and a key that may use it, for a
# consumer that takes the `s3Bucket` dependency.
#
# A provider package (garage-bucket, ceph-object-bucket) calls `check`,
# which requires every field but `expireAfterDays` and `permissions`. A
# consumer validates its dependency with `deps.<name>.contract`, so a `kix.mkImport`
# standing for a bucket elsewhere publishes the required fields only.
{
  mkContract,
  credentialsField,
  endpoints,
  ...
}:
let
  isNonEmptyString = v: builtins.isString v && v != "";

  fields = {
    url = {
      required = true;
      shape = "an S3 endpoint base URL of the form http://host[:port] or https://host[:port], with a numeric port and no path, query, or fragment";
      # Consumers read the host and port with the same parser.
      test =
        v:
        builtins.isString v && builtins.match "https?://[^/?#]+" v != null && endpoints.parseUrl v != null;
    };
    bucket = {
      required = true;
      shape = "a non-empty bucket name string";
      test = isNonEmptyString;
    };
    region = {
      required = true;
      shape = "a non-empty S3 region string, such as us-east-1";
      test = isNonEmptyString;
    };
    # Path-style addressing puts the bucket in the path (`<url>/<bucket>`).
    # A store reached by a Service name has no wildcard DNS for
    # `<bucket>.<host>`, so it needs path style. False, or absent, does not
    # say which host a consumer connects to: a program that supports one
    # style only uses that one.
    pathStyle = {
      required = false;
      shape = "true or false for whether clients must put the bucket name in the URL path (<url>/<bucket>) instead of the hostname";
      test = builtins.isBool;
    };
    # The bucket's expiry rule. null: the provider says the store keeps each
    # object until a client deletes it. A number: the store deletes every
    # object in the bucket that many days after it was written. Absent: the
    # provider does not say, as a kix.mkImport that leaves it out, or a
    # provider that cannot see the rule, such as a read-only garage-bucket
    # instance whose bucket another instance writes. A consumer that a
    # whole-bucket expiry would break refuses a number.
    expireAfterDays = {
      required = false;
      providerMayOmit = true;
      shape = "null (no automatic object expiry) or a positive integer number of days";
      test = v: v == null || (builtins.isInt v && v > 0);
    };
    # What the key may do on the bucket: `read` lists and reads objects,
    # `write` writes and deletes them, and `owner` changes the bucket's
    # settings. Absent, or a key absent from it: the provider does not say,
    # as a kix.mkImport that leaves it out.
    permissions = {
      required = false;
      providerMayOmit = true;
      shape = "an attribute set of optional booleans (read, write, and owner, with no other keys)";
      test =
        v:
        builtins.isAttrs v
        && builtins.all (
          k:
          builtins.elem k [
            "read"
            "write"
            "owner"
          ]
          && builtins.isBool v.${k}
        ) (builtins.attrNames v);
    };
    credentials = credentialsField {
      keys = [
        "accessKeyId"
        "secretAccessKey"
      ];
    };
  };

  # Return the TCP port to open to the world for the pods that read the
  # bucket `dep`, which the consumer in `scope` takes as dependency
  # `dependency`: the port of its `out.url` when the host is outside the
  # cluster. Return null for a bucket inside the cluster when Kix derives
  # the policy from the edge the URL carries, as for a garage-bucket, or
  # when egress is not enforced. Refuse a host inside the cluster with no
  # edge under enforced egress, because no policy can reach it.
  worldPort =
    {
      scope,
      clusterDomain,
      dep,
      dependency ? "s3Bucket",
    }:
    let
      url = dep.out.url;
      parsed = endpoints.parseUrl url;
    in
    if !endpoints.isClusterHost clusterDomain parsed.host then
      parsed.port
    else if builtins.hasContext url || !endpoints.egressEnforced scope then
      null
    else
      scope.fail {
        id = "K0607";
        inherit dependency;
        message = "deps.${dependency} has url \"${url}\", a host inside the cluster that no Kix instance provides. This cluster blocks outgoing traffic that no network policy allows, and Kix cannot write a policy for a host it does not run.";
        fix = "Connect deps.${dependency} to an in-cluster bucket instance managed by Kix (such as garage-bucket), or point kix.mkImport's out.url at an S3 endpoint outside the cluster.";
      };
in
mkContract {
  name = "S3 bucket";
  alias = "s3Bucket";
  remedyNoun = "S3 bucket";
  inherit fields;
  helpers = {
    inherit worldPort;

    # Return the `outside` list of `kix.operandPolicy` for the pods that use
    # the bucket. It is empty where `worldPort` returns null.
    outside =
      { dep, ... }@args:
      let
        port = worldPort args;
      in
      if port == null then
        [ ]
      else
        [
          (endpoints.outsideBucket {
            inherit (endpoints.parseUrl dep.out.url) host;
            inherit (dep.out) bucket;
            inherit port;
          })
        ];
  };
}
