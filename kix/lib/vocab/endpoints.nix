# Read the address of a store outside a package's own pods (an S3 endpoint,
# a backup target), so the package can derive egress to it (`kix.endpoints`).
{ lib }:
let
  inherit (builtins) elemAt match;

  # A bracketed IPv6 literal, or a non-empty host with no `/`, `:`, `?`,
  # `#`, `[` or `]`.
  hostPattern = "(\\[[^]]*]|[^]/:?#[]+)";

  # Return the port in `m` at `index` as an integer, or `default`.
  portAt =
    m: index: default:
    if elemAt m index != null then lib.toInt (elemAt m index) else default;
in
{
  endpoints = {
    # Return `{ scheme; host; port; }` for an http or https URL, with the
    # port from the URL or else the scheme's (443 or 80), or null for
    # anything else. A path, query, or fragment after the host is allowed.
    parseUrl =
      url:
      let
        m =
          if builtins.isString url then match "(https?)://${hostPattern}(:([0-9]+))?([/?#].*)?" url else null;
        scheme = elemAt m 0;
      in
      if m == null then
        null
      else
        {
          inherit scheme;
          host = elemAt m 1;
          port = portAt m 3 (if scheme == "https" then 443 else 80);
        };

    # Return `{ host; port; }` for `host[:port]` with no scheme, the form
    # some S3 clients take, with `port` null when the address has none, or
    # null for anything else.
    parseHostPort =
      address:
      let
        m = if builtins.isString address then match "${hostPattern}(:([0-9]+))?" address else null;
      in
      if m == null then
        null
      else
        {
          host = elemAt m 0;
          port = portAt m 2 null;
        };

    # Return the entry of `outside` (`kix.operandPolicy`) for a bucket on an
    # S3 store at `host`. A client puts the bucket in the path or before the
    # host, so the entry names both. For AWS it is the port alone, because
    # clients replace an AWS host with another one of the bucket's region.
    outsideBucket =
      {
        host,
        port,
        bucket,
      }:
      if match "(.*[.])?amazonaws[.]com([.]cn)?[.]?" (lib.toLower host) != null then
        port
      else
        {
          hosts = [
            host
            "${bucket}.${host}"
          ];
          inherit port;
        };

    # Whether `host` is inside the cluster. After lowercasing and dropping a
    # final dot, it is when it ends in `.svc` or `.<clusterDomain>`, or when
    # it has no dot and is not an IP literal (a Service or pod name the
    # resolver completes). The rule leans inside: a host wrongly
    # taken as outside gets a `world` policy that never matches a pod, and
    # the pod silently never gets ready, while a host wrongly taken as
    # inside gets a refusal at build time. It cannot tell `<service>.<namespace>`
    # from a public domain, so that form counts as outside.
    # Whether the cluster enforces egress policy on the pods of `scope`:
    # it has a network policy enforcer and its `networkPolicy.directions`
    # cover egress. Only then does a missing egress rule stop a pod from
    # reaching an address, so only then should a package refuse one.
    egressEnforced =
      scope:
      let
        enforced = scope.networkPolicyEnforced or null;
      in
      enforced != null && enforced.egress;

    # Whether a `networkPolicy.platformIntents` entry already opens egress
    # from the pods with `selectorLabels` in `namespace` to one of
    # `targets` (such as "world" or "all-pods") on `port`, or on any port
    # when `port` is null. An intent applies when it sits in `namespace`
    # (or targets it clusterwide) and its podSelector is a subset of
    # `selectorLabels`; a rule without ports opens every port. With
    # `targetNamespace`, a rule that names the pods of another namespace does
    # not count. A rule's own `podSelector` is not compared.
    platformIntentCovers =
      {
        clusterConfig,
        namespace,
        selectorLabels,
        targets,
        port ? null,
        targetNamespace ? null,
      }:
      let
        selects =
          intent:
          (
            if (intent.scope or "namespaced") == "clusterwide" then
              intent.targetNamespace or null
            else
              intent.namespace or null
          ) == namespace
          && lib.all (k: (selectorLabels.${k} or null) == intent.podSelector.${k}) (
            builtins.attrNames (intent.podSelector or { })
          );
        covers =
          rule:
          builtins.elem (rule.to or null) targets
          && (targetNamespace == null || (rule.namespace or targetNamespace) == targetNamespace)
          && (
            port == null
            || !(rule ? ports)
            || builtins.any (p: toString (p.port or "") == toString port) rule.ports
          );
      in
      builtins.any (intent: selects intent && builtins.any covers (intent.egress or [ ])) (
        builtins.attrValues (clusterConfig.networkPolicy.platformIntents or { })
      );

    isClusterHost =
      clusterDomain: host:
      let
        h = lib.toLower (lib.removeSuffix "." host);
        domain = lib.toLower (lib.removeSuffix "." clusterDomain);
      in
      lib.hasSuffix ".svc" h
      || lib.hasSuffix ".${domain}" h
      || (h != "" && !lib.hasInfix "." h && !lib.hasPrefix "[" h);
  };
}
