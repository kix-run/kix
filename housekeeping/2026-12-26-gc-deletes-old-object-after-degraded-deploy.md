# 2026-12-26 · `kix gc` (`cli/kix-cli/src/commands/gc`) · After a deploy with `--on-error continue` ends `Degraded`, `kix gc` deletes a working object whose replacement was refused.

A deploy with `--on-error continue` makes the new build current when an object failed but no other object was held back because of it. That happens for an object with `dependentsWaitFor = "existence"`, such as an Envoy Gateway policy. The deploy itself keeps the objects that left the build, but its output suggests `kix gc`, which deletes them although their replacements never became ready.

Seen on kind with a renamed `SecurityPolicy` and `ClientTrafficPolicy`. The deploy exited 1, both new policies were `Conflicted`, and both old ones still applied. `kix gc` exited 0 and deleted the old ones. The controller then accepted the new ones, so no request got past the policy in this run. A replacement that is refused for another reason would leave nothing that works.

An object whose dependents wait until it is ready does not have this problem: the record ends `Failed`, and `kix gc` keeps the old object.
