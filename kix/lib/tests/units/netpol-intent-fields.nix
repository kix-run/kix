# Tests for the check on the fields of network intents
# (`plugins/netpol/interface.nix`). An enforcer ignores a field it does not
# know, so a misspelled `ports` would open every port. Each refusal is paired
# with a passing case.

{
  lib,
  mkCluster,
  netpolOn,
  mkCmPackage,
  evalFails,
  ...
}:

let
  helpers = import ../caught.nix { inherit lib; };

  # The interface loaded so that a refusal returns `{ thrown = <text>; }`.
  interface = helpers.loadCaughtFull ../../plugins/netpol/interface.nix { inherit lib; };

  # Return the error records for these intents of instance `app/web`, or [ ]
  # when the enforcer receives them unchanged.
  errorsOf =
    intents:
    let
      enforcer = interface.checkingIntents "app/web" {
        netpol.translateIntentRules = args: args.intents;
      };
      result = enforcer.netpol.translateIntentRules { inherit intents; };
    in
    if result ? thrown then
      helpers.records result.thrown
    else if result == intents then
      [ ]
    else
      throw "the check changed the intents: ${builtins.toJSON result}";

  egress = rule: { mail.egress = [ rule ]; };
  ingress = rule: { mail.ingress = [ rule ]; };
  smtp = [
    {
      port = 587;
      protocol = "TCP";
    }
  ];

  # Whether `intents` give one error with id K2388 that holds `text`.
  refuses =
    text: intents:
    let
      errors = errorsOf intents;
    in
    builtins.length errors == 1
    && (builtins.head errors).id == "K2388"
    && (builtins.head errors).instance == "app/web"
    && lib.hasInfix text (builtins.head errors).message;

  failing = cases: builtins.attrNames (lib.filterAttrs (_: ok: !ok) cases);
  allPass = cases: failing cases == [ ] || throw "wrong: ${builtins.toJSON (failing cases)}";
in
{
  netpol-intent-fields-refuses-unknown = allPass {
    rule = refuses "Network intent `mail`: egress rule 1 sets `port`" (egress {
      to = "world";
      port = smtp;
    });
    ingressRule = refuses "ingress rule 1 sets `prots`" (ingress {
      from = "all-pods";
      prots = smtp;
    });
    intent = refuses "Network intent `mail` sets `egres`" { mail.egres = [ { to = "world"; } ]; };
    peer = refuses "sets `too`" (egress {
      too = "world";
    });
    otherDirection = refuses "sets `from`" (egress {
      to = "world";
      from = "world";
    });
    portField = refuses "egress rule 1, port 1 sets `protocoll`" (egress {
      to = "world";
      ports = [
        {
          port = 53;
          protocoll = "UDP";
        }
      ];
    });
  };

  # A host is a DNS name, with a wildcard only as its first label.
  netpol-intent-fields-hosts =
    let
      message =
        hosts:
        lib.concatMapStringsSep "\n" (e: e.message) (
          errorsOf (egress {
            to = "hosts";
            inherit hosts;
          })
        );
      refusesHost = host: lib.hasInfix "lists ${builtins.toJSON [ host ]} in `hosts`" (message [ host ]);
    in
    allPass {
      names =
        message [
          "api.example.com"
          "*.example.com"
          "_srv.Example.com"
        ] == "";
      none = lib.hasInfix "names no host" (message [ ]);
      unset =
        builtins.length (
          errorsOf (egress {
            to = "hosts";
          })
        ) == 1;
      url = refusesHost "https://api.example.com";
      port = refusesHost "api.example.com:443";
      address = refusesHost "203.0.113.4";
      everything = refusesHost "*";
      innerWildcard = refusesHost "api.*.example.com";
    };

  # A rule to `pods` may name their namespace and labels. A selector written as
  # Kubernetes writes it, or an empty one, is refused.
  netpol-intent-fields-pods =
    let
      message =
        rule: lib.concatMapStringsSep "\n" (e: e.message) (errorsOf (egress ({ to = "pods"; } // rule)));
      labels."app.kubernetes.io/name" = "shop";
    in
    allPass {
      every = message { } == "";
      namespace = message { namespace = "shop"; } == "";
      labels = message { podSelector = labels; } == "";
      both =
        message {
          namespace = "shop";
          podSelector = labels;
        } == "";
      matchLabels = lib.hasInfix "sets `podSelector`" (message {
        podSelector.matchLabels = labels;
      });
      noLabels = lib.hasInfix "sets `podSelector`" (message {
        podSelector = { };
      });
      noNamespace = lib.hasInfix "sets `namespace` to null" (message {
        namespace = null;
      });
      twoNamespaces = lib.hasInfix "sets `namespace`" (message {
        namespace = [
          "shop"
          "web"
        ];
      });
    };

  # `entities` narrows only `world`, `hosts` only `hosts`, `cidr` only
  # `node-local`, and `namespace` and `podSelector` only `pods`.
  netpol-intent-fields-refuses-ignored = allPass {
    entities = refuses "sets `entities`" (egress {
      to = "all-pods";
      entities = [ "host" ];
    });
    cidr = refuses "sets `cidr`" (egress {
      to = "world";
      cidr = "203.0.113.4/32";
    });
    hosts = refuses "sets `hosts`" (egress {
      to = "world";
      hosts = [ "api.example.com" ];
    });
    namespace = refuses "sets `namespace`" (egress {
      to = "all-pods";
      namespace = "shop";
    });
    podSelector = refuses "sets `podSelector`" (ingress {
      from = "all-pods";
      podSelector.app = "shop";
    });
    ingressCidr = refuses "sets `cidr`" (ingress {
      from = "world";
      cidr = "203.0.113.4/32";
    });
  };

  # An enforcer leaves out an entry without a port, which would leave a rule
  # that allows every port.
  netpol-intent-fields-refuses-port-without-number = allPass {
    missing = refuses "egress rule 1, port 1 sets no `port`" (egress {
      to = "world";
      ports = [ { protocol = "TCP"; } ];
    });
    null = refuses "port 2 sets no `port`" (egress {
      to = "world";
      ports = smtp ++ [ { port = null; } ];
    });
  };

  netpol-intent-fields-reports-all =
    let
      errors = errorsOf (
        egress {
          to = "world";
          prots = smtp;
          entities = [ "health" ];
        }
        // {
          other.ingres = [ ];
        }
      );
    in
    map (e: e.id) errors == [
      "K2388"
      "K2060"
      "K2388"
    ]
    || throw "errors: ${builtins.toJSON errors}";

  netpol-intent-fields-accepts = allPass {
    all =
      errorsOf {
        a.egress = [
          { to = "dns"; }
          {
            to = "world";
            entities = [ "host" ];
            ports = smtp;
          }
          {
            to = "node-local";
            cidr = "169.254.169.254/32";
          }
          {
            to = "pods";
            ports = [
              {
                port = 6800;
                endPort = 7300;
              }
              # A port of a Service.
              {
                name = "web";
                port = 80;
                targetPort = 8080;
                nodePort = 30080;
                appProtocol = "http";
              }
            ];
          }
        ];
        a.ingress = [
          {
            from = "world";
            entities = [ "cluster" ];
          }
        ];
        b = { };
      } == [ ];
  };

  # A platform intent has more fields, and its errors name its option.
  netpol-intent-fields-platform-intent =
    let
      intent = {
        namespace = "kube-system";
        scope = "namespaced";
        podSelector.app = "agent";
        egress = [ { to = "dns"; } ];
      };
      bad = interface.checkPlatformIntent "agent" (intent // { targetNamspace = "x"; });
      error = builtins.head (helpers.records bad.thrown);
    in
    (
      interface.checkPlatformIntent "agent" intent == intent
      && error.id == "K2388"
      && error.clusterOption == "networkPolicy.platformIntents.agent"
      && lib.hasInfix "`targetNamspace`" error.message
    )
    || throw "platform intent: ${builtins.toJSON error}";

  # The check runs on the platform intents of a cluster.
  netpol-intent-fields-in-cluster =
    let
      cluster =
        intent:
        mkCluster [
          netpolOn
          {
            networkPolicy.platformIntents.agent = {
              namespace = "app";
            }
            // intent;
          }
          {
            instances.app.cm.package = mkCmPackage { name = "cm"; };
          }
        ];
    in
    allPass {
      good =
        !(evalFails (cluster {
          egress = [ { to = "dns"; } ];
        }));
      bad = evalFails (cluster {
        egress = [ { too = "dns"; } ];
      });
    };
}
