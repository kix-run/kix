# 2026-12-29 · `clusters/*.kind.json` · Nothing updates the kind node image that a test cluster pins.

Sixteen test clusters name a `kindest/node` image in their `.kind.json` file:
fifteen name v1.36.4, and one names v1.35.0. No workflow looks for a newer one,
so these tests stay on an old Kubernetes until a person edits each file. The
other clusters use the default image of the kind version in nixpkgs. The daily
update and `bump-library-images.yml` deploy these clusters without a person
who would notice.
