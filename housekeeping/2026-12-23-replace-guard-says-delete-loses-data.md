# 2026-12-23 · `kix/lib/core/kind-facts.nix` · A kind cannot say that a replace must stop and that a delete keeps the data.

`declaredFixedFieldsOf` sets `losesData` from `holdsData == true`, and the CLI
uses that one mark for two questions. A replace with `losesData` stops the deploy
until the person accepts it, and a delete with it is listed as "Deleting it deletes
its stored data." For a KafkaNodePool the first is wanted, because replacing the
controllers breaks the Kafka. The second is wrong, because `kafka-cluster` sets
`deleteClaim: false` and Kubernetes keeps the volume claims. The plan says so on
the cautious side, and the header of `kafka-cluster` corrects it.

Options: let `holdsData` return a third answer, such as `"kept"`, for an object
whose volumes stay, or let `replaceOnChange` say by itself that a replace needs to be
accepted.
