+++
kind = "fixed"
+++
`kix status --from-objects` uses much less memory and time. On a 220 MB JSON file of 7,000 objects, it needed about 1.5 GB of memory and 14 seconds, and now needs about 250 MB and 2 seconds. It could run out of memory in a container with a 512 MiB limit. YAML files improve less, because Kix has to read a YAML file whole, so save the objects of a large cluster with `kubectl get --show-managed-fields -o json`.
