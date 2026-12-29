# Nothing updates the container images that the Kix library pins

The daily update (`.github/bump/`) moves the images of packages. The library
pins three images of its own, and no workflow looks at them:
`docker.io/library/python` and `docker.io/curlimages/curl` in
`kix/lib/vocab/health-check.nix`, and `registry.k8s.io/kubectl` in
`kix/lib/vocab/options.nix` (`webhookCheck`). They get no security fixes until
a person changes them by hand.

A fix could be an entry for the library in `.github/bump/sources.toml`.
