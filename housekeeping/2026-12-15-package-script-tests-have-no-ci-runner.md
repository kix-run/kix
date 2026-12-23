# 2026-12-15 · `kix/packages/*/` · Python scripts that packages ship to Jobs have no test runner in CI.

kix/packages/experimental/garage/test_layout.py and
garage-bucket/test_bucket.py test the scripts the garage Jobs run, and
loki/test_bucket_guard.py tests loki's bucket-guard init container, and
ceph-object-bucket/test_bucket.py tests its bucket Job, but no
workflow or flake check runs them, so they pass or fail only when someone
runs `python3 -m unittest discover -s <package dir>` by hand. Other
packages' health-check and setup scripts have no tests at all. A breaking
change to one shows up only in a kind deploy.
