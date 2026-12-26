# Tests for the stable and experimental levels (kix/lib/core/levels.nix):
# the merged set a cluster or a package reads, the error for a name that
# has only a stable entry, the one shape every contract in kix/contracts
# has, the id each package of Kix's own set carries, and the change record
# each renamed dependency of those packages names.

{
  lib,
  eval,
  kixlib,
  mkCluster,
  mkCmPackage,
  evalFails,
  manifests,
  ofKind,
  ...
}:

let
  levels = import ../../core/levels.nix { inherit lib; };
  packageLib = import ../../core/package.nix { inherit lib; };
  packages = import ../../../packages { inherit lib; };
  packagesByLevel = import ../../../packages/by-level.nix { inherit lib; };
  contracts = kixlib.contracts;
  # Removed experimental packages keep a name that fails (removed.toml).
  removedNames = map (lib.removePrefix "experimental/") (
    builtins.attrNames (builtins.fromTOML (builtins.readFile ../../../packages/removed.toml))
  );

  fails = v: !(builtins.tryEval v).success;
  # The entries of a merged level that are not graduation errors.
  entries = lib.filterAttrs (_: v: (builtins.tryEval v).success);

  merged = levels.merge {
    prefix = "things";
    noun = "thing";
    stable = {
      a = 1;
      b = 2;
    };
    experimental = {
      b = 20;
      c = 30;
    };
  };

  contractKeys = [
    "alias"
    "assertions"
    "check"
    "fields"
    "helpers"
    "name"
    "options"
    "problems"
    "require"
    "requireAs"
  ];
in
{
  # Stable entries are read at the top and under `stable`, and an
  # experimental entry only under `experimental`, where it may share a
  # stable entry's name.
  levels-merge-spellings =
    (
      merged.a == 1
      && merged.b == 2
      &&
        merged.stable == {
          a = 1;
          b = 2;
        }
      && merged.experimental.b == 20
      && merged.experimental.c == 30
    )
    || throw "levels merge: ${builtins.toJSON (builtins.attrNames merged)}";

  # An experimental name with only a stable entry is refused.
  levels-graduated-name-is-refused =
    fails merged.experimental.a || throw "levels: experimental.a evaluated";

  # The experimental spelling of a graduated entry fails with the id of its
  # change record, and the experimental spelling of `kix.contracts.s3Bucket`
  # names K7486.
  levels-graduated-name-prints-its-id =
    let
      caught = import ../caught.nix { inherit lib; };
      caughtLevels = caught.loadCaughtFull ../../core/levels.nix { inherit lib; };
      thrown =
        (caughtLevels.merge {
          prefix = "things";
          noun = "thing";
          stable.a = 1;
          experimental = { };
          graduatedErrors.a.id = "K0000";
        }).experimental.a.thrown;
      record = builtins.head (caught.records thrown);
    in
    (
      record.id == "K0000"
      && record.message == "`things.experimental.a` is stable now."
      && fails contracts.experimental.s3Bucket
      && contracts.s3Bucket.alias == "s3Bucket"
    )
    || throw "levels: graduated error ${builtins.toJSON record}";

  # A name with only an experimental entry is refused at the top, and a name
  # at both levels reads the stable entry there.
  levels-experimental-name-is-refused =
    let
      values = levels.merge {
        prefix = "things";
        noun = "thing";
        stable.b = 2;
        experimental = {
          b = 20;
          c = 30;
        };
        refuse = error: error;
      };
    in
    (
      fails merged.c
      && merged.b == 2
      && !(merged.stable ? c)
      &&
        values.c == {
          message = "`things.c` does not exist, because c is an experimental thing.";
          fix = "Write `things.experimental.c`.";
        }
      && values.b == 2
    )
    || throw "levels: things.c was read, or things.b is not the stable entry";

  # `kix.contracts.<name>` and `kix.modules.<name>` fail for an entry that is
  # only experimental. Every other name at the top is the stable entry.
  levels-experimental-contract-and-module-are-refused =
    let
      onlyExperimental = set: removeAttrs set.experimental (builtins.attrNames set.stable);
      holds =
        set:
        onlyExperimental set != { }
        && lib.all (name: fails set.${name}) (builtins.attrNames (onlyExperimental set))
        && removeAttrs set (builtins.attrNames (onlyExperimental set) ++ levels.names) == set.stable;
    in
    (holds contracts && holds (import ../../../modules { inherit lib; }))
    || throw "levels: an experimental contract or module was read by its stable spelling";

  # `stable` and `experimental` cannot be entries.
  levels-reserved-names =
    fails (
      levels.merge {
        prefix = "things";
        noun = "thing";
        stable.experimental = 1;
        experimental = { };
      }
    )
    || throw "levels: an entry named experimental was accepted";

  # Every stable package is read by its short name, and `packages.stable`
  # holds the packages and, for each experimental package, a marker that
  # gives the right spelling.
  levels-packages-set =
    (
      builtins.attrNames (lib.filterAttrs (_: p: (p._type or "") != "kix-moved") packages.stable)
      == builtins.attrNames packagesByLevel.stable
      && lib.all (name: packages ? ${name}) (builtins.attrNames packagesByLevel.stable)
      &&
        builtins.attrNames packages.experimental == lib.unique (
          builtins.sort builtins.lessThan (
            builtins.attrNames packagesByLevel.stable
            ++ builtins.attrNames packagesByLevel.experimental
            ++ removedNames
          )
        )
    )
    || throw "levels: packages set does not match the two folders";

  # Every contract file returns the parts `mkContract` builds and no others.
  levels-contract-shape =
    let
      wrong = lib.filterAttrs (_: contract: builtins.attrNames contract != contractKeys) (
        contracts.stable // entries contracts.experimental
      );
    in
    wrong == { }
    || throw "contracts with other parts than ${builtins.toJSON contractKeys}: ${
      builtins.toJSON (lib.mapAttrs (_: builtins.attrNames) wrong)
    }";

  # A stable package breaks only in a minor release, so it reads no
  # experimental contract and imports no file of an experimental package.
  levels-stable-packages-read-stable-contracts =
    let
      nixFiles =
        dir:
        lib.concatLists (
          lib.mapAttrsToList (
            name: type:
            if type == "directory" then
              nixFiles (dir + "/${name}")
            else
              lib.optional (lib.hasSuffix ".nix" name) (dir + "/${name}")
          ) (builtins.readDir dir)
        );
      readers = lib.filterAttrs (
        name: _:
        lib.any (
          file:
          let
            text = builtins.readFile file;
          in
          lib.hasInfix "contracts.experimental" text || lib.hasInfix "/experimental/" text
        ) (nixFiles (../../../packages/stable + "/${name}"))
      ) packagesByLevel.stable;
    in
    readers == { }
    || throw "stable packages that read kix.contracts.experimental or an experimental package's files: ${builtins.toJSON (builtins.attrNames readers)}. Move the package to kix/packages/experimental, or move what it reads to the stable level.";

  # A package of Kix's own set that renames a dependency names the `error`
  # change record for the rename in `deps.<arg>.renamedFrom.id`. Kix prints
  # that id when an instance still uses the old name.
  levels-package-renames-name-a-change-record =
    let
      markdownFiles =
        dir:
        lib.concatLists (
          lib.mapAttrsToList (
            name: type:
            if type == "directory" then
              markdownFiles (dir + "/${name}")
            else
              lib.optional (lib.hasSuffix ".md" name && name != "README.md") (dir + "/${name}")
          ) (builtins.readDir dir)
        );
      # The TOML header of a record sits between its first two `+++` lines.
      headerOf =
        file: builtins.fromTOML (builtins.elemAt (lib.splitString "+++" (builtins.readFile file)) 1);
      errorIds = lib.concatMap (
        file:
        let
          header = headerOf file;
        in
        lib.optional ((header.kind or null) == "error" && header ? id) header.id
      ) (markdownFiles ../../../../changes);
      depsOf =
        package:
        (eval.callPackagePhase1 {
          inherit package;
          scope = {
            instanceName = "app";
            namespaceName = "demo";
          };
        }).deps or { };
      # Return "<package>: deps.<arg>" for each rename in `set` whose id is
      # not a K-number that an `error` record declares.
      unrecorded =
        set:
        lib.concatLists (
          lib.mapAttrsToList (
            name: package:
            lib.concatLists (
              lib.mapAttrsToList (
                arg: dep:
                let
                  id = dep.renamedFrom.id or null;
                in
                lib.optional (
                  dep ? renamedFrom
                  && !(builtins.isString id && builtins.match "K[0-9]{4}" id != null && builtins.elem id errorIds)
                ) "${name}: deps.${arg}"
              ) (depsOf package)
            )
          ) set
        );
      inTree = lib.concatMap (
        level:
        unrecorded (lib.mapAttrs' (name: lib.nameValuePair "${level}/${name}") packagesByLevel.${level})
      ) levels.names;
      renaming =
        renamedFrom:
        mkCmPackage { name = "renaming"; }
        // {
          deps.cache.renamedFrom = renamedFrom;
        };
      controls = unrecorded {
        noId = renaming { name = "redis"; };
        badFormat = renaming {
          name = "redis";
          id = "[K1234]";
        };
        unknownId = renaming {
          name = "redis";
          id = lib.findFirst (id: !(builtins.elem id errorIds)) null (
            map (n: "K000${toString n}") (lib.range 0 9)
          );
        };
        recorded = renaming {
          name = "redis";
          id = builtins.head errorIds;
        };
      };
    in
    (
      inTree == [ ]
      && errorIds != [ ]
      &&
        controls == [
          "badFormat: deps.cache"
          "noId: deps.cache"
          "unknownId: deps.cache"
        ]
    )
    || throw "levels: renamed dependencies without the id of an error change record: ${builtins.toJSON inTree}. Set deps.<arg>.renamedFrom.id to the id of the record for the rename. Controls: ${builtins.toJSON controls}";

  # `packages.stable.<name>` and `packages.<name>` for an experimental
  # package fail when an instance uses them.
  levels-misplaced-package-is-refused =
    (
      evalFails (mkCluster [ { instances.demo.app.package = packages.stable.dns-exporter; } ])
      && lib.hasPrefix "`packages.stable.dns-exporter` does not exist" packages.stable.dns-exporter.error.message
      && evalFails (mkCluster [ { instances.demo.app.package = packages.dns-exporter; } ])
      &&
        packages.dns-exporter.error == {
          message = "`packages.dns-exporter` does not exist, because dns-exporter is an experimental package.";
          fix = "Write `packages.experimental.dns-exporter`.";
        }
    )
    || throw "levels: packages.stable.dns-exporter or packages.dns-exporter was accepted";

  # `availablePackages = packages` offers the stable packages and nothing
  # else, and an experimental package a cluster adds by name is offered.
  levels-registry-offers-stable-packages =
    let
      cluster =
        available:
        mkCluster [
          {
            availablePackages = available;
            instances.demo.app.package = packages.echo-server;
          }
        ];
      offered = available: builtins.attrNames (cluster available).info.availablePackages;
      added = packages // {
        inherit (packages.experimental) dns-exporter;
      };
    in
    (
      offered packages == builtins.attrNames packagesByLevel.stable
      &&
        offered added
        == builtins.sort builtins.lessThan (builtins.attrNames packagesByLevel.stable ++ [ "dns-exporter" ])
      && packageLib.idOf added.dns-exporter == "experimental/dns-exporter"
      && manifests (cluster packages) != [ ]
    )
    || throw "levels: the registry offers ${builtins.toJSON (offered packages)}";

  # An experimental package named in `availablePackages` by its stable
  # spelling is not offered. The error for the dependency it would have
  # answered gives both ways to add it, and a dependency no package of
  # Kix's own set answers keeps the placeholder.
  levels-missing-dependency-names-experimental-package =
    let
      cluster = mkCluster [
        {
          availablePackages = packages // {
            inherit (packages) cert-manager;
          };
          instances.demo.app.package = {
            meta.version = "test";
            build =
              { scope, certManager, ... }:
              scope.mkResource {
                apiVersion = "v1";
                kind = "ConfigMap";
                metadata.name = "app";
              };
          };
        }
      ];
      fix =
        name:
        (import ../../eval/resolve.nix { inherit lib kixlib; }).catalogFixFor {
          inherit name;
          namespace = "demo";
        };
    in
    (
      evalFails cluster
      &&
        fix "certManager" == lib.concatStringsSep "\n" [
          "Declare an instance named 'certManager' in namespace 'demo':"
          "  instances.demo.certManager.package = packages.experimental.cert-manager;"
          "Or let Kix create the instance automatically. `availablePackages = packages` includes only stable packages. To use an experimental package, add it to `availablePackages`:"
          "  availablePackages = packages // { inherit (packages.experimental) cert-manager; };"
        ]
      &&
        fix "valkey" == lib.concatStringsSep "\n" [
          "Declare an instance named 'valkey' in namespace 'demo':"
          "  instances.demo.valkey.package = packages.valkey;"
        ]
      &&
        fix "nothing" == lib.concatStringsSep "\n" [
          "Declare an instance named 'nothing' in namespace 'demo':"
          "  instances.demo.nothing.package = packages.<package>;"
        ]
    )
    || throw "levels: the missing dependency fix is ${builtins.toJSON (fix "certManager")}";

  # A package at both levels is the stable one at the top.
  levels-top-prefers-stable =
    lib.all (name: packageLib.idOf packages.${name} == name) (builtins.attrNames packagesByLevel.stable)
    || throw "levels: a top-level name is not the stable package";

  # Every package of Kix's own set carries the id change records use for
  # it, and names the arguments its function names.
  levels-package-ids =
    lib.all (
      level:
      lib.all (
        name:
        let
          package = packagesByLevel.${level}.${name};
          fn = import (../../../packages + "/${level}/${name}");
        in
        packageLib.idOf package == (if level == "stable" then name else "experimental/${name}")
        && lib.functionArgs package == builtins.functionArgs fn
      ) (builtins.attrNames packagesByLevel.${level})
    ) levels.names
    || throw "levels: a package has the wrong id, or does not name its function's arguments";

  # An instance records the id of its package on its PackageInstance and in
  # the build's instance info. Only a package of Kix's own set has one.
  levels-instance-records-package-id =
    let
      cluster = mkCluster [
        {
          instances.stable.app.package = packages.echo-server;
          instances.spelled.app.package = packages.stable.echo-server;
          instances.experimental.app.package = packages.experimental.dns-exporter;
          instances.inline.app.package = mkCmPackage { name = "inline"; };
          instances.function.app.package = _: mkCmPackage { name = "function"; };
          # A function that calls a Kix package is another package.
          instances.calls.app.package =
            {
              scope,
              lib,
              kix,
              availability,
            }@args:
            packages.echo-server args;
          instances.imported.app.package = eval.mkImport {
            from = packages.experimental.dns-exporter;
          };
        }
      ];
      recorded = builtins.listToAttrs (
        map (m: lib.nameValuePair m.spec.namespaceName (m.spec.package or null)) (
          ofKind "PackageInstance" (manifests cluster)
        )
      );
      listed = lib.mapAttrs (_: instances: instances.app.package) cluster.info.instances;
      expected = {
        stable = "echo-server";
        spelled = "echo-server";
        experimental = "experimental/dns-exporter";
        inline = null;
        function = null;
        calls = null;
        imported = null;
      };
    in
    (recorded == expected && listed == expected)
    || throw "levels: instances recorded ${builtins.toJSON recorded} and listed ${builtins.toJSON listed}";

  # A value that is no package is refused where Kix calls the package.
  levels-not-a-package-is-refused =
    lib.all
      (
        package:
        evalFails (mkCluster [
          { instances.demo.app = { inherit package; }; }
        ])
      )
      [
        packages.stable
        "echo-server"
        { meta.version = "1"; }
      ]
    || throw "levels: a value that is not a package was accepted as one";
}
