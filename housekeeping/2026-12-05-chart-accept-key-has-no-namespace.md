# 2026-12-05 · `kix/lib/helm.nix` · An `importChart` `accept` key names an object as `Kind/name`, so one key covers same-named objects in two namespaces.

A chart can render two objects of the same kind and name in different
namespaces. `accept."<Kind>/<name>"` holds no namespace, so one entry accepts
the finding on both, and a package cannot accept it on one and leave the other
checked. `replaceResource` and `get` name chart objects the same way.
