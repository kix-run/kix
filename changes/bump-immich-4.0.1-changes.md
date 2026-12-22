+++
kind = "changed"
packages = ["experimental/immich", "experimental/immich-machine-learning"]
+++
`immich-machine-learning` downloads the `v2` files of its models again after the upgrade to Immich 4.0.1, and smart search can order its results slightly differently. If the worker has no internet access, add the new files to its model cache first, or set `env.MACHINE_LEARNING_MODEL_REVISION = "main"` to keep the old ones. An existing installation keeps its smart search model, unless the admin UI saved another model that Immich 3.4.3 ignored, and a new one starts with `ViT-B-16-SigLIP2__webli`. New thumbnails are 360 pixels by default instead of 250. Users can now sign in with passkeys, unless you set `settings.passkey.enabled = false`. `env` on `immich` accepts Immich's new `IMMICH_CONFIG_*` variables, which set any setting that the package does not set itself. The server also has a new empty `/cache` volume, which Immich plans to use for data it can download again.
