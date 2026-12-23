+++
kind = "added"
cli = ["kix plan", "kix deploy --plan FILE", "kix deploy --dry-run"]
+++
`kix plan`, `kix deploy`, and `kix deploy --dry-run` now show each object of the build that is already on the cluster although no Kix cluster deploys it, such as a Namespace made with `kubectl create` to hold a Secret before the first deploy, as an adoption: the deploy takes the object over, as it did before without saying so. Text and Markdown plans list these objects with the field managers that made them, and the plan file lists them under `adopts` with each object's `uid`. `kix deploy --plan` refuses to adopt an object the saved plan did not list with the same `uid`, such as one made, or deleted and made again, after the plan was saved. Plan files saved by an older Kix are not held to adoptions.
