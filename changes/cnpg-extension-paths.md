+++
kind = "added"
packages = ["cnpg-cluster"]
+++
Existing clusters need no changes. Each `extensions` entry on `cnpg-cluster` now accepts `extension_control_path`, `dynamic_library_path`, `ld_library_path`, `bin_path`, and `env`, and passes them to `spec.postgresql.extensions` on the `Cluster`. Use these options when an extension image stores control files, libraries, or binaries outside CloudNativePG's default directories, or needs environment variables set in the PostgreSQL process.
