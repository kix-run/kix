# 2026-12-29 · `kix/packages/stable/victoria-metrics-operator/default.nix` · The image of the config reloader names no registry.

`extraImages` lists `victoriametrics/operator`, while every other image starts with its registry, such as `docker.io/`. The test `image-digests-defaults-name-registry` reads only the defaults of `kix.options.image`, so it does not see an image that a package builds with `kix.image.ref`.
