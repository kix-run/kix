+++
kind = "changed"
+++
When a release note applies to more than five packages, `kix upgrade` no longer prints every package name. It lists up to five packages your clusters use and counts the rest, such as `harbor, valkey, and 64 more`. If your clusters use none of them, or you pass `--dry-run`, it prints only the package count, such as `66 packages`. When a build fails during `kix upgrade` and all required config changes come from one release, notes without package names no longer repeat the version from the heading.
