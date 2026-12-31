+++
kind = "changed"
cli = ["kix pin set --note"]
+++
`kix pin set <key> --note "<text>"` without other flags now changes only the note of an existing pin. It no longer looks up the tag in the registry, which could move the pin to a new digest.
