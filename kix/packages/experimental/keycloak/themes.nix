# The themes of the keycloak package: the option, its checks, and the parts
# and Deployment settings they add. ./default.nix documents them.

{
  scope,
  lib,
  kix,
}:
let
  name = scope.instanceName;

  refuseTheme =
    theme: message: fix:
    scope.fail {
      option = "themes.${theme}";
      inherit message fix;
    };

  # A folder may be a derivation or a flake input, which are sets too.
  isImageTheme = source: builtins.isAttrs source && !(source ? outPath);

  checkThemeName =
    theme: source:
    if builtins.match "[a-z0-9]([-a-z0-9]*[a-z0-9])?" theme == null then
      refuseTheme theme "The theme name '${theme}' is not lowercase letters, digits, and '-'."
        "Rename the theme."
    else if builtins.elem theme builtinThemes then
      refuseTheme theme
        "'${theme}' is a theme of Keycloak's own, and every realm that uses it would change."
        "Give the theme another name, and set parent=${theme} in its theme.properties."
    else
      source;

  # `path` without slashes around it, or null for the whole image.
  imagePath =
    theme: path:
    let
      parts = builtins.filter (part: part != "") (lib.splitString "/" path);
    in
    if builtins.elem ".." parts then
      refuseTheme theme "path '${path}' leaves the image."
        "Give the folder inside the image, without '..'."
    else if parts == [ ] then
      null
    else
      lib.concatStringsSep "/" parts;

  # The ConfigMap of a theme folder: its data, a key per file, and where
  # each key goes. A key cannot have a slash.
  themeFiles =
    theme: dir:
    let
      files = map (f: lib.removePrefix "${toString dir}/" (toString f)) (
        lib.filesystem.listFilesRecursive dir
      );
      items = map (path: {
        inherit path;
        key = lib.replaceStrings [ "/" ] [ "__" ] path;
      }) files;
      data = lib.listToAttrs (
        map (i: lib.nameValuePair i.key (builtins.readFile (dir + "/${i.path}"))) items
      );
      badNames = builtins.filter (f: builtins.match "[-._/a-zA-Z0-9]+" f == null) files;
      size = lib.foldl' (sum: text: sum + builtins.stringLength text) 0 (builtins.attrValues data);
      refuse = refuseTheme theme;
    in
    if !(lib.any (f: builtins.match "[^/]+/theme.properties" f != null) files) then
      refuse "The folder has no <type>/theme.properties, such as login/theme.properties." "Pass the folder that holds the theme types (login, account, email)."
    else if badNames != [ ] then
      refuse "A ConfigMap cannot hold these file names: ${lib.concatStringsSep ", " badNames}." "Use letters, digits, '-', '_', and '.' only."
    else if size > 1048576 then
      refuse "The files are ${toString size} bytes, and a ConfigMap holds at most 1048576." "Make the fonts or pictures smaller."
    else
      {
        inherit data items;
      };

  builtinThemes = [
    "base"
    "keycloak"
  ];
in
{
  options.themes = lib.mkOption {
    type = lib.types.attrsOf (
      lib.types.either lib.types.path (
        lib.types.submodule {
          options = {
            image = kix.options.image {
              description = "Image that holds the theme, mounted read-only. Needs Kubernetes 1.35 or newer (1.33 and 1.34 with the `ImageVolume` feature gate) and containerd 2.1 or CRI-O 1.31 on the nodes.";
            };
            path = lib.mkOption {
              type = lib.types.str;
              default = "";
              example = "theme/example";
              description = "Folder in the image that holds the theme types, such as `login`. Empty means the top of the image.";
            };
          };
        }
      )
    );
    default = { };
    example = lib.literalExpression "{ example = ./themes/example; }";
    description = "Themes by name, mounted at `/opt/keycloak/themes/<name>`. A theme is a folder with a folder per theme type, such as `login/theme.properties` (text files only, at most 1 MiB), or `{ image; path; }` for one that comes from an image. A realm uses a theme once its theme setting names it. A changed theme restarts Keycloak.";
  };

  # On 1.33 and 1.34 the API server accepts image volumes only when the
  # administrator turned the feature gate on, which Kix cannot see.
  warnings =
    {
      config,
      clusterConfig ? { },
      ...
    }:
    let
      k8s = clusterConfig.k8sVersion or null;
    in
    lib.optional
      (
        lib.any isImageTheme (builtins.attrValues config.themes)
        && k8s != null
        && kix.versionAtLeast k8s "1.33" != false
        && kix.versionAtLeast k8s "1.35" == false
      )
      {
        rule = "imageVolumeFeatureGate";
        message = "On Kubernetes ${k8s}, a theme from an image needs the ImageVolume feature gate on the API server and the kubelets, and Kix cannot see whether it is on. Without it the deploy fails at the Job that checks the themes. Turn the gate on, upgrade to Kubernetes 1.35 or newer, or give the theme as a folder.";
      };

  assertions =
    {
      config,
      clusterConfig ? { },
      ...
    }:
    let
      k8s = clusterConfig.k8sVersion or null;
      fromImages = builtins.attrNames (lib.filterAttrs (_: isImageTheme) config.themes);
    in
    lib.optional (fromImages != [ ]) {
      assertion = k8s == null || kix.versionAtLeast k8s "1.33" != false;
      option = "themes.${builtins.head fromImages}";
      message = "A theme from an image needs Kubernetes 1.33 or newer, but k8sVersion is ${toString k8s}.";
      fix = "Give the theme as a folder, or upgrade the cluster to Kubernetes 1.35 or newer and update k8sVersion.";
    };

  # Return what the themes of `config` add to the package: the parts
  # `configMaps` and `check`, and the Deployment's `env`, `annotations`, and
  # `withMounts`.
  configFor =
    { config, self }:
    let
      themes = lib.mapAttrs checkThemeName config.themes;
      folderThemes = lib.mapAttrs themeFiles (lib.filterAttrs (_: t: !isImageTheme t) themes);
      imageThemes = lib.filterAttrs (_: isImageTheme) themes;
      # Not the selector labels, which would put the check behind the Service.
      checkLabels.app = "${name}-theme-check";
    in
    {
      configMaps = lib.mapAttrs (
        theme: files:
        scope.mkResource {
          apiVersion = "v1";
          kind = "ConfigMap";
          name = "${name}-theme-${theme}";
          inherit (files) data;
        }
      ) folderThemes;

      # Pulls the theme images and looks for each theme, so that a missing
      # image or a wrong path stops the deploy while the old pods still run
      # (see the header of ./default.nix). It runs in Keycloak's image, which has a shell and
      # which the new pods need too.
      check =
        if imageThemes == { } then
          null
        else
          {
            name = "${name}-theme-check";
            labels = checkLabels;
            spec = {
              backoffLimit = 1;
              template.metadata.labels = checkLabels;
              template.spec = {
                restartPolicy = "Never";
                automountServiceAccountToken = false;
                enableServiceLinks = false;
                containers = [
                  {
                    name = "theme-check";
                    image = kix.image.ref config.image;
                    imagePullPolicy = config.image.pullPolicy;
                    command = [
                      "/bin/bash"
                      "-c"
                      ''
                        status=0
                        for folder in "$@"; do
                          if ! ls "/themes/$folder"/*/theme.properties; then
                            echo "No <type>/theme.properties, such as login/theme.properties, in the image of the theme ''${folder%%/*}. Set themes.''${folder%%/*}.path to the folder that holds the theme types."
                            status=1
                          fi
                        done
                        exit "$status"
                      ''
                      "theme-check"
                    ]
                    ++ lib.mapAttrsToList (
                      theme: source:
                      lib.concatStringsSep "/" (
                        [ theme ] ++ builtins.filter (p: p != null) [ (imagePath theme source.path) ]
                      )
                    ) imageThemes;
                    terminationMessagePolicy = "FallbackToLogsOnError";
                    securityContext = {
                      runAsNonRoot = true;
                      runAsUser = 1000;
                      allowPrivilegeEscalation = false;
                      readOnlyRootFilesystem = true;
                      capabilities.drop = [ "ALL" ];
                    };
                    resources = {
                      requests = {
                        cpu = "10m";
                        memory = "16Mi";
                      };
                      limits.memory = "64Mi";
                    };
                  }
                ];
              };
            };
          }
          # The whole image, without `subPath`, so that the message above
          # can name a wrong path.
          |> kix.withMounts (
            lib.mapAttrsToList (
              theme: source:
              kix.mount.image {
                name = "theme-${theme}";
                mountPath = "/themes/${theme}";
                inherit (source) image;
              }
            ) imageThemes
          )
          |> scope.mkJob;

      env = lib.optionalAttrs (themes != { }) { KC_SPI_THEME__STATIC_MAX_AGE = "3600"; };

      annotations = lib.mapAttrs' (
        theme: _: lib.nameValuePair "checksum/theme-${theme}" self.themes.${theme}.out.contentHash
      ) folderThemes;

      # `withMounts [ ]` would add empty lists to an instance without a theme.
      withMounts =
        if themes == { } then
          lib.id
        else
          kix.withMounts (
            lib.mapAttrsToList (
              theme: files:
              kix.mount.configMap self.themes.${theme} {
                mountPath = "/opt/keycloak/themes/${theme}";
                readOnly = true;
                inherit (files) items;
              }
            ) folderThemes
            ++ lib.mapAttrsToList (
              theme: source:
              kix.mount.image {
                name = "theme-${theme}";
                mountPath = "/opt/keycloak/themes/${theme}";
                inherit (source) image;
                subPath = imagePath theme source.path;
              }
            ) imageThemes
          );
    };
}
