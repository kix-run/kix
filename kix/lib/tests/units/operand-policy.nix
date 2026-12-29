# Tests for the `intents` of kix.operandPolicy (vocab/operand-policy.nix).

{ kixlib, ... }:

let
  # Return the rules kix.operandPolicy gives an enforcer that writes each
  # intent as its peer's name.
  rulesFor =
    enforced: args:
    let
      policy = kixlib.operandPolicy (
        {
          scope = {
            namespaceName = "app";
            networkPolicyEnforced = enforced;
            networkPolicyNamedHosts = false;
            mkResource = r: r;
            networkPolicyEnforcer.netpol = {
              mkPolicy = p: p;
              translateIntentRules =
                { intents }:
                {
                  ingressRules = map (r: r.from) (intents.pods.ingress or [ ]);
                  egressRules = map (r: r.to) (intents.pods.egress or [ ]);
                };
            };
          };
          # A name taken from a resource carries that resource's context.
          name = builtins.appendContext "pods" (builtins.getContext "${./operand-policy.nix}");
          operandOf = null;
          selector.app = "pods";
        }
        // args
      );
    in
    if policy == null then null else { inherit (policy) ingress egress; };

  both = {
    ingress = true;
    egress = true;
  };
  intents = {
    ingress = [ { from = "apiserver"; } ];
    egress = [ { to = "dns"; } ];
  };
in
{
  # Intents of both directions follow the finished rules and `outside`.
  operand-policy-intents-follow-the-rules =
    let
      rules = rulesFor both {
        inherit intents;
        ingress = [ "caller" ];
        egress = [ "service" ];
        outside = [ 443 ];
      };
    in
    rules == {
      ingress = [
        "caller"
        "apiserver"
      ];
      egress = [
        "service"
        "world"
        "dns"
      ];
    }
    || throw "operandPolicy intents: ${builtins.toJSON rules}";

  # An intent for a direction the cluster does not enforce writes no rule.
  operand-policy-intents-follow-the-direction =
    let
      rules = rulesFor (both // { ingress = false; }) { inherit intents; };
      none = rulesFor (both // { egress = false; }) { intents = removeAttrs intents [ "ingress" ]; };
    in
    (
      rules == {
        ingress = [ ];
        egress = [ "dns" ];
      }
      && none == null
    )
    || throw "operandPolicy directions: ${builtins.toJSON { inherit rules none; }}";
}
