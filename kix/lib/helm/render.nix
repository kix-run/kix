# Fetch and render Helm charts under the two routes `helmRoute` names (see
# `../helm.nix`). Both routes build the Helm command line from the same
# spec, and a chart fetch has the same store path under both.
#
# The CLI reads the same specs (`cli/kix-core/src/eval/helm.rs`). Bump
# `specVersion` here and `SPEC_VERSION` there together when a spec field or
# the meaning of the render's JSON changes, and change `helmTemplateArgs`
# together with the CLI's `render`.

{
  lib,
  # The nixpkgs package set. Only the "nix" route uses it.
  pkgs ? null,
  # "placeholder" or "nix".
  helmRoute ? "placeholder",
}:

let
  inherit (import ../core/error.nix { inherit lib; }) fail;

  helmVersions = lib.importJSON ../helm-versions.json;

  # The exact Helm release Kix runs for each major version it ships. The kix
  # binary of the same release ships these, and refuses a spec that names a
  # release it does not ship.
  helmReleases = lib.mapAttrs (_: release: release.version) helmVersions;

  helmMajors = lib.sort (a: b: lib.toInt a < lib.toInt b) (builtins.attrNames helmReleases);

  newestHelmMajor = lib.last helmMajors;

  # Return the exact Helm release Kix renders with for the major `helmVersion`.
  helmRelease =
    helmVersion:
    helmReleases.${toString helmVersion} or (fail {
      message = "Helm ${toString helmVersion} is not supported.";
      fix = "Set `helmVersion` to ${lib.concatStringsSep " or " helmMajors}.";
    });

  nixPkgs =
    if pkgs == null then
      fail {
        message = "The nix Helm route needs `pkgs`.";
        fix = "Pass the nixpkgs package set as `pkgs` when you import the Kix library with helmRoute = \"nix\".";
      }
    else
      pkgs;

  # The name of Helm's release archive for each Nix system.
  helmPlatforms = {
    x86_64-linux = "linux-amd64";
    aarch64-linux = "linux-arm64";
    x86_64-darwin = "darwin-amd64";
    aarch64-darwin = "darwin-arm64";
  };

  # Return the official Helm build of major `helmVersion` for the system
  # `pkgs` builds for, from the archive and hash helm-versions.json names.
  # The Kix runtime ships the same builds.
  helmPackage =
    helmVersion:
    let
      release = builtins.seq (helmRelease helmVersion) helmVersions.${toString helmVersion};
      system = nixPkgs.stdenv.hostPlatform.system;
      platform =
        helmPlatforms.${system} or (fail {
          message = "Helm is supported on ${lib.concatStringsSep ", " (builtins.attrNames helmPlatforms)}, not ${system}.";
          fix = "Build this project on one of those systems.";
        });
      tarball = nixPkgs.fetchurl {
        url = "https://get.helm.sh/helm-v${release.version}-${platform}.tar.gz";
        sha256 =
          release.sha256.${system}
            or (fail "kix/lib/helm-versions.json has no hash for Helm ${release.version} on ${system}.");
      };
    in
    nixPkgs.runCommand "helm-${release.version}" { } ''
      mkdir -p $out/bin unpacked
      tar -xzf ${tarball} -C unpacked --strip-components=1
      install -m755 unpacked/helm $out/bin/helm
    '';

  # Set up an empty Helm home, so no user setting or repository changes what
  # Helm does. The CLI gives Helm the same environment.
  helmHome = ''
    export HOME="$(mktemp -d)"
    export HELM_CACHE_HOME="$HOME/cache"
    export HELM_CONFIG_HOME="$HOME/config"
    export HELM_DATA_HOME="$HOME/data"
  '';

in

rec {

  inherit newestHelmMajor;

  # Fetch a Helm chart from an OCI or HTTP registry. The result is a
  # fixed-output derivation, so Nix computes its path from `hash` and the
  # name alone, and the path is the same under both routes. Under the
  # placeholder route, `kix` pulls the chart with the newest Helm it ships,
  # checks the hash, and adds the file at that path. Under the nix route, the
  # derivation runs the same `helm pull`.
  fetchHelmChart =
    {
      repo,
      name,
      version,
      hash,
    }:
    let
      spec = fetchSpec { inherit repo name version; };
      fixedOutput = {
        name = "helm-chart-${name}-${version}";
        outputHashAlgo = if lib.hasPrefix "sha256-" hash then "sha256" else "sha512";
        outputHash = hash;
        outputHashMode = "flat";
      };
    in
    if helmRoute == "nix" then
      nixPkgs.runCommand fixedOutput.name
        (
          builtins.removeAttrs fixedOutput [ "name" ]
          // {
            nativeBuildInputs = [
              (helmPackage newestHelmMajor)
              nixPkgs.cacert
            ];
            impureEnvVars = lib.fetchers.proxyImpureEnvVars;
            passthru.helmArgs = helmPullArgs spec;
          }
        )
        ''
          ${helmHome}
          mkdir pull
          helm ${lib.escapeShellArgs (helmPullArgs spec)}
          cp pull/* $out
        ''
    else
      derivation (
        fixedOutput
        // {
          system = "kix-helm";
          builder = "kix";
          allowSubstitutes = false;
          kixHelmFetch = builtins.toJSON spec;
        }
      );

  # Return the spec of a chart fetch. The placeholder route hands it to
  # `kix` as JSON, and the nix route turns it into a `helm pull` command line.
  fetchSpec =
    {
      repo,
      name,
      version,
    }:
    {
      specVersion = 1;
      helm = helmRelease newestHelmMajor;
      inherit repo name version;
    };

  # Return the arguments of the `helm pull` that `spec` describes, as the
  # CLI passes them, writing the chart into the directory `pull`.
  helmPullArgs =
    spec:
    [ "pull" ]
    ++ (
      if lib.hasPrefix "oci://" spec.repo then
        [ "${lib.removeSuffix "/" spec.repo}/${spec.name}" ]
      else
        [
          spec.name
          "--repo"
          spec.repo
        ]
    )
    ++ [
      "--version"
      spec.version
      "--destination"
      "pull"
    ];

  # Render a chart with `helm template`. The output is a JSON array with one
  # element per YAML document Helm prints.
  #
  # The spec names the exact Helm release and a `specVersion`, so a new Helm
  # release or a change to how `kix` converts YAML gives a new output path.
  helmTemplateDerivation =
    args:
    let
      spec = renderSpec args;
    in
    if helmRoute == "nix" then
      nixPkgs.runCommand "helm-render-${spec.releaseName}.json"
        {
          nativeBuildInputs = [
            (helmPackage (args.helmVersion or newestHelmMajor))
            nixPkgs.yq-go
          ];
          inherit (spec) values;
          passAsFile = [ "values" ];
          passthru.helmArgs = helmTemplateArgs spec;
        }
        ''
          set -o pipefail
          ${helmHome}
          mkdir work
          cd work
          cp "$valuesPath" values.json
          helm ${lib.escapeShellArgs (helmTemplateArgs spec)} \
            | yq eval-all -o=json '[.]' > $out
        ''
    else
      derivation {
        name = "helm-render-${spec.releaseName}.json";
        system = "kix-helm";
        builder = "kix";
        allowSubstitutes = false;
        preferLocalBuild = true;
        kixHelmSpec = builtins.toJSON spec;
      };

  # Each `helm template` flag that Kix passes itself, with the argument that
  # sets it. A second copy in `extraFlags` would change the render.
  kixOwnedHelmFlags = {
    "--values" = "values";
    "-f" = "values";
    "--namespace" = "namespace";
    "-n" = "namespace";
    "--include-crds" = "includeCrds";
    "--no-hooks" = "includeHooks";
    "--kube-version" = "kubeVersion";
  };

  # Return `extraFlags`, or fail when it repeats a flag Kix passes itself.
  # `failWith` is the caller's `fail`, which names the instance, and
  # `releaseName` names the chart.
  checkExtraFlags =
    {
      failWith ? fail,
      releaseName,
    }:
    extraFlags:
    let
      # An argument may carry string context, such as a dependency's
      # `out.fqdn`, or be a path. Only the lookup key drops them.
      flagOf =
        arg: builtins.head (lib.splitString "=" (builtins.unsafeDiscardStringContext (toString arg)));
      owned = builtins.filter (arg: kixOwnedHelmFlags ? ${flagOf arg}) extraFlags;
      first = flagOf (builtins.head owned);
    in
    if owned == [ ] then
      extraFlags
    else
      failWith {
        id = "K5336";
        message = "extraFlags for chart release ${releaseName} includes ${first}. Kix already manages that helm template flag, so Kix stopped the build.";
        fix = "Remove ${first} from extraFlags and use ${kixOwnedHelmFlags.${first}} instead.";
      };

  # Return the spec of a chart render. The placeholder route hands it to
  # `kix` as JSON, and the nix route turns it into a `helm template` command
  # line with `helmTemplateArgs`, so the two routes pass the same flags.
  renderSpec =
    {
      chart,
      releaseName ? "release",
      namespace ? "default",
      values ? { },
      includeCrds ? true,
      includeHooks ? true,
      # Passed to `--kube-version`. With null, Helm uses its own default.
      kubeVersion ? null,
      # Further `helm template` arguments, one list element per argument.
      extraFlags ? [ ],
      # The Helm major version to render with, as a string such as "3".
      helmVersion ? newestHelmMajor,
      # The caller's `fail`, which names the instance.
      failWith ? fail,
    }:
    {
      specVersion = 1;
      helm = helmRelease helmVersion;
      chart = "${chart}";
      inherit
        releaseName
        namespace
        includeCrds
        includeHooks
        kubeVersion
        ;
      extraFlags = checkExtraFlags { inherit failWith releaseName; } extraFlags;
      # Without the string context of dependency outputs in `values`, a
      # dependency's manifest change does not re-render the chart. `deps`
      # and `networkDeps` record those dependencies instead.
      values = builtins.unsafeDiscardStringContext (builtins.toJSON values);
    };

  # Return the arguments of the `helm template` that `spec` describes, in the
  # order the CLI passes them (`render` in cli/kix-core/src/eval/helm.rs). The
  # values file is `values.json` in the working directory.
  helmTemplateArgs =
    spec:
    [
      "template"
      spec.releaseName
      spec.chart
      "--values"
      "values.json"
    ]
    ++ lib.optionals (spec.namespace != null) [
      "--namespace"
      spec.namespace
    ]
    ++ lib.optional spec.includeCrds "--include-crds"
    ++ lib.optional (!spec.includeHooks) "--no-hooks"
    ++ lib.optionals (spec.kubeVersion != null) [
      "--kube-version"
      spec.kubeVersion
    ]
    ++ spec.extraFlags;
}
