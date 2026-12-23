# 2026-12-23 · `cli/kix/src/cluster/readiness/declared.rs` · A deploy that waits for an operator does not show the reason the operator already gives.

While it waits, and when its time is up, `kix deploy` prints only the condition the
package waits for. Two cases with `kafka-cluster` on Strimzi 1.4.0:

- The Kafka had `NotReady=True` with the message "The current metadata version
  (4.4-IV2) has to be lower or equal to the Kafka broker version we are downgrading
  to (4.3.2)". The deploy printed "declared readiness condition Ready=True,
  currently no Ready condition yet" for 300 seconds, and then the same as its error.
  The package cannot list this condition under `failed`, because Strimzi gives it the
  reason `CompletionException`, which it also uses for errors that go away.
- A new broker stayed `Pending`, because no node could take it. The scheduler's
  message was on the pod, and the deploy named only the node pool.

Options: print the other conditions of the object, with their messages, next to the
missing one, or also print the newest warning events of the object and of the pods
its `operands` select.
