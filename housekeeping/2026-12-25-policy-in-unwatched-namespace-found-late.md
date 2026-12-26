# 2026-12-25 · `kix/packages/experimental/envoy-gateway-controller` · The build accepts a policy in a namespace the controller does not watch.

With `watchNamespaces`, the controller writes no status on a policy in any other
namespace, so the deploy waits until its time limit. The message says that
`status.ancestors` has no entries yet, and does not say why.

The build knows both namespaces. It already refuses an `envoy-gateway` instance
in a namespace that is not listed, but not a policy that another package creates
from `out.crds`, because a CRD handle checks nothing about the namespace of its
custom resources.
