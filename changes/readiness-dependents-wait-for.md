+++
kind = "added"
library = ["scope.mkCRD", "scope.mkCRDRef", "scope.mkCR"]
cli = ["kix deploy", "kix rollback"]
+++
A custom resource's `readiness` takes the key `dependentsWaitFor = "existence"`. The objects that require the resource then deploy once Kix has applied it, and Kix waits for its readiness after that. Use it for a kind whose controller judges a resource only once such an object exists, such as a Gateway API policy that its Gateway requires. An older CLI ignores the key. Beside a rule it can read, it makes those objects wait until the resource is ready, so upgrade the CLI before you use the key.
