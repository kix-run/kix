+++
kind = "silent"
packages = ["experimental/falco"]
+++
The alert `FalcoDown` now has the severity `warning`, not `critical`. If you route it by its severity, check that it still reaches the right receiver. It fires for each agent that does not answer, while the agents on the other nodes go on watching.
