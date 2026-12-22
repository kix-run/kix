# The Immich release that `immich` and `immich-machine-learning` default to.
# Upstream publishes immich-server and immich-machine-learning under one tag,
# and the server calls machine-learning endpoints of its own release, so a
# bump changes `version` and both digests together.
let
  version = "4.0.1";
in
{
  inherit version;
  tag = "v${version}";

  # Multi-arch index digests of `tag` (`crane digest <repository>:<tag>`).
  digests = {
    server = "sha256:f77527b0defb6cb2a031913d654664096258383d80888cae77c15661b9593907";
    machineLearning = "sha256:0d8d2f2fcb6da353f4b1ed033300f96748b4a22153bea0d7c47f95053637ccc5";
  };
}
