+++
kind = "added"
library = ["kix.operandPolicy"]
+++
A port in the rules of `scope.networkPolicyEnforcer.netpol` can be a range. Add the last port as `endPort`, such as `{ port = 6800; endPort = 7300; protocol = "TCP"; }`. Both the standard NetworkPolicy enforcer and `cilium` write the range.
