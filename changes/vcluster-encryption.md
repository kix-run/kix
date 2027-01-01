+++
kind = "added"
packages = ["experimental/vcluster"]
+++
`vcluster` can encrypt the Secrets in a virtual cluster's own store. Give the instance a key as `deps.encryptionKey`. Without it, they are in the store as plain text, as before. The package's notes say what this protects and what it does not, and how to start, to change the key, and to stop.
