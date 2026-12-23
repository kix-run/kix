# Tie an object that names a class (an IngressClass, a GatewayClass, or a
# load balancer class) to the instance whose controller serves it.
#
# Such a controller puts a finalizer on the object and cleans up outside the
# cluster when the object goes. If the controller goes first, the object
# cannot be deleted and its load balancer stays. So the object depends on the
# class wherever its name comes from: a reference to the provider's `out`
# carries the dependency itself, and `link` gives it to a name written as
# plain text.
{ lib }:

let
  inherit (import ./error.nix { inherit lib; }) fail;
  markers = import ./markers.nix { inherit lib; };

  # Per kind of class, the object that names one and the `spec` field.
  references = {
    IngressClass = {
      kind = "Ingress";
      field = "ingressClassName";
    };
    GatewayClass = {
      kind = "Gateway";
      field = "gatewayClassName";
    };
    LoadBalancerClass = {
      kind = "Service";
      field = "loadBalancerClass";
    };
  };
  kinds = builtins.attrNames references;
in
{
  # Index the classes of a cluster: kind of class to class name to the
  # published name, whose string context is the dependency. `providers` lists
  # `{ label; classes; out; }` for each instance, with `classes` from its
  # `meta.classes`. `out` is read only for instances that declare a kind.
  index =
    providers:
    let
      checked = map (
        p:
        let
          unknown = lib.subtractLists kinds p.classes;
        in
        if unknown == [ ] then
          p
        else
          fail {
            instance = p.label;
            message = "`meta.classes` lists unknown kinds of class: ${lib.concatStringsSep ", " unknown}.";
            fix = "Use only ${lib.concatStringsSep ", " kinds}.";
          }
      ) providers;
      namesOf =
        kind: p:
        p.out.classNames.${kind} or (fail {
          instance = p.label;
          message = "`meta.classes` lists ${kind}, but the package does not set `out.classNames.${kind}`.";
          fix = "Set `out.classNames.${kind}` to the list of class names the package serves, taken from the `out` of the resources that a consumer must wait for.";
        });
    in
    lib.genAttrs kinds (
      kind:
      builtins.listToAttrs (
        lib.concatMap (
          p:
          map (name: {
            name = builtins.unsafeDiscardStringContext name;
            value = name;
          }) (namesOf kind p)
        ) (builtins.filter (p: builtins.elem kind p.classes) checked)
      )
    );

  # Return the arguments of a resource builder with the dependency added to
  # the class name in `spec`. The manifest stays the same. A name with string
  # context comes from a reference and has its dependency. Looking it up would
  # also recurse for a provider that names its own class in a resource its
  # `out` reads.
  link =
    classIndex: args:
    let
      wanted = lib.filterAttrs (_: r: r.kind == (args.kind or null)) references;
      classKind = builtins.head (builtins.attrNames wanted);
      inherit (wanted.${classKind}) field;
      spec = args.spec or (args.extra.spec or { });
      name = spec.${field} or null;
      published = classIndex.${classKind}.${name} or null;
      # The marker of `kix.providedLoadBalancerClass` also exempts a Service
      # from checks, which only a reference to the provider may do.
      dependency = lib.filterAttrs (path: _: !(markers.isLoadBalancerClassPath path)) (
        builtins.getContext published
      );
      linked = spec // {
        ${field} = builtins.appendContext name dependency;
      };
    in
    if wanted == { } || !(builtins.isString name) || builtins.hasContext name || published == null then
      args
    else if args ? spec then
      args // { spec = linked; }
    else
      args
      // {
        extra = args.extra // {
          spec = linked;
        };
      };
}
