# Check the per-object arguments of `importChart`, `accept` and `needs`,
# against the objects the chart rendered.

{ lib }:

{
  # Return `{ argsOf; absentAccept; checked; }`:
  #
  # - `argsOf raw` is the `accept` and `needs` builder arguments of a
  #   rendered object.
  # - `absentAccept` is the checked entries of `accept` for objects the
  #   chart did not render, as `{ kind; name; accept; absent = true; }`. The
  #   scorecard reports each as an unused acceptance.
  # - `checked` is true once `needs` is valid. A `needs` entry for an object
  #   the chart did not render stops the build, because its reasons would
  #   explain a risk nothing takes.
  chartObjectArgs =
    {
      accept,
      needs,
      # The `<Kind>/<name>` of every object the chart rendered, as attribute
      # names.
      renderedIds,
      # The caller's `fail`, which names the instance.
      failChart,
      releaseName,
      # The scope's check of an `accept` argument.
      checkAccept,
    }:
    let
      acceptByObject =
        if builtins.isAttrs accept then
          accept
        else
          failChart {
            message = "importChart (${releaseName}): `accept` must be an attribute set keyed by `<Kind>/<name>`, got ${builtins.typeOf accept}. Kix stopped evaluation.";
            fix = "Key each list of accepted findings by resource, such as `accept.\"<Kind>/<name>\" = [ { rule = \"reliability.hasLivenessProbe\"; reason = \"...\"; } ];`.";
          };

      absentAccept = map (
        key:
        let
          parts = lib.splitString "/" key;
          object = {
            kind = builtins.head parts;
            name = lib.concatStringsSep "/" (builtins.tail parts);
          };
        in
        if builtins.length parts < 2 || object.kind == "" || object.name == "" then
          failChart {
            message = "importChart (${releaseName}): invalid `accept` key `${key}`. Each key must identify a chart resource as `<Kind>/<name>`, so Kix stopped evaluation.";
            fix = "Include the resource kind and name in the key, such as `accept.\"Deployment/${key}\"`.";
          }
        else
          object
          // {
            absent = true;
            accept = checkAccept "importChart (${releaseName})" (object // { accept = accept.${key}; });
          }
      ) (builtins.filter (key: !(renderedIds ? ${key})) (builtins.attrNames acceptByObject));

      checked =
        let
          absent = builtins.filter (key: !(renderedIds ? ${key})) (builtins.attrNames needs);
        in
        if !(builtins.isAttrs needs) then
          failChart {
            message = "importChart (${releaseName}): `needs` must be an attribute set keyed by `<Kind>/<name>`, got ${builtins.typeOf needs}. Kix stopped the build.";
            fix = "Set `needs` to an attribute set keyed by `<Kind>/<name>`, such as `needs.\"DaemonSet/<name>\" = { hostPath = \"<reason>\"; };`.";
          }
        else if absent != [ ] then
          failChart {
            message = "importChart (${releaseName}): `needs.\"${builtins.head absent}\"` does not match any resource rendered by the chart, so Kix stopped the build.";
            fix = "Match the `<Kind>/<name>` key to a workload the chart renders, or remove the entry. If chart values disable the workload, guard the entry with `lib.optionalAttrs`.";
          }
        else
          true;

      argsOf =
        raw:
        let
          id = "${raw.kind}/${raw.metadata.name}";
        in
        lib.optionalAttrs (acceptByObject ? ${id}) { accept = acceptByObject.${id}; }
        // lib.optionalAttrs (needs ? ${id}) { needs = needs.${id}; };
    in
    {
      inherit argsOf absentAccept checked;
    };
}
