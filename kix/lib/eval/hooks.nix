# Collect the hooks plugins register.
#
# `collectHooks` sorts a channel's hooks by priority, then name, and checks
# each result against the keys its channel allows. A workload interceptor's
# `marks` are kept under its name, and an instance processor reads them with
# `ctx.marksOf`.

{ lib }:

let
  inherit (import ../core/error.nix { inherit lib; }) fail;
  # Allowed result keys per hook channel. `collectHooks` validates each hook's
  # return value against this map so misspelled keys fail immediately.
  channelResultKeys = {
    workloadInterceptors = [
      "requires"
      "resources"
      "warnings"
      "podSpec"
      "spec"
      "marks"
    ];
    instanceProcessors = [
      "resources"
      "warnings"
    ];
    clusterProcessors = [
      "resources"
      "checks"
      "warnings"
    ];
  };

  defaultPriority = 1000;

  # Workload `spec` fields an interceptor may not return in `spec`. Kix
  # checks the selector against the pod template before the interceptors
  # run, and pod fields go through `podSpec`.
  specOwnedByPods = {
    selector = null;
    template = null;
    jobTemplate = null;
  };
in

rec {
  # Collect and sort hooks for `channel` by ascending priority, then by name.
  # Each hook is either a function (default priority 1000) or
  # `{ priority ? 1000; fn; }`. For `clusterProcessors`, this order determines
  # the Activation `extraDeps` order and manifest hashes.
  collectHooks =
    config: channel:
    let
      allowedKeys = channelResultKeys.${channel} or (fail "unknown hook channel '${channel}'.");

      normalize =
        name: v:
        if builtins.isFunction v then
          {
            inherit name;
            priority = defaultPriority;
            fn = v;
          }
        else if builtins.isAttrs v && v ? fn then
          {
            inherit name;
            priority = v.priority or defaultPriority;
            fn = v.fn;
          }
        else
          fail "hooks.${channel}.${name} must be a function `ctx -> result` or `{ priority ? ${toString defaultPriority}; fn; }` (got ${builtins.typeOf v}).";

      checkResult =
        name: result:
        if !(builtins.isAttrs result) then
          fail "hooks.${channel}.${name} returned ${builtins.typeOf result}, and it must return an attribute set with keys: ${builtins.concatStringsSep ", " allowedKeys}."
        else
          let
            unknown = builtins.filter (k: !(builtins.elem k allowedKeys)) (builtins.attrNames result);
          in
          if unknown != [ ] then
            fail {
              message = "hooks.${channel}.${name} returned unknown result keys: ${builtins.concatStringsSep ", " unknown}.";
              fix = "Return only these keys for this channel: ${builtins.concatStringsSep ", " allowedKeys}.";
            }
          else if channel == "workloadInterceptors" && result ? marks && !(builtins.isAttrs result.marks) then
            fail {
              message = "hooks.${channel}.${name} returned `marks` of type ${builtins.typeOf result.marks}; `marks` must be an attribute set. Kix stopped evaluation.";
              fix = "Return `marks` as an attribute set, or omit `marks`.";
            }
          else if
            channel == "workloadInterceptors"
            && result ? spec
            && (
              !(builtins.isAttrs result.spec)
              || builtins.attrNames (builtins.intersectAttrs specOwnedByPods result.spec) != [ ]
            )
          then
            let
              forbidden =
                if builtins.isAttrs result.spec then
                  builtins.attrNames (builtins.intersectAttrs specOwnedByPods result.spec)
                else
                  [ ];
            in
            fail {
              message =
                if !(builtins.isAttrs result.spec) then
                  "hooks.${channel}.${name} returned `spec` of type ${builtins.typeOf result.spec}; `spec` must be an attribute set. Kix stopped evaluation."
                else
                  "hooks.${channel}.${name} returned disallowed key${
                    lib.optionalString (builtins.length forbidden != 1) "s"
                  } in `spec`: ${lib.concatMapStringsSep ", " (k: "`${k}`") forbidden}. Kix stopped evaluation.";
              fix = "Return `spec` as an attribute set of workload fields without `selector`, `template`, or `jobTemplate`. Return pod spec fields in `podSpec` instead.";
            }
          else if channel == "workloadInterceptors" && result ? marks then
            result // { marks.${name} = result.marks; }
          else
            result;

      # Give an instance processor `ctx.marksOf`, which returns the marks
      # its own workload interceptor of the same name left on a resource.
      withMarks =
        name: ctx:
        if channel == "instanceProcessors" then
          ctx // { marksOf = r: r._build.hookMarks.${name} or { }; }
        else
          ctx;

      registered = lib.mapAttrsToList normalize (config.hooks.${channel} or { });
      sorted = lib.sort (
        a: b: if a.priority != b.priority then a.priority < b.priority else a.name < b.name
      ) registered;
    in
    map (h: ctx: checkResult h.name (h.fn (withMarks h.name (withEmit h.name ctx)))) sorted;

  # Give hook `name` its own `ctx.emit` from the `emitFor` its caller
  # passes, so every object the hook builds names it in
  # `kix.run/derived-by`. A context without `emitFor` stays as it is.
  withEmit =
    name: ctx:
    if ctx ? emitFor then removeAttrs ctx [ "emitFor" ] // { emit = ctx.emitFor name; } else ctx;

  # Force each check in order. Each check is a lazy value that throws its own
  # error message on failure and evaluates to null on success.
  runChecks = checks: builtins.foldl' (acc: c: builtins.seq c acc) null checks;
}
