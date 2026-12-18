# Define the OpenID Connect client contract for `oidc` dependencies
# (`kix.contracts.oidc`), the helper consumers call on it, and the `oidc`
# option set a consumer adds to its options.
#
# An `oidc` instance is one application's client at an identity provider:
# the issuer, the endpoints, and the client id and secret. Two kinds of
# instance answer it:
# - an `oidc-client` instance, which pairs a provider that serves several
#   realms (`kix.contracts.experimental.oidcProvider`, such as keycloak) with a realm and
#   the client's secret;
# - a `kix.mkImport` in the application's namespace whose out sets
#   `issuerUrl` and `credentials = ref.<namespace>.<secret>`.
# Single sign-on is on when the application has an `oidc` dependency.
{
  lib,
  mkContract,
  credentialsField,
  ...
}:
let
  inherit (import ../../lib/core/error.nix { inherit lib; }) failOf;

  isUrl = v: builtins.isString v && builtins.match "https?://[^/]+(/.*)?" v != null;

  endpointKeys = [
    "authorizationUrl"
    "tokenUrl"
    "userinfoUrl"
  ];

  fields = {
    # Expected `iss` claim in ID tokens and base URL for
    # `/.well-known/openid-configuration` discovery.
    issuerUrl = {
      required = true;
      shape = "the issuer URL (scheme://host/path)";
      test = isUrl;
    };
    # Explicit OAuth endpoints for applications that do not use OIDC
    # discovery. Browsers open `authorizationUrl`, so it must be public. The
    # application dials `tokenUrl` and `userinfoUrl`.
    endpoints = {
      required = false;
      shape = "{ ${lib.concatStringsSep "; " endpointKeys}; }, each a URL";
      test = e: builtins.isAttrs e && lib.all (k: isUrl (e.${k} or null)) endpointKeys;
    };
    credentials = credentialsField {
      keys = [
        "clientId"
        "clientSecret"
      ];
    };
  };

  contract = mkContract {
    name = "OIDC client";
    alias = "oidc";
    remedyNoun = "OIDC client";
    inherit fields;

    helpers = {
      inherit endpointKeys;

      # Validate the dependency `oidc`, which the package takes as
      # `deps.<arg>`, and return `{ issuerUrl; endpoints; credentials; }`, or
      # null when none is wired. `endpoints` throws when read on a client
      # that publishes none. Errors name the dependency `arg`.
      client =
        {
          scope ? null,
          oidc,
          arg ? "oidc",
          options ? null,
        }:
        let
          scopeFail = failOf "contracts.oidc.helpers.client" scope;
        in
        builtins.seq scopeFail (
          if options != null then
            removedOptionsArgError scopeFail
          else if oidc == null then
            null
          else
            let
              out = (contract.requireAs arg scope oidc).out;
            in
            {
              inherit (out) issuerUrl credentials;
              endpoints =
                out.endpoints or (scopeFail {
                  dependency = arg;
                  message = "The `${arg}` dependency does not set `out.endpoints`, which this package needs because it does not use OIDC discovery.";
                  fix = "In a `kix.mkImport` provider, set `out.endpoints = { authorizationUrl = \"...\"; tokenUrl = \"...\"; userinfoUrl = \"...\"; };`. For Keycloak, wire a `packages.experimental.oidc-client` instance, which sets `out.endpoints` automatically.";
                });
            }
        );
    };

    # Build the `oidc` option set for a consumer package. Pass `autoLogin =
    # null` when the application has no setting to bypass its login page.
    options =
      {
        scopes,
        autoLogin ? null,
      }:
      {
        scopes = lib.mkOption {
          type =
            lib.types.addCheck (lib.types.listOf (lib.types.strMatching "[^[:space:],]+")) (
              builtins.elem "openid"
            )
            // {
              description = "list of scopes without spaces or commas that includes \"openid\"";
            };
          default = scopes;
          description = "OAuth scopes the application requests. OpenID Connect needs `openid`, so a list without it is refused.";
        };
      }
      // lib.optionalAttrs (autoLogin != null) {
        autoLogin = lib.mkOption {
          type = lib.types.bool;
          default = false;
          description = "Send users straight to the provider instead of showing the application's login page (${autoLogin}).";
        };
      };
  };

  # Refuse the `options` argument, which the helper no longer reads.
  removedOptionsArgError =
    scopeFail:
    scopeFail {
      id = "K6136";
      message = "`kix.contracts.oidc.helpers.client` no longer takes an `options` argument, so Kix stopped the build. Single sign-on is enabled whenever the dependency is wired, so the helper does not read package options.";
      fix = "Remove `options` from the `kix.contracts.oidc.helpers.client` call in this package.";
    };
in
contract
