# Check a dependency against `deps.<arg>.instanceOf`, in which a package says
# which package `<arg>` must be an instance of.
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
in
{
  # Return `dep` with its `out` checked when the package declares
  # `instanceOf` for the dependency `arg`. The check runs when something
  # reads `out`, so two instances may still read each other.
  checkInstanceOf =
    {
      scope,
      enrichment,
    }:
    arg: dep:
    if (enrichment.${arg} or { }) ? instanceOf then
      dep
      // {
        out = checkedOut {
          inherit scope arg dep;
          inherit (enrichment.${arg}) instanceOf;
        };
      }
    else
      dep;
}
