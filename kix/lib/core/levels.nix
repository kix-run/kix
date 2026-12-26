# Build the sets that hold stable and experimental packages and contracts.
{ lib }:
let
  inherit (import ./error.nix { inherit lib; }) fail;
in
rec {
  names = [
    "stable"
    "experimental"
  ];

  # Return the entries of `dir` that `keep name type` accepts, as an
  # attribute set from entry name to `load path name`.
  list =
    {
      dir,
      keep,
      load,
    }:
    lib.mapAttrs' (file: _: load (dir + "/${file}") file) (lib.filterAttrs keep (builtins.readDir dir));

  # Merge the two levels into the set a cluster or a package reads. Stable
  # entries sit at the top and again under `stable`, which holds nothing
  # else. Under `experimental`, a name that has only a stable entry fails
  # with an error that gives the stable spelling, which is what a user sees
  # after an entry graduates. At the top, a name that has only an
  # experimental entry is refused with the experimental spelling. Code that
  # walks the entries of a level reads the unmerged set, because walking the
  # merged one meets those errors.
  merge =
    {
      # How a user spells the set, such as `packages` or `kix.contracts`.
      prefix,
      # What one entry is called in an error, such as `package`.
      noun,
      stable,
      experimental,
      # Return the value that stands at the top for an experimental entry,
      # given the error to show. The default throws when the name is read.
      # A set that is read whole, as `availablePackages = packages` reads
      # the packages, passes a function that returns a value instead.
      refuse ? fail,
      # Extra error fields, such as `{ id = "K1234"; }` for the change record,
      # for the experimental name of each entry that graduated recently.
      graduatedErrors ? { },
    }:
    let
      reserved = lib.filter (name: stable ? ${name} || experimental ? ${name}) names;
      graduated = lib.mapAttrs (
        name: _:
        fail (
          {
            message = "`${prefix}.experimental.${name}` is stable now.";
            fix = "Write `${prefix}.${name}`.";
          }
          // graduatedErrors.${name} or { }
        )
      ) (removeAttrs stable (builtins.attrNames experimental));
      experimentalOnly = lib.mapAttrs (
        name: _:
        refuse {
          message = "`${prefix}.${name}` does not exist, because ${name} is an experimental ${noun}.";
          fix = "Write `${prefix}.experimental.${name}`.";
        }
      ) (removeAttrs experimental (builtins.attrNames stable));
    in
    assert lib.assertMsg (reserved == [ ])
      "${prefix}: ${lib.concatStringsSep " and " reserved} cannot be the name of an entry, because `${prefix}.stable` and `${prefix}.experimental` hold the two levels.";
    experimentalOnly
    // stable
    // {
      inherit stable;
      experimental = graduated // experimental;
    };
}
