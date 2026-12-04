+++
kind = "fixed"
+++
The `kix.run/inverse-deps` annotation on a PackageInstance no longer lists import markers, such as the marker of a `scope.mkServiceRef`. Kix never applies those markers, and an entry such as `PackageInstance/postgres` read like a dependency's PackageInstance. The first deploy after the upgrade applies the changed PackageInstance records again.
