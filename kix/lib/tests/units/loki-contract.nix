# Tests for the Loki contract (kix/contracts/stable/loki.nix): the fields a
# consumer requires and the shapes it checks, what a provider must publish,
# and the `out` the loki package publishes. The consumers are tested in
# units/log-agents.nix (loki-logs) and units/monitoring-stack.nix
# (grafana).

{
  lib,
  kixlib,
  mkCluster,
  storageClassImport,
  ...
}:

let
  contract = kixlib.contracts.loki;
  scope.fail = kixlib.fail;
  passes = out: contract.problems out == [ ];
  checks = out: (builtins.tryEval (builtins.deepSeq (contract.check scope out) true)).success;

  full = {
    serviceUrl = "http://loki.logs.svc.cluster.local:3100";
    pushUrl = "http://loki.logs.svc.cluster.local:3100";
    version = "3.7.11";
    tenants = {
      enabled = true;
      multiTenantQueries = false;
    };
  };
in
{
  # A consumer needs only serviceUrl, so an import that sets only it
  # passes. The optional fields are checked when present.
  loki-contract-consumer-fields =
    (
      passes { serviceUrl = "http://loki.example.net:3100"; }
      && passes { serviceUrl = "https://loki.example.net"; }
      && passes full
      && passes (full // { version = null; })
      && passes (full // { tenants.enabled = false; })
      && !passes { }
      && !passes { serviceUrl = ""; }
      && !passes { serviceUrl = 3100; }
      && !passes (full // { pushUrl = "loki:3100"; })
      && !passes (full // { version = 3; })
      && !passes (full // { tenants = true; })
      && !passes (full // { tenants = { }; })
      && !passes (full // { tenants.enabled = "yes"; })
      && !passes (
        full
        // {
          tenants = full.tenants // {
            multiTenantQueries = 1;
          };
        }
      )
      && !passes (
        full
        // {
          tenants = full.tenants // {
            other = true;
          };
        }
      )
    )
    || throw "loki contract consumer fields: ${builtins.toJSON (contract.problems { })}";

  # A provider publishes every field; a missing optional one fails its
  # check.
  loki-contract-provider-fields =
    checks full
    && !checks (removeAttrs full [ "pushUrl" ])
    && !checks (removeAttrs full [ "tenants" ])
    && !checks (removeAttrs full [ "version" ]);

  # The loki package publishes every field, which its check requires, and
  # `tenantsEnabled` reads it; an import that leaves `tenants` out gives
  # null.
  loki-contract-loki-out =
    let
      cluster = mkCluster [
        {
          instances.logs = {
            storage = {
              package = import ../../../packages/stable/persistent-volume-claim;
              config = {
                size = "1Gi";
                storageClassName = "standard";
              };
            };
            standard-class = storageClassImport "standard";
            loki.package = import ../../../packages/experimental/loki;
          };
        }
      ];
      dep = cluster.instances.logs.loki;
    in
    (
      passes dep.out
      && contract.helpers.tenantsEnabled dep == false
      && contract.helpers.tenantsEnabled { out.serviceUrl = "http://loki:3100"; } == null
      && contract.helpers.tenantsEnabled null == null
      && builtins.all (f: dep.out ? ${f}) (builtins.attrNames contract.fields)
    )
    || throw "loki contract loki out: ${builtins.toJSON (builtins.attrNames dep.out)}";
}
