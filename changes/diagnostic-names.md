+++
kind = "changed"
library = ["kix.fail", "scope.fail"]
cli = ["kix check", "kix build", "kix plan", "kix diff", "kix deploy"]
+++
No configuration changes are needed. Every warning from the Kix library, and every failure of a cross-resource validation check or of the Pod Security check, now has a name, such as `library.noDnsInstance` or `references.serviceSelector`. `kix check`, `kix build`, `kix plan`, `kix diff`, and `kix deploy` print the name before the message. In `kix check -o json`, in the `warnings` list of a plan (`kix plan -o json`), and in `kix-warnings.json`, each record gains a `rule` field that holds the name. Scripts that match the start of a warning line need to allow for the name. A package's `warnings` may set `rule` on a warning, and a warning that sets none, such as one written as a string, takes the name `library.packageWarning`. A scorecard override for a rule that does not exist (`[K7580]`) now gives the rule's new name when an earlier release renamed or replaced it, and otherwise the nearest known name. `kix/lib/rules/registry.nix` and the "Names of findings" section of the scorecard reference list every name.
