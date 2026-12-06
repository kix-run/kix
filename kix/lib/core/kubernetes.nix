# Name the Kubernetes minor versions this Kix release supports.
#
# Every stable package's `meta.k8s` range accepts each version in `window`
# (the test `k8s-window-stable-packages-cover-it`), so a cluster inside the
# window builds with any set of stable packages. A new Kubernetes minor
# moves both bounds in a Kix minor release.
#
# `minimum` is the oldest Kubernetes Kix runs against. A cluster whose
# `k8sVersion` is older fails the build with [K7858], and the CLI refuses an
# older API server with the same id. The CLI test
# `the_library_and_the_cli_agree_on_the_minimum` checks that both use the
# same version.
{
  minimum = "1.30";

  window = {
    minVersion = "1.36";
    maxVersion = "1.37";
  };
}
