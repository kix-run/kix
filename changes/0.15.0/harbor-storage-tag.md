+++
kind = "fixed"
packages = ["harbor"]
+++
`registry.settings.storage.tag` is refused at build. Harbor's registry reads `tag` as a second storage driver and does not start, but the package used to accept it. Remove `tag` from `registry.settings.storage`.
