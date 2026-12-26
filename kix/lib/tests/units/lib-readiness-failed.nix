# Tests for the `failed` list of a readiness declaration: the shapes
# `validateReadiness` accepts and refuses, and the `kix.run/readiness`
# annotation that custom resources built through the typed chain carry.

{
  lib,
  k8s,
  kixKeys,
  mkCluster,
  manifests,
  byName,
  evalFails,
  ...
}:

let
  validate =
    k8s.validateReadiness (import ../../core/error.nix { inherit lib; }).fail "test"
      "example.com/Widget";

  validForm.condition = {
    type = "Valid";
    status = "True";
  };

  policyForm.everyCondition = {
    path = "/status/ancestors";
    type = "Accepted";
    status = "True";
  };

  # A package that references a Widget CRD with the given readiness and
  # builds one Widget.
  widgetPackage = readiness: {
    meta.version = "test";
    build =
      { self, scope, ... }:
      {
        widgetCrd = scope.mkCRDRef {
          controller = null;
          holdsData = false;
          group = "example.com";
          kind = "Widget";
          plural = "widgets";
          version = "v1";
          inherit readiness;
        };
        widget = scope.mkCR self.widgetCrd { name = "w"; };
        root = self.widget;
      };
  };

  build =
    readiness:
    mkCluster [
      {
        namespaces.app = { };
        instances.app.widgets.package = widgetPackage readiness;
      }
    ];

  annotationOf =
    readiness:
    ((byName "w" (manifests (build readiness))).metadata.annotations or { }).${kixKeys.readiness}
      or null;

  refused = readiness: evalFails (build readiness);
in
{
  # Each accepted shape normalizes to the keys the deploy compares: a null
  # reason is dropped, and an empty list leaves the declaration as it was.
  lib-readiness-failed-accepted-shapes =
    let
      conditionList = validate (
        validForm
        // {
          failed = [
            {
              condition = {
                type = "Valid";
                status = "False";
              };
            }
            {
              condition = {
                type = "Accepted";
                status = "False";
                reason = "Invalid";
              };
            }
            {
              condition = {
                type = "Accepted";
                status = "False";
                reason = null;
              };
            }
          ];
        }
      );
      pathList = validate {
        path = "/status/phase";
        equals = "Completed";
        failed = [
          {
            path = "/status/phase";
            equals = "Failed";
          }
        ];
      };
      pathExtras = validate {
        path = "/status/phase";
        equals = "Completed";
        failed = [
          {
            path = "/status/phase";
            equals = "FailedValidation";
            rejected = true;
            message = "/status/validationErrors";
          }
          {
            path = "/status/phase";
            equals = "Failed";
            rejected = false;
            hint = "Create it again.";
            message = [
              "/status/failureReason"
              "/status/message"
            ];
          }
        ];
      };
      notEqualsList = validate {
        path = "/status/updateStatus";
        notEquals = "failed";
        failed = [
          {
            path = "/status/updateStatus";
            equals = "failed";
          }
        ];
      };
      present = {
        path = "/status/loadBalancer/ingress";
        present = true;
      };
      empty = validate (validForm // { failed = [ ]; });
      expectedConditionList = validForm // {
        failed = [
          {
            condition = {
              type = "Valid";
              status = "False";
            };
          }
          {
            condition = {
              type = "Accepted";
              status = "False";
              reason = "Invalid";
            };
          }
          {
            condition = {
              type = "Accepted";
              status = "False";
            };
          }
        ];
      };
    in
    (
      conditionList == expectedConditionList
      &&
        pathList.failed == [
          {
            path = "/status/phase";
            equals = "Failed";
          }
        ]
      &&
        notEqualsList.failed == [
          {
            path = "/status/updateStatus";
            equals = "failed";
          }
        ]
      &&
        pathExtras.failed == [
          {
            path = "/status/phase";
            equals = "FailedValidation";
            rejected = true;
            message = [ "/status/validationErrors" ];
          }
          {
            path = "/status/phase";
            equals = "Failed";
            hint = "Create it again.";
            message = [
              "/status/failureReason"
              "/status/message"
            ];
          }
        ]
      && empty == validForm
      && validate present == present
      && validate null == null
      && validate validForm == validForm
    )
    || throw "unexpected normalization: ${
      builtins.toJSON {
        inherit
          conditionList
          pathList
          notEqualsList
          empty
          ;
      }
    }";

  # A `failed` list that is not a list, or holds an entry of another shape,
  # fails the build of the package that declares it.
  lib-readiness-failed-refused-shapes =
    let
      bad = [
        # Not a list.
        {
          condition = {
            type = "Valid";
            status = "False";
          };
        }
        # A condition without a status.
        [ { condition.type = "Valid"; } ]
        # A reason that is not a string.
        [
          {
            condition = {
              type = "Valid";
              status = "False";
              reason = 1;
            };
          }
        ]
        # An unknown key on the entry.
        [
          {
            condition = {
              type = "Valid";
              status = "False";
            };
            message = "x";
          }
        ]
        # notEquals is a ready rule, not a failure state.
        [
          {
            path = "/status/phase";
            notEquals = "Failed";
          }
        ]
        # A path that is not a JSON pointer.
        [
          {
            path = "status.phase";
            equals = "Failed";
          }
        ]
        # A string where an entry is expected.
        [ "Failed" ]
        # A message that is not a JSON pointer.
        [
          {
            path = "/status/phase";
            equals = "Failed";
            message = "status.failureReason";
          }
        ]
        # A rejected flag that is not a boolean.
        [
          {
            path = "/status/phase";
            equals = "Failed";
            rejected = "yes";
          }
        ]
        # A hint that is not a string.
        [
          {
            path = "/status/phase";
            equals = "Failed";
            hint = [ "Create it again." ];
          }
        ]
        # An empty message list.
        [
          {
            path = "/status/phase";
            equals = "Failed";
            message = [ ];
          }
        ]
      ];
      results = map (failed: refused (validForm // { inherit failed; })) bad;
    in
    (builtins.all lib.id results && !(refused validForm))
    || throw "readiness.failed shapes refused: ${builtins.toJSON results} (expected every entry true)";

  # A status with a list of entries that each have conditions: the ready rule
  # asks for the condition in every entry, and a failed state for any entry.
  lib-readiness-listed-condition-annotation =
    let
      written = annotationOf (
        policyForm
        // {
          failed = [
            {
              anyCondition = policyForm.everyCondition // {
                status = "False";
                reason = null;
              };
              hint = null;
            }
            {
              anyCondition = policyForm.everyCondition // {
                status = "Unknown";
              };
              hint = "Delete the other policy.";
            }
          ];
        }
      );
    in
    written
    == ''{"everyCondition":{"path":"/status/ancestors","status":"True","type":"Accepted"},"failed":[{"anyCondition":{"path":"/status/ancestors","status":"False","type":"Accepted"}},{"anyCondition":{"path":"/status/ancestors","status":"Unknown","type":"Accepted"},"hint":"Delete the other policy."}]}''
    || throw "unexpected annotation: ${toString written}";

  lib-readiness-listed-condition-refused-shapes =
    let
      inherit (policyForm) everyCondition;
      badRules = [
        # No list, a list that is not a JSON pointer, and no status.
        { everyCondition = removeAttrs everyCondition [ "path" ]; }
        {
          everyCondition = everyCondition // {
            path = "status.ancestors";
          };
        }
        { everyCondition = removeAttrs everyCondition [ "status" ]; }
        # A reason says why a state failed, and a ready rule takes none.
        {
          everyCondition = everyCondition // {
            reason = "Accepted";
          };
        }
        # Two ready rules.
        (policyForm // validForm)
        # `anyCondition` would be ready while another entry is refused.
        { anyCondition = everyCondition; }
      ];
      badFailed = [
        { inherit everyCondition; }
        { anyCondition = removeAttrs everyCondition [ "path" ]; }
        {
          anyCondition = everyCondition // {
            message = "x";
          };
        }
        # A hint that is not a string, and one inside the condition.
        {
          anyCondition = everyCondition;
          hint = [ "Delete the other policy." ];
        }
        {
          anyCondition = everyCondition // {
            hint = "Delete the other policy.";
          };
        }
      ];
      results = map refused badRules ++ map (e: refused (policyForm // { failed = [ e ]; })) badFailed;
    in
    (builtins.all lib.id results && !(refused policyForm))
    || throw "listed condition shapes refused: ${builtins.toJSON results} (expected every entry true)";

  # `dependentsWaitFor` takes one value, and only beside a ready rule.
  lib-readiness-dependents-wait-for =
    let
      written = annotationOf (policyForm // { dependentsWaitFor = "existence"; });
      results = map refused [
        (policyForm // { dependentsWaitFor = "readiness"; })
        (policyForm // { dependentsWaitFor = true; })
        { dependentsWaitFor = "existence"; }
      ];
    in
    (
      builtins.all lib.id results
      &&
        written
        == ''{"dependentsWaitFor":"existence","everyCondition":{"path":"/status/ancestors","status":"True","type":"Accepted"}}''
    )
    || throw "refused ${builtins.toJSON results} (expected every entry true), annotation ${toString written}";

  # A `failed` key beside a ready rule of a shape Kix does not know fails
  # like any other malformed declaration.
  lib-readiness-failed-needs-a-ready-rule =
    refused {
      failed = [
        {
          condition = {
            type = "Valid";
            status = "False";
          };
        }
      ];
    }
    || throw "a declaration with only `failed` was accepted";

  # `present` takes only true: a rule that waits for a field to be absent
  # would hold before the controller has seen the object.
  lib-readiness-present-takes-only-true =
    let
      rule = present: {
        path = "/status/address";
        inherit present;
      };
    in
    (refused (rule false) && refused (rule "true") && !(refused (rule true)))
    || throw "readiness.present accepts values other than true, or refuses true";

  # The annotation on a custom resource carries the ready rule and the
  # `failed` list, and stays unchanged without one.
  lib-readiness-failed-annotation =
    let
      withFailed = annotationOf (
        validForm
        // {
          failed = [
            {
              condition = {
                type = "Valid";
                status = "False";
                reason = null;
              };
            }
          ];
        }
      );
      without = annotationOf validForm;
    in
    (
      withFailed
      == ''{"condition":{"status":"True","type":"Valid"},"failed":[{"condition":{"status":"False","type":"Valid"}}]}''
      && without == ''{"condition":{"status":"True","type":"Valid"}}''
    )
    || throw "unexpected annotations: with failed ${toString withFailed}, without ${toString without}";
}
