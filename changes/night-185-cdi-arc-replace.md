+++
kind = "changed"
packages = ["experimental/cdi", "experimental/arc"]
+++
A deploy that changes the spec of a DataVolume built with `cdi.out.mkDataVolume` now deletes the DataVolume and its disk and creates it again, after you pass `--accept-migrations`. Before, CDI refused the change and the deploy stopped. When `arc`'s `release` changes, a deploy now replaces each AutoscalingRunnerSet after the new controller is ready, so the runner sets no longer disappear until a second `kix deploy --reconcile`. Kix replaces an object only after a deploy has recorded these fields for it. So deploy once with this version before you change a DataVolume's spec or `arc`'s `release`; a change in that first deploy is applied in place, as before.
