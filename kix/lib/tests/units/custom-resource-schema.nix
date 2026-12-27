# Tests for the check of custom resources against the schema of their CRD
# (check 29, eval/validate-schema.nix).

{
  lib,
  mkCluster,
  baseInstances,
  evalFails,
  eval,
  ...
}:

let
  validate = import ../../eval/validate.nix { inherit lib; };

  crd = schema: {
    apiVersion = "apiextensions.k8s.io/v1";
    kind = "CustomResourceDefinition";
    metadata.name = "gadgets.example.com";
    spec = {
      group = "example.com";
      scope = "Namespaced";
      names.kind = "Gadget";
      versions = [
        {
          name = "v1";
          served = true;
          storage = true;
          schema.openAPIV3Schema = schema;
        }
      ];
    };
  };

  # The schema of a Gadget whose `spec` has `properties`.
  withSpec = properties: {
    type = "object";
    properties = {
      apiVersion.type = "string";
      kind.type = "string";
      metadata.type = "object";
      spec = {
        type = "object";
        inherit properties;
      };
    };
  };

  gadgetSchema = withSpec {
    replicas.type = "integer";
    ratio.type = "number";
    paused.type = "boolean";
    mode = {
      type = "string";
      enum = [
        "Fast"
        "Slow"
      ];
    };
    port.x-kubernetes-int-or-string = true;
    labels = {
      type = "object";
      additionalProperties.type = "string";
    };
    free = {
      type = "object";
      x-kubernetes-preserve-unknown-fields = true;
      properties.size.type = "integer";
    };
    template = {
      type = "object";
      x-kubernetes-embedded-resource = true;
      properties.spec = {
        type = "object";
        properties.image.type = "string";
      };
    };
    parts = {
      type = "array";
      items = {
        type = "object";
        required = [ "name" ];
        properties.name.type = "string";
      };
    };
  };

  # Return the failures of the check, as text, for a Gadget with `spec` and
  # the CRD with `schema`.
  failuresWith =
    schema: extra: spec:
    let
      manifests = [
        (crd schema)
        (
          {
            apiVersion = "example.com/v1";
            kind = "Gadget";
            metadata = {
              name = "g";
              namespace = "a";
            };
            inherit spec;
          }
          // extra
        )
      ];
    in
    map validate.failureText (
      builtins.filter (f: f.rule == "validation.customResourceMatchesSchema") (
        validate.crossResourceFailures {
          inherit manifests;
          identityHashes = map (_: null) manifests;
          owners = [
            null
            "a/gadget"
          ];
        }
      )
    );
  failures = failuresWith gadgetSchema { };

  expect =
    expected: actual:
    actual == expected || throw "expected ${builtins.toJSON expected}, got ${builtins.toJSON actual}";

  # A cluster with a package that builds the CRD and one Gadget with `spec`.
  clusterWith =
    spec:
    mkCluster [
      baseInstances
      {
        instances.infra.gadget.package = {
          meta.version = "test";
          build =
            { self, scope, ... }:
            {
              gadgetCrd = scope.mkCRD {
                controller = null;
                holdsData = false;
                spec = {
                  group = "example.com";
                  scope = "Namespaced";
                  names = {
                    kind = "Gadget";
                    listKind = "GadgetList";
                    plural = "gadgets";
                    singular = "gadget";
                  };
                  inherit ((crd gadgetSchema).spec) versions;
                };
              };
              gadget = scope.mkCR self.gadgetCrd {
                name = "g";
                inherit spec;
              };
              root = self.gadget;
            };
        };
      }
    ];

  failure = problem: fix: ''
    [K4947] In Gadget a/g (instance a/gadget), ${problem} (gadgets.example.com, version v1).
    Fix: ${fix}'';
in
{
  custom-resource-schema-accepts = expect [ ] (failures {
    replicas = 2;
    ratio = 1;
    paused = false;
    mode = "Fast";
    port = "http";
    labels.anything = "x";
    free = {
      size = 1;
      other.deep = true;
    };
    template = {
      apiVersion = "v1";
      kind = "Pod";
      metadata.name = "p";
      spec.image = "i";
    };
    parts = [ { name = "one"; } ];
  });

  # Kix drops a null before it sends the object.
  custom-resource-schema-null-is-unset = expect [ ] (failures {
    replicas = null;
    unknown = null;
    parts = [ { name = null; } ];
  });

  custom-resource-schema-unknown-field =
    expect
      [
        (failure "the CRD has no field spec.replcas" "Did you mean spec.replicas? Correct the name, or remove spec.replcas.")
        (failure "the CRD has no field spec.somethingElse" "Remove spec.somethingElse, or correct its name.")
      ]
      (failures {
        replcas = 2;
        somethingElse = 1;
      });

  custom-resource-schema-unknown-field-in-list =
    expect
      [
        (failure "the CRD has no field spec.parts[1].nmae" "Did you mean spec.parts[1].name? Correct the name, or remove spec.parts[1].nmae.")
      ]
      (failures {
        parts = [
          { name = "one"; }
          { nmae = "two"; }
        ];
      });

  custom-resource-schema-unknown-top-level-field = expect [
    (failure "the CRD has no field sepc" "Did you mean spec? Correct the name, or remove sepc.")
  ] (failuresWith gadgetSchema { sepc = { }; } { });

  custom-resource-schema-wrong-type =
    expect
      [
        (failure "spec.free.size is a string, and the CRD takes an integer" "Set spec.free.size to an integer.")
        (failure "spec.labels.a is a number, and the CRD takes a string" "Set spec.labels.a to a string.")
        (failure "spec.port is a boolean, and the CRD takes an integer or a string" "Set spec.port to an integer or a string.")
        (failure "spec.replicas is a number, and the CRD takes an integer" "Set spec.replicas to an integer.")
      ]
      (failures {
        replicas = 1.5;
        port = true;
        labels.a = 1;
        free.size = "1";
      });

  custom-resource-schema-enum =
    expect
      [
        (failure ''spec.mode is "fast", which the CRD does not allow'' ''Set spec.mode to one of: "Fast", "Slow".'')
      ]
      (failures {
        mode = "fast";
      });

  # A webhook of the operator can fill a required field, so its absence is
  # left to the deploy's dry run.
  custom-resource-schema-required-is-left-out = expect [ ] (failures {
    parts = [ { } ];
  });

  # The check reads the schema of the version the object names.
  custom-resource-schema-other-version = expect [ ] (
    failuresWith gadgetSchema { apiVersion = "example.com/v2"; } { unknown = 1; }
  );

  custom-resource-schema-fails-the-build =
    !(evalFails (clusterWith {
      replicas = 2;
    }))
    && evalFails (clusterWith {
      replcas = 2;
    });

  # A reference to a CRD the build does not deploy checks the custom
  # resources too, once it carries the CRD.
  custom-resource-schema-of-a-reference =
    let
      reference = {
        group = "example.com";
        kind = "Gadget";
        plural = "gadgets";
        version = "v1";
        holdsData = false;
      };
      # A cluster with one Gadget with a misspelt field, and the reference
      # with `args` from `scope.mkCRDRef`.
      viaRef =
        args:
        mkCluster [
          baseInstances
          {
            instances.infra.gadget.package = {
              meta.version = "test";
              build =
                { self, scope, ... }:
                {
                  gadgetCrd = scope.mkCRDRef (reference // { controller = null; } // args);
                  gadget = scope.mkCR self.gadgetCrd {
                    name = "g";
                    spec.replcas = 2;
                  };
                  root = self.gadget;
                };
            };
          }
        ];
      # The same with the reference from `kix.mkImport`.
      viaImport =
        args:
        mkCluster [
          baseInstances
          {
            instances.infra = {
              gadgets.package = eval.mkImport { crds = [ (reference // args) ]; };
              gadget.package = {
                meta.version = "test";
                build =
                  {
                    self,
                    scope,
                    gadgets,
                    ...
                  }:
                  {
                    gadget = scope.mkCR gadgets.out.crds.Gadget {
                      name = "g";
                      spec.replcas = 2;
                    };
                    root = self.gadget;
                  };
              };
            };
          }
        ];
      definition = crd gadgetSchema;
      renamed = definition // {
        spec = definition.spec // {
          names.kind = "Widget";
        };
      };
    in
    !(evalFails (viaRef { }))
    && !(evalFails (viaImport { }))
    && evalFails (viaRef {
      inherit definition;
    })
    && evalFails (viaImport {
      inherit definition;
    })
    # The definition must be the one of the kind and version referenced.
    && !(evalFails (viaRef {
      definition = crd { type = "object"; };
    }))
    && evalFails (viaRef {
      definition = renamed;
    })
    && evalFails (viaRef {
      definition = crd { type = "object"; };
      version = "v2";
    });
}
