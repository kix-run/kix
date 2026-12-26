+++
kind = "added"
library = ["scope.mkCRD", "scope.mkCRDRef", "scope.mkCR"]
cli = ["kix deploy", "kix status"]
+++
A custom resource's `readiness` can now read a status that holds a list whose entries each have their own `conditions`, such as the `status.ancestors` of a Gateway API policy. `readiness = { everyCondition = { path = "/status/ancestors"; type = "Accepted"; status = "True"; }; }` is ready when the list has at least one entry and every entry has the condition. In `failed`, `{ anyCondition = { path = "/status/ancestors"; type = "Accepted"; status = "False"; }; }` fails the resource once one entry has the condition for the current spec, and the error shows the reason and message the controller gave.
