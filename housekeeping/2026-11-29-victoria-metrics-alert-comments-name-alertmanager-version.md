# 2026-11-29 · `kix/packages/stable/victoria-metrics-alert/` · Two comments name the Alertmanager version the alertmanager package runs, and they go stale on each bump.

`alertmanager-inline-secrets.nix` (line 9) says the alertmanager package runs v0.35.0. The bump to v0.35.1 leaves that text wrong, and the bump could not edit it, because this folder is outside the bump's allowed files. The helpers' cited code is unchanged in v0.35.1, so the source citations stay true. Give the comments a version-free phrase, or have the bump check name them. Found while bumping `experimental/alertmanager`.
