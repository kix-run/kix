# Check a dependency against what a package says about it: the package it must
# be an instance of (`deps.<arg>.instanceOf`), and the contract it must meet
# (`deps.<arg>.contract`).
{ lib }:

let
  # Return the `out` of `dep`, the dependency `arg`, or fail when it lacks a
  # path in `reads`, such as "crds.Kafka". `package` publishes these paths,
  # and is written as a cluster names it after `packages.`. The check reads
  # what `dep` publishes and not its package, so an instance of another
  # package that publishes the same paths passes. `release` is the
  # "major.minor" release this package is written for. It is compared only
  # when `dep` publishes a `release`. `otherwise` ends the fix with what to
  # do without such an instance.
  checkedOut =
    {
      scope,
      arg,
      dep,
      instanceOf,
    }:
    let
      check =
        {
          package,
          reads,
          release ? null,
          otherwise ? null,
        }:
        let
          out = dep.out or { };
          missing = builtins.filter (path: !(lib.hasAttrByPath (lib.splitString "." path) out)) reads;
        in
        if missing != [ ] then
          scope.fail {
            dependency = arg;
            message = "The ${arg} dependency is not an instance of ${lib.last (lib.splitString "." package)} (for example, because it uses kix.mkImport). It does not publish ${
              lib.concatMapStringsSep ", " (path: "out.${path}") missing
            }, which this package reads.";
            fix =
              "Set deps.${arg} = ref.<namespace>.<instance> to an instance of packages.${package}."
              + lib.optionalString (otherwise != null) " ${otherwise}";
          }
        else if
          release != null
          && out ? release
          && lib.versions.majorMinor (lib.removePrefix "v" out.release) != release
        then
          scope.fail {
            dependency = arg;
            message = "The ${arg} dependency runs release ${out.release} of its software, and this package is written for release ${release}.";
            fix = "Use this package and packages.${package} from the same version of Kix.";
          }
        else
          out;
    in
    check instanceOf;

  # Return `out`, what the dependency `arg` publishes, or fail with the
  # contract's error when it lacks a required field. This does not look at the
  # value of a field, because two instances may each compute one from the
  # other's `out`. `meta.nix` evaluates the contract's assertions, which do.
  meetingOut =
    {
      scope,
      arg,
      dep,
      contract,
    }:
    out:
    if
      builtins.all (f: out ? ${f} || !(contract.fields.${f}.required or true)) (
        builtins.attrNames contract.fields
      )
    then
      out
    else
      (contract.requireAs arg scope dep).out;
in
{
  # Return `dep`, the dependency `arg`, with its `out` checked against what the
  # package declares. The check runs when something reads `out`, so it comes
  # before the code that needs a field, and two instances may still read each
  # other.
  checkDependency =
    {
      scope,
      enrichment,
    }:
    arg: dep:
    let
      declared = enrichment.${arg} or { };
      ofInstance =
        if declared ? instanceOf then
          checkedOut {
            inherit scope arg dep;
            inherit (declared) instanceOf;
          }
        else
          dep.out or { };
      out =
        if declared ? contract then
          meetingOut {
            inherit scope arg dep;
            inherit (declared) contract;
          } ofInstance
        else
          ofInstance;
    in
    if dep == null || !(declared ? instanceOf || declared ? contract) then
      dep
    else
      (if builtins.isAttrs dep then dep else { }) // { inherit out; };
}
