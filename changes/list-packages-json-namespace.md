+++
kind = "added"
+++
`kix list packages <cluster> -o json` gives each instance a `namespace` field, so a program can tell apart instances that share a name without parsing `status`.
