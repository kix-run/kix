# Find credentials written inline in the settings of a program that builds on
# prometheus/common, such as Alertmanager or the blackbox exporter.
#
# `secretKeys` maps each further key that holds a credential, wherever it
# appears, to what to write instead. `secretKeysIn.<parent>` does so for keys
# directly under the setting `<parent>`.
#
# Return "<path> (<what to write instead>)" for each one under `settings`,
# which the option `option` holds.
#
#   import ./inline-credentials.nix { inherit lib; } {
#     option = "modules";
#   } settings

{ lib }:
let
  inFile = k: "read it from a file with `${k}_file`";
  # The `Secret` fields of config/http_config.go in prometheus/common v0.74.0:
  # basic_auth, authorization, oauth2, tls_config, and http_headers.
  httpKeys =
    lib.genAttrs [
      "password"
      "credentials"
      "client_secret"
      "client_certificate_key"
      "bearer_token"
      "key"
    ] inFile
    // {
      secrets = "read them from files with `files`";
    };
in
{
  option,
  secretKeys ? { },
  secretKeysIn ? { },
}:
settings:
let
  keys = httpKeys // secretKeys;
  walk =
    path: parent: v:
    if builtins.isAttrs v then
      lib.concatLists (
        lib.mapAttrsToList (
          k: child:
          let
            here = "${path}.${k}";
            remedy = secretKeysIn.${parent}.${k} or keys.${k} or null;
          in
          if
            remedy != null
            && !(builtins.isAttrs child)
            && !(builtins.elem child [
              null
              ""
              [ ]
            ])
          then
            [ "${here} (${remedy})" ]
          else
            walk here k child
        ) v
      )
    else if builtins.isList v then
      lib.concatLists (lib.imap0 (i: walk "${path}[${toString i}]" parent) v)
    else
      [ ];
in
walk option "" settings
