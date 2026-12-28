+++
kind = "added"
+++
`kix upgrade -o json` prints one JSON document about the upgrade, so that a CI job can run `kix upgrade` and read the result. The document says how the upgrade ended, the versions it started from, reached, and was asked for, the clusters it moves, each cluster that failed to build with its error, and the release notes that apply. It is printed also when the upgrade fails. The rest of the output then goes to stderr. `-o yaml` prints the same document as YAML.
