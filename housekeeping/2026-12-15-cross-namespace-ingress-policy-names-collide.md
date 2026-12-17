# 2026-12-15 · `kix/lib` network policy derivation · Two same-named consumers in two namespaces that reach one Service fail the build with a duplicate policy name.

The ingress policy Kix writes in the Service's namespace is named
`<consumer>-deployment-<consumer>-to-<service>-ingress`, which leaves out the
consumer's namespace. So `apps/consumer` and `web/consumer` both reading
`storage/garage`'s `out.url` fail `validation.uniqueResources`
(`CiliumNetworkPolicy/storage/consumer-deployment-consumer-to-garage-ingress`).
A shared store, database, or queue with an app deployed in several namespaces
under one name hits it. Seen while writing kix/lib/tests/units/garage.nix,
which names its consumers per namespace to step around it.

Loki hits it too: `logs/loki` and `logs-old/loki`, each with an `s3Bucket` on one Garage, fail with `CiliumNetworkPolicy/storage/loki-statefulset-loki-to-garage-ingress` (seen on kind with clusters/test-loki-bucket.nix). One Loki per team or environment, all named `loki`, sharing a store is the common shape.
