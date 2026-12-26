# Format and inspect container image references (`{ repository; tag; digest?; }`)
# for `kix.image`. These helpers do not validate digest syntax or query a
# registry. See `pins.nix` for pin file loading and validation.
{ lib }:

let
  inherit (import ../core/error.nix { inherit lib; }) fail;
  versions = import ../core/version.nix { inherit lib; };

  needField =
    caller: image: field:
    let
      v = image.${field} or null;
    in
    if v == null || v == "" then
      fail {
        message = "${caller}: '${field}' is missing or empty in image ${builtins.toJSON image}.";
        fix = "An image needs at least { repository, tag }.";
      }
    else
      v;
in
{
  # Render `repository:tag` with `@digest` appended when `digest` is non-null.
  # Discard string context so Nix-built image tags do not add build-time
  # store dependencies to rendered manifests while still allowing
  # `kix-image-sources.json` to classify the option value as `nix_built`.
  ref =
    image:
    builtins.unsafeDiscardStringContext (
      "${needField "kix.image.ref" image "repository"}:${needField "kix.image.ref" image "tag"}"
      + lib.optionalString (image.digest or null != null) "@${image.digest}"
    );

  # Return the version the image's tag names, or null when the tag names
  # none. A package publishes it as `out.version`, so an instance that
  # runs another image reports the version it runs.
  version =
    image:
    let
      tag = image.tag or null;
    in
    if tag == null then null else versions.ofTag (builtins.unsafeDiscardStringContext tag);

  # Return the major.minor version the image's tag names, such as "9.2" for
  # `9.2.2-alpine`, or null when the tag names none. A package gives it as
  # `dataVersion` when patch releases share a data format.
  minorVersion =
    image:
    let
      tag = image.tag or null;
      minor = if tag == null then null else versions.minorOf (builtins.unsafeDiscardStringContext tag);
    in
    if minor == null then null else lib.concatMapStringsSep "." toString minor;

  # Return true when `image.digest` is present and non-null.
  isPinned = image: (image.digest or null) != null;

  # Return an assertion that the image's tag names the major.minor of
  # `release`, or one of the minors in `also` (such as "1.9"). A leading
  # `v` and anything after the minor number are ignored, because a user
  # may point the image at a rebuild that tags in another form. A
  # package puts it in `assertions` for each image whose files it
  # vendors from `release`. `reason` says what the release binds, and
  # `fix` says how to move the package to another release.
  checkRelease =
    {
      image,
      release,
      reason,
      option ? "image",
      also ? [ ],
      fix ? null,
    }:
    let
      tag = builtins.unsafeDiscardStringContext (needField "kix.image.checkRelease" image "tag");
      releaseMinor = versions.minorOf release;
      prefix = if builtins.match "[vV].*" release == null then "" else builtins.substring 0 1 release;
      minorText = m: prefix + lib.concatMapStringsSep "." toString m;
      accepted = map versions.minorOf also ++ [ releaseMinor ];
      acceptedText =
        let
          texts = map minorText accepted;
          n = builtins.length texts;
        in
        if n == 1 then
          builtins.head texts
        else
          lib.concatStringsSep ", " (lib.take (n - 1) texts) + ", or ${lib.last texts}";
      tagMinor = versions.minorOf tag;
      path = "${option}.tag";
    in
    if releaseMinor == null || builtins.elem null accepted then
      fail {
        message = "kix.image.checkRelease: release (${builtins.toJSON release}) or an entry in also (${builtins.toJSON also}) is missing major and minor version numbers, so Kix cannot check this image tag.";
        fix = "Pass a version with at least major and minor numbers, such as \"v1.10.0\" for release and \"1.9\" in also.";
      }
    else
      {
        assertion = builtins.elem tagMinor accepted;
        option = path;
        message = "${path} \"${tag}\" is not a ${acceptedText} release. It must be one because ${reason}.";
        fix =
          "Set ${path} to a tag from the ${acceptedText} release series, or remove ${path} to use the default."
          + lib.optionalString (fix != null) " ${fix}";
      };
}
