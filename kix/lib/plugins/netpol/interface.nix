# Define the network policy enforcer contract (`out.netpol`), which the
# provider of the `network-policy-enforcer` role publishes. Callers pass
# `mkPolicy` a pod selector and rules from the contract's builders, and the
# enforcer writes its own spec. It also holds the closed list of entity names
# an intent may use.

{ lib }:

let
  inherit (import ../../core/error.nix { inherit lib; }) fail;
  dnsPeers = import ../../core/dns-peers.nix { inherit lib; };

  requiredAttrs = {
    policyKinds = "[kind]. the policy kinds this enforcer emits; the hasNetworkPolicy rule accepts them as a namespace's policy";

    mkPolicy = "{ mkResource, extraArgs, selector ? null, ingress ? [ ], egress ? [ ] } -> resource. Build a network policy resource selecting pods with `matchLabels = selector` and rules from `ingress` and `egress` (omitting any direction whose list is empty). When `selector` is null, read the full policy spec from `extraArgs.spec` (such as from `mkDefaultDenySpec`).";

    mkDefaultDenySpec = "{ denyIngress, denyEgress } -> spec attrs for a default-deny policy";

    dnsEgressRule = "rule. Allow egress on UDP and TCP port 53 to the configured DNS peers (see `withDnsPeers`).";

    withDnsPeers = "[dnsPeer] -> netpol. Return a copy of `out.netpol` whose `dnsEgressRule` and `\"dns\"` intent target allow the given DNS peers instead of the default `kube-dns` pods.";

    apiServerEgressRule = "rule. egress to kube-apiserver";

    mkExternalIngressRule = "{ entities, ports ? [ ] } -> rule. ingress from external sources on these pod ports (Service ports, whose `targetPort` is read), or on every port when `ports` is empty";

    mkServiceEgressRule = "{ selector, namespace, sourceNamespace, ports } -> rule. egress to a Service's pods. As in every `ports` list here, `{ port, endPort }` with numbers allows a range";

    mkHostNetworkEgressRule = "{ ports } -> rule. egress to pods on the host network of any node, on these pod ports";

    mkAddressEgressRules = "{ cidrs, ports } -> [ rule ]. egress to fixed addresses, which can be nodes of the cluster, on these ports";

    mkSelfRules = "{ selector } -> { egress, ingress }. peer-to-peer for StatefulSets";

    mkCallerIngressRule = "{ callerSelector, callerNamespace, ports } -> rule. ingress from pods matching callerSelector in callerNamespace (or any namespace when callerNamespace is null)";

    mkNamespaceIngressRule = "{ namespaceLabels, ports } -> rule. allow ingress from pods in namespaces matching namespaceLabels on the given Service ports (using each port's targetPort)";

    translateIntentRules = "{ intents } -> { egressRules, ingressRules }. translate intent rules to native enforcer rules";

    materializePlatformIntent = "{ intent, mkResource, namespaceResource?, clusterScoped } -> resource. materialize a platform intent into a policy resource";
  };

  validateEnforcerInterface =
    {
      enforcerNetpol,
      enforcerName ? "<unknown>",
    }:
    let
      missing = lib.filter (attr: !(builtins.hasAttr attr enforcerNetpol)) (
        builtins.attrNames requiredAttrs
      );

      descriptions = map (attr: "  - ${attr}: ${requiredAttrs.${attr}}") missing;
    in
    if missing == [ ] then
      null
    else
      fail {
        message =
          "network-policy enforcer '${enforcerName}' is missing required `out.netpol` attributes:\n"
          + builtins.concatStringsSep "\n" descriptions;
        fix = "Add them to the enforcer's `out.netpol`. See kix/lib/plugins/netpol/interface.nix for the full contract.";
      };

  # The entities an intent rule (`entities` on `meta.network.intents` or a
  # platform intent) and `meta.network.externalIngressEntities` may name.
  # Each enforcer maps them to its own peers.
  entityNames = [
    "world"
    "host"
    "remote-node"
    "kube-apiserver"
    "cluster"
    "all"
  ];

  # Return the errors for the names in `entities` that are not in
  # `entityNames`. `where` says in an error where the list is.
  entityErrors =
    where: entities:
    let
      unknown = builtins.filter (e: !(builtins.elem e entityNames)) entities;
    in
    lib.optional (unknown != [ ]) {
      id = "K2060";
      message = "${where} lists unsupported network entities ${builtins.toJSON unknown}.";
      fix = "Replace ${builtins.toJSON unknown} with supported entity names (${
        lib.concatMapStringsSep ", " (e: "\"${e}\"") entityNames
      }). For Cilium-only entities such as \"health\" or \"ingress\", build a custom policy resource with `cilium.out.crds.CiliumNetworkPolicy` instead.";
    };

  # Return `value` when `errors` is empty, or fail with all of them.
  unlessErrors = errors: value: if errors == [ ] then value else fail errors;

  checkEntities = where: entities: unlessErrors (entityErrors where entities) entities;

  # The fields Kix reads in an intent and in a platform intent.
  intentFields = [
    "egress"
    "ingress"
  ];
  platformIntentFields = intentFields ++ [
    "namespace"
    "podSelector"
    "scope"
    "targetNamespace"
  ];

  # The fields a port of a rule may set. A rule accepts the ports of a
  # Service, so this includes the Service fields that no policy reads.
  portFields = [
    "port"
    "targetPort"
    "endPort"
    "protocol"
    "name"
    "appProtocol"
    "nodePort"
  ];

  # Return the fields a rule may set. `peerField` is `to` or `from`, and
  # `peer` is its value, or null when the rule does not set it. `entities`,
  # `cidr`, `hosts`, `namespace`, and `podSelector` narrow one peer each. An
  # enforcer ignores them beside another peer, so the rule would allow more
  # than it says.
  ruleFields =
    peerField: peer:
    [
      peerField
      "ports"
    ]
    ++ lib.optional (peer == null || peer == "world") "entities"
    ++ lib.optional (peerField == "to" && (peer == null || peer == "node-local")) "cidr"
    ++ lib.optional (peerField == "to" && (peer == null || peer == "hosts")) "hosts"
    ++ lib.optionals (peerField == "to" && (peer == null || peer == "pods")) [
      "namespace"
      "podSelector"
    ];

  # Return whether `h` is a DNS name, or `*.` before one, and no IP address.
  isHostName =
    h:
    let
      label = "[A-Za-z0-9_]([A-Za-z0-9_-]*[A-Za-z0-9_])?";
    in
    builtins.isString h
    && builtins.match "([*][.])?${label}([.]${label})*" h != null
    && builtins.match "[0-9.]+" h == null;

  # Return the errors in the `hosts` of a rule with `to = "hosts"`. An
  # address is refused because no DNS answer ever gives it a name, so the
  # rule would allow nothing.
  hostErrors =
    where: rule:
    let
      hosts = rule.hosts or [ ];
      invalid = builtins.filter (h: !(isHostName h)) hosts;
    in
    if (rule.to or null) != "hosts" then
      [ ]
    else if hosts == [ ] then
      [
        {
          message = "${where} has `to = \"hosts\"` and names no host.";
          fix = "List DNS names in `hosts`, such as `hosts = [ \"api.example.com\" ];`.";
        }
      ]
    else
      lib.optional (invalid != [ ]) {
        message = "${where} lists ${builtins.toJSON invalid} in `hosts`, which takes only DNS names.";
        fix = "Write each host as a DNS name without scheme, port, or path, such as `\"api.example.com\"`, or `\"*.example.com\"` for the names directly below it. For an IP address, build a policy resource of your network plugin.";
      };

  # Return the errors in the `namespace` and `podSelector` of a rule with
  # `to = "pods"`. An empty selector would allow every pod.
  podErrors =
    where: rule:
    let
      namespace = rule.namespace or null;
      labels = rule.podSelector or null;
    in
    if (rule.to or null) != "pods" then
      [ ]
    else
      lib.optional (rule ? namespace && !(builtins.isString namespace && namespace != "")) {
        message = "${where} sets `namespace` to ${builtins.toJSON namespace}, which is not the name of a namespace.";
        fix = "Set `namespace` to one name, such as `namespace = \"shop\";`, or remove it to allow pods in every namespace.";
      }
      ++
        lib.optional
          (
            rule ? podSelector
            && !(
              builtins.isAttrs labels
              && labels != { }
              && builtins.all builtins.isString (builtins.attrValues labels)
            )
          )
          {
            message = "${where} sets `podSelector` to ${builtins.toJSON labels}, which is not a set of pod labels.";
            fix = "Write each label as a name and a value, such as `podSelector.\"app.kubernetes.io/name\" = \"shop\";`, or remove `podSelector` to allow every pod.";
          };

  quoteAll = lib.concatMapStringsSep ", " (n: "`${n}`");

  fieldErrors =
    where: allowed: value:
    let
      unknown = lib.subtractLists allowed (builtins.attrNames value);
    in
    lib.optional (unknown != [ ]) {
      id = "K2388";
      message = "${where} sets ${quoteAll unknown}, which Kix does not read here, so the network policy would not match the rule as written.";
      fix = "Correct the spelling, or remove ${quoteAll unknown}. The fields you can set here are ${quoteAll allowed}.";
    };

  # Both enforcers leave out a port entry that has no port number, and a rule
  # with no entry left allows every port.
  portErrors =
    where: port:
    fieldErrors where portFields port
    ++ lib.optional ((port.targetPort or null) == null && (port.port or null) == null) {
      id = "K2388";
      message = "${where} sets no `port`, so the rule could allow every port.";
      fix = "Set `port`, such as `{ port = 443; protocol = \"TCP\"; }`. To allow every port, remove `ports` from the rule.";
    };

  ruleErrors =
    peerField: where: rule:
    fieldErrors where (ruleFields peerField (rule.${peerField} or null)) rule
    ++ entityErrors where (rule.entities or [ ])
    ++ hostErrors where rule
    ++ podErrors where rule
    ++ lib.concatLists (lib.imap1 (i: portErrors "${where}, port ${toString i}") (rule.ports or [ ]));

  # Return the errors in an intent: in its own fields, in its rules, and in
  # the ports and entities of each rule.
  intentErrors =
    allowed: where: intent:
    let
      errorsIn =
        direction: peerField:
        lib.concatLists (
          lib.imap1 (i: ruleErrors peerField "${where}: ${direction} rule ${toString i}") (
            intent.${direction} or [ ]
          )
        );
    in
    fieldErrors where allowed intent ++ errorsIn "egress" "to" ++ errorsIn "ingress" "from";

  # Return a package's `meta.network`, or fail when it sets another field.
  checkNetworkMeta =
    instance: network:
    unlessErrors (map (e: e // { inherit instance; }) (
      fieldErrors "`meta.network`" [
        "externalIngressEntities"
        "intents"
      ] network
    )) network;

  # Return the platform intent, or fail with every error in it.
  checkPlatformIntent =
    name: intent:
    unlessErrors (map (e: e // { clusterOption = "networkPolicy.platformIntents.${name}"; }) (
      intentErrors platformIntentFields "Platform intent `${name}`" intent
    )) intent;

  # Return the enforcer's `out` with a `translateIntentRules` that first
  # checks its intents. They come from `meta.network.intents` and from the
  # calls packages make themselves. `instance` is the `<namespace>/<name>`
  # an error names, or null for a caller outside any instance.
  checkingIntents =
    instance: enforcerOut:
    if enforcerOut == null || !(enforcerOut.netpol ? translateIntentRules) then
      enforcerOut
    else
      enforcerOut
      // {
        netpol = enforcerOut.netpol // {
          translateIntentRules =
            { intents }:
            unlessErrors (map (e: e // { inherit instance; }) (
              lib.concatLists (
                lib.mapAttrsToList (name: intentErrors intentFields "Network intent `${name}`") intents
              )
            )) (enforcerOut.netpol.translateIntentRules { inherit intents; });
        };
      };

in
{
  inherit (dnsPeers)
    defaultDnsPeers
    checkDnsPeers
    dnsPeersOf
    bindDnsPeers
    ;
  inherit
    requiredAttrs
    validateEnforcerInterface
    entityNames
    checkEntities
    checkNetworkMeta
    checkPlatformIntent
    checkingIntents
    isHostName
    ;
}
