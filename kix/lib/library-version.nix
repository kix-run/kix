# Return the version of this Kix library, such as "0.10.0" or
# "0.10.0-rc.8". It is the workspace version in cli/Cargo.toml, the file a
# release bumps, so it equals the version the Kix program reports. Kix
# compares the two after evaluation. A copy of the library without that
# file has no version, and this returns null.
let
  cargoToml = ../../cli/Cargo.toml;
in
if builtins.pathExists cargoToml then
  (builtins.fromTOML (builtins.readFile cargoToml)).workspace.package.version
else
  null
