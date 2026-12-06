# 2026-10-02 · `kix/packages/cdi` · Changing a DataVolume's spec halts the deploy, because CDI's webhook refuses spec updates.

A deploy that changes the spec of a DataVolume built with `cdi.out.mkDataVolume`
fails with `admission webhook "datavolume-validate.cdi.kubevirt.io" denied the
request: Cannot update DataVolume Spec` and cancels everything after it. Kix
recreates an object only when its id is in the orphan set, so the user has to
delete the DataVolume (and its data) by hand. Seen in the W6 kind run K7 when
`storage.accessModes` was added to the `scratch` DataVolume of
`clusters/test-virtualization.nix` on a live cluster.

Confirmed on kind, 2026-12-05, with CDI v1.67.0 on `test-virtualization`: changing `scratch`'s storage request from 64Mi to 80Mi stopped the deploy at its dry run with `datavolume-validate.cdi.kubevirt.io` "Cannot update DataVolume Spec". The dry run now catches it, so nothing was applied, but the user still has to delete the DataVolume and its data by hand to change it.
