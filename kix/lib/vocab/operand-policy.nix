# Build the network policy for pods an operator creates at runtime
# (`kix.operandPolicy`).
{ lib }:

let
  inherit (import ../core/error.nix { inherit lib; }) failOf ownWarnings;
  inherit (import ../plugins/netpol/interface.nix { inherit lib; }) isHostName;
  inherit (import ../core/util.nix { inherit lib; }) groupOf;
  kixKeys = (import ../core/annotations.nix).keys;

  # Build a network policy for operand pods created at runtime by an operator,
  # or return null when no policy is needed.
  #
  # `selector` is the matchLabels of the operand pods. `operandOf` names the
  # resource whose controller creates those pods. It is that resource
  # (`self.cluster`), or the text "<group>/<Kind>/<name>" for a resource in
  # the policy's namespace, or "<group>/<Kind>/<namespace>/<name>" for one in
  # another namespace. Kix writes it on the policy as `kix.run/operand-of`,
  # in the four-part form when a resource is in another namespace.
  # Validation refuses a name that is not in the build.
  # `operandOf = null` says that the pods have a pod template or a ServiceRef
  # in the build, and validation then requires `selector` to match it.
  #
  # `ingress` and `egress` are rules from the enforcer's builders
  # (`scope.networkPolicyEnforcer.netpol`), and Kix reads them only when the
  # scope has an enforcer. Kix drops the rules for a direction the cluster
  # does not enforce (`scope.networkPolicyEnforced`), because a policy with
  # rules in that direction would isolate the pods in it. Returns null when
  # `scope` has no enforcer or no rules remain.
  #
  # `outside` lists what the pods reach outside the cluster over TCP. An entry
  # is a port, as a number, or `{ hosts; port; }` when the package knows the
  # host. The rule allows any address on the port. With
  # `networkPolicy.namedHosts` it allows only `hosts`, unless one of them is
  # an IP address, which no DNS answer names. The build then warns.
  #
  # `intents` is `{ ingress ? [ ]; egress ? [ ]; }` with rules in the form of
  # `meta.network.intents`. They come after `ingress`, `egress`, and `outside`.
  #
  # `caller` is the name errors give the function the package called. A
  # package's own policy builder that passes its arguments on sets it.
  operandPolicy =
    {
      scope,
      name,
      caller ? "kix.operandPolicy",
      operandOf ? null,
      selector ? null,
      ingress ? [ ],
      egress ? [ ],
      outside ? [ ],
      intents ? { },
    }@args:
    let
      enforced = scope.networkPolicyEnforced;
      enforcedIngress = if enforced.ingress then ingress ++ translated.ingressRules else [ ];
      enforcedEgress = if enforced.egress then egress ++ translated.egressRules else [ ];
      tcp = port: {
        inherit port;
        protocol = "TCP";
      };
      # A policy must not wait for what a host's text comes from.
      hostsOf = entry: map (h: builtins.unsafeDiscardStringContext (lib.removeSuffix "." h)) entry.hosts;
      hasNames = entry: builtins.all isHostName (hostsOf entry);
      wantsHosts = entry: builtins.isAttrs entry && scope.networkPolicyNamedHosts;
      reached = lib.partition (entry: wantsHosts entry && hasNames entry) outside;
      byAddress = builtins.filter wantsHosts reached.wrong;
      addressWarning = {
        rule = "library.hostIsAddress";
        message = "The service outside the cluster at ${
          lib.concatMapStringsSep ", " (
            entry: "${builtins.head (hostsOf entry)} port ${toString entry.port}"
          ) byAddress
        } has an IP address and no name, so `networkPolicy.namedHosts` does not limit these pods to it. They reach every address outside the cluster on that port.";
        fix = "Give the service a DNS name in the instance's settings.";
      };
      egressIntents =
        lib.optional (reached.wrong != [ ]) {
          to = "world";
          ports = map tcp (lib.unique (map (entry: entry.port or entry) reached.wrong));
        }
        ++ map (entry: {
          to = "hosts";
          hosts = hostsOf entry;
          ports = [ (tcp entry.port) ];
        }) (lib.unique reached.right)
        ++ intents.egress or [ ];
      allIntents = intents // {
        egress = egressIntents;
      };
      translated =
        if allIntents == { egress = [ ]; } then
          {
            ingressRules = [ ];
            egressRules = [ ];
          }
        else
          scope.networkPolicyEnforcer.netpol.translateIntentRules {
            intents.${builtins.unsafeDiscardStringContext name} = allIntents;
          };
      labels.${kixKeys.policyType} = "operator-managed-workload";
      # The name carries no string context. With it the policy would wait
      # for the operand's resource to be ready, and the operand's pods can
      # need the policy to become ready.
      operandIsResource = builtins.isAttrs operandOf && operandOf ? rawManifest;
      operandText =
        if operandIsResource then
          let
            m = operandOf.rawManifest;
            ns = m.metadata.namespace or null;
            nsPart = lib.optionalString (ns != null && ns != scope.namespaceName) "${ns}/";
          in
          "${groupOf (m.apiVersion or "")}/${m.kind}/${nsPart}${m.metadata.name}"
        else
          operandOf;
      annotations = lib.optionalAttrs (operandOf != null) {
        ${kixKeys.operandOf} = builtins.unsafeDiscardStringContext operandText;
      };
      scopeFail = failOf "operandPolicy" scope;
    in
    if !(args ? operandOf) then
      scopeFail {
        # The change record for the required argument.
        id = "K3334";
        message = "${caller} \"${name}\" is missing `operandOf`, which names the resource these pods run for.";
        fix = "Pass `operandOf` with the resource these pods run for (such as `operandOf = self.cluster;`), \"<group>/<Kind>/<name>\" for a resource in the same namespace, or \"<group>/<Kind>/<namespace>/<name>\" for one in another namespace. If `selector` matches a pod template in this build, set `operandOf = null`.";
      }
    else if operandOf != null && !(builtins.isString operandOf) && !operandIsResource then
      scopeFail {
        message = "${caller} \"${name}\" sets `operandOf` to a value that is not a built resource, a string, or `null`.";
        fix = "Set `operandOf` to a built resource (such as `self.cluster`), \"<group>/<Kind>/<name>\", \"<group>/<Kind>/<namespace>/<name>\", or `null`.";
      }
    else if scope.networkPolicyEnforcer == null then
      null
    else if selector == null then
      scopeFail {
        message = "${caller} \"${name}\" is missing `selector`, which chooses the pods this network policy applies to.";
        fix = "Set `selector` to the pod label set (`matchLabels`) for the target pods.";
      }
    else if enforcedIngress == [ ] && enforcedEgress == [ ] then
      null
    else
      let
        policy = scope.networkPolicyEnforcer.netpol.mkPolicy {
          mkResource = scope.mkResource;
          inherit selector;
          ingress = enforcedIngress;
          egress = enforcedEgress;
          extraArgs = {
            inherit name labels annotations;
            extraDeps = [ ];
          };
        };
      in
      policy
      // lib.optionalAttrs (enforced.egress && byAddress != [ ]) {
        _warnings = (policy._warnings or [ ]) ++ ownWarnings [ addressWarning ];
      };
in
{
  inherit operandPolicy;
}
