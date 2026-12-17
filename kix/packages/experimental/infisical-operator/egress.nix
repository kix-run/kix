# Whether the operator's pods may reach the Infisical address when the
# cluster enforces egress policy. The package's static network intent opens
# TCP 443 to destinations outside the cluster. Any other address needs a
# `networkPolicy.platformIntents` entry that selects the operator's pods.
{ lib, kix }:
{
  # Returns null when the address is reachable, else the refusal message.
  # `address` is the normalised address, `scheme://host[:port][/path]`.
  check =
    {
      clusterConfig,
      address,
      namespace,
      selectorLabels,
      # Names the platform intent the refusal suggests.
      intentName,
    }:
    let
      networkPolicy = clusterConfig.networkPolicy or { };
      # `networkPolicy.enforced` is defined whenever the netpol module is
      # loaded, which `enable` implies.
      enforced = networkPolicy.enable or false && networkPolicy.enforced.egress;
      domain = clusterConfig.clusterDomain;

      parsed = kix.endpoints.parseUrl address;
      inherit (parsed) host port;

      # kix.endpoints.isClusterHost decides inside or outside. An IPv4
      # literal counts as outside the cluster, so an address in the pod or
      # Service range passes the 443 test although `world` does not reach
      # it; a platform intent for such an address may use either target.
      ipLiteral = builtins.match "[0-9.]+" host != null;
      inCluster = parsed != null && kix.endpoints.isClusterHost domain host;
      target = if inCluster then "all-pods" else "world";
      targets =
        if parsed == null || ipLiteral then
          [
            "world"
            "all-pods"
          ]
        else
          [ target ];

      # Policy for traffic to a Service applies to the backend pod's port,
      # which the address does not give, so for an address inside the
      # cluster, or one the pattern cannot parse, a rule passes with any
      # ports.
      platformIntentCovers = kix.endpoints.platformIntentCovers {
        inherit
          clusterConfig
          namespace
          selectorLabels
          targets
          ;
        port = if parsed == null || inCluster then null else port;
      };

      selectorText = "{ ${
        lib.concatStrings (lib.mapAttrsToList (k: v: "\"${k}\" = \"${v}\"; ") selectorLabels)
      }}";
      portText = if inCluster then "<the port Infisical's pods listen on>" else toString port;
      remedy = "Add this entry to networkPolicy.platformIntents: ${intentName} = { namespace = \"${namespace}\"; podSelector = ${selectorText}; egress = [ { to = \"${target}\"; ports = [ { port = ${portText}; protocol = \"TCP\"; } ]; } ]; };";
    in
    if !enforced || platformIntentCovers then
      null
    else if parsed == null then
      "Cluster egress policy is enforced, and Kix could not parse a hostname and port from `address` (${address}) to verify that the operator can reach it. Use `http(s)://<hostname>[:<port>]` in `address`, or allow the traffic in `networkPolicy.platformIntents` with `namespace = \"${namespace}\"`, `podSelector = ${selectorText}`, and an egress rule for that address."
    else if port == 443 && !inCluster then
      null
    else
      "Cluster egress policy blocks the operator from reaching `address` (${address}), so its `default` InfisicalConnection would never become ready. This package only opens outbound TCP port 443 to destinations outside the cluster. ${remedy}";
}
