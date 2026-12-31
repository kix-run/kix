+++
kind = "silent"
cli = ["kix upgrade"]
+++
`kix upgrade` now removes an instance pin from the pin file once Kix has the version of the pin or a newer one. This applies to pins that were newer than their package before the upgrade. The pins of one instance go together. The output lists each removed pin with its note. Commit the pin file together with `flake.nix` and `flake.lock`, also in scripts that run the upgrade. To keep an app on its pinned version, give the reason before you upgrade: `kix pin set <namespace>/<instance> --hold-back "<reason>"`. The upgrade stops before the build when a pin is older than its package and gives no reason.
