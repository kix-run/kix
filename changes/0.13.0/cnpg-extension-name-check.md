+++
kind = "fixed"
packages = ["cnpg-cluster"]
+++
If a `cnpg-cluster` instance has an `extensions` entry whose `name` exceeds 59 characters or starts or ends with `-` or `_`, update `name` so it is at most 59 characters and starts and ends with a lowercase letter or digit. CloudNativePG already rejected those names when applying the `Cluster`; `cnpg-cluster` now stops the build instead. It also stops the build when two entries in `extensions` list the same extension in `provides`, or when `extension_control_path`, `dynamic_library_path`, `ld_library_path`, or `bin_path` contains an empty path or `..`.
