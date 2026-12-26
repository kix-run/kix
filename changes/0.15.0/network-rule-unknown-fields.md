+++
kind = "error"
library = ["meta.network.intents"]
id = "K2388"
permanent = true
+++
Correct or remove any misspelled or unused field in `meta.network`, in `networkPolicy.platformIntents`, and in the rules a package passes to `translateIntentRules`. Kix ignored such a field before, so a rule with `port` instead of `ports` opened every port, and an intent with `egres` instead of `egress` opened nothing. The build now fails and names the field, the rule, and the fields you can set. It also refuses a port entry that sets no `port`, `entities` on a rule for a peer other than `"world"`, and `cidr` on a rule for a peer other than `"node-local"`.
