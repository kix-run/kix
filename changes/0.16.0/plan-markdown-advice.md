+++
kind = "fixed"
cli = ["kix plan", "kix diff"]
+++
The Markdown that `kix plan` and `kix diff` write, for example into a pull request comment, now gives the same advice as the text output. For a field ownership conflict it names the ways to solve it: `--force-conflicts`, or `ownership.cede` on the resource. For a stateful workload that gets another name it says that the deploy needs `--accept-migrations`, that Kix does not copy the data, and what happens to the old workload. It also lists the removed objects that stay because another Kix cluster deploys them or something changed them, and says when Kix could not check for drift.
