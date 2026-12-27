{ pkgs, config, options, lib, utils, ... }:

let
  inherit (lib)
    attrNames
    attrValues
    flatten
    mkAfter
    mkOption
    mkIf
    mkMerge
    types
    foldl'
    unique
    concatMap
    concatMapStrings
    concatMapStringsSep
    escapeShellArg
    escapeShellArgs
    recursiveUpdate
    all
    filter
    filterAttrs
    concatStringsSep
    catAttrs
    optionals
    optionalString
    literalExpression
    elem
    intersectLists
    any
    id
    ;

  inherit (types)
    attrsOf
    submodule
    ;

  inherit (lib.modules)
    importApply
    ;

  inherit (utils)
    escapeSystemdPath
    pathsNeededForBoot
    ;

  inherit (pkgs.callPackage ./lib.nix { })
    concatPaths
    parentsOf
    duplicates
    toposortDirs
    extractPersistentStoragePaths
    recursivePersistentPaths
    ;

  inherit (config.users) users;

  allPersistentStoragePaths = extractPersistentStoragePaths config;

  inherit (allPersistentStoragePaths) files directories hierarchy;

  # Topologically sort the directories we need to create, chown, chmod, etc.
  # The idea is to handle more "fundamental" directories (fewer "/" elements)
  # first, and also to prefer explicitly-defined directories over
  # implicitly-defined ones (<- created as parent directories of
  # explicitly-specified files).
  sortedDirs = toposortDirs (hierarchy ++ directories);

  mountFile = pkgs.runCommand "persistence-mount-file" { buildInputs = [ pkgs.bash ]; } ''
    cp ${./mount-file.bash} $out
    patchShebangs $out
  '';

  mkPersistFile = { source, destination, method, enableDebugging, ... }:
    let
      mountPoint = destination;
      targetFile = source;
      args = escapeShellArgs [
        mountPoint
        targetFile
        method
        enableDebugging
      ];
    in
    ''
      ${mountFile} ${args}
    '';

in
{
  options = {
    environment.persistence = mkOption {
      default = { };
      type =
        attrsOf (
          submodule [
            ({ name, config, ... }:
              (importApply ./submodule-options.nix {
                inherit pkgs lib name config;
                user = "root";
                group = "root";
                homeDir = null;
              }))
            ({ name, config, ... }:
              {
                options = {
                  users =
                    let
                      outerName = name;
                      outerConfig = config;
                    in
                    mkOption {
                      type = attrsOf (
                        submodule (
                          { name, config, ... }:
                          importApply ./submodule-options.nix {
                            inherit pkgs lib;
                            config = outerConfig // config;
                            name = outerName;
                            usersOpts = true;
                            user = name;
                            group = users.${name}.group;
                            homeDir = users.${name}.home;
                          }
                        )
                      );
                      default = { };
                      description = ''
                        A set of user submodules listing the files and
                        directories to link to their respective user's
                        home directories.

                        Each attribute name should be the name of the
                        user.

                        For detailed usage, check the <link
                        xlink:href="https://github.com/nix-community/impermanence">documentation</link>.
                      '';
                      example = literalExpression ''
                        {
                          talyz = {
                            directories = [
                              "Downloads"
                              "Music"
                              "Pictures"
                              "Documents"
                              "Videos"
                              "VirtualBox VMs"
                              { directory = ".gnupg"; mode = "0700"; }
                              { directory = ".ssh"; mode = "0700"; }
                              { directory = ".nixops"; mode = "0700"; }
                              { directory = ".local/share/keyrings"; mode = "0700"; }
                              ".local/share/direnv"
                            ];
                            files = [
                              ".screenrc"
                            ];
                          };
                        }
                      '';
                    };
                };
              })
          ]
        );
      description = ''
        A set of persistent storage location submodules listing the
        files and directories to link to their respective persistent
        storage location.

        Each attribute name should be the full path to a persistent
        storage location.

        For detailed usage, check the <link
        xlink:href="https://github.com/nix-community/impermanence">documentation</link>.
      '';
      example = literalExpression ''
        {
          "/persistent" = {
            directories = [
              "/var/log"
              "/var/lib/bluetooth"
              "/var/lib/nixos"
              "/var/lib/systemd/coredump"
              "/etc/NetworkManager/system-connections"
              { directory = "/var/lib/colord"; user = "colord"; group = "colord"; mode = "u=rwx,g=rx,o="; }
            ];
            files = [
              "/etc/machine-id"
              { file = "/etc/nix/id_rsa"; parentDirectory = { mode = "u=rwx,g=,o="; }; }
            ];
          };
          users.talyz = { ... }; # See the dedicated example
        }
      '';
    };
  };

  config =
    mkMerge [
      (lib.optionalAttrs (options ? home-manager.sharedModules) {
        home-manager.sharedModules = [
          ./home-manager.nix
          {
            home._nixosModuleImported = true;
          }
        ];
      })
      (mkIf (allPersistentStoragePaths != { })
        (mkMerge [
          {
            systemd.services =
              let
                mkPersistFileService = { source, destination, ... }@args:
                  let
                    targetFile = source;
                    mountPoint = escapeShellArg destination;
                  in
                  {
                    "persist-${escapeSystemdPath targetFile}" = {
                      description = "Bind mount or link ${targetFile} to ${mountPoint}";
                      wantedBy = [ "local-fs.target" ];
                      before = [ "local-fs.target" ];
                      path = [ pkgs.util-linux ];
                      unitConfig.DefaultDependencies = false;
                      serviceConfig = {
                        Type = "oneshot";
                        RemainAfterExit = true;
                        ExecStart = mkPersistFile args;
                        ExecStop = pkgs.writeShellScript "unbindOrUnlink-${escapeSystemdPath targetFile}" ''
                          set -eu
                          if [[ -L ${mountPoint} ]]; then
                              rm ${mountPoint}
                          else
                              umount ${mountPoint}
                              rm ${mountPoint}
                          fi
                        '';
                      };
                    };
                  };
              in
              foldl' recursiveUpdate { } (map mkPersistFileService files);

            boot.initrd.systemd.mounts =
              let
                mkBindMount = { source, destination, hideMount, allowTrash, ... }: {
                  wantedBy = [ "initrd.target" ];
                  before = [ "initrd-nixos-activation.service" ];
                  where = concatPaths [ "/sysroot" destination ];
                  what = concatPaths [ "/sysroot" source ];
                  unitConfig.DefaultDependencies = false;
                  type = "none";
                  options = concatStringsSep "," ([
                    "bind"
                  ] ++ optionals hideMount [
                    "x-gvfs-hide"
                  ] ++ optionals allowTrash [
                    "x-gvfs-trash"
                  ]);
                };
                dirs = filter (d: elem d.destination pathsNeededForBoot) directories;
              in
              map mkBindMount dirs;

            systemd.mounts =
              let
                mkBindMount = { source, destination, hideMount, allowTrash, ... }: {
                  wantedBy = [ "local-fs.target" ];
                  before = [ "local-fs.target" ];
                  where = concatPaths [ "/" destination ];
                  what = source;
                  unitConfig.DefaultDependencies = false;
                  type = "none";
                  options = concatStringsSep "," ([
                    "bind"
                  ] ++ optionals hideMount [
                    "x-gvfs-hide"
                  ] ++ optionals allowTrash [
                    "x-gvfs-trash"
                  ]);
                };
              in
              map mkBindMount directories;

            system.activationScripts =
              let
                # Script to create directories in persistent and ephemeral
                # storage. The directory structure's mode and ownership mirror
                # those of persistentStoragePath/dir.
                createDirectories = pkgs.runCommand "persistence-create-directories" { buildInputs = [ pkgs.bash ]; } ''
                  cp ${./create-directories.bash} $out
                  patchShebangs $out
                '';

                mkDirWithPerms =
                  { source
                  , destination
                  , user
                  , group
                  , mode
                  , umask
                  , enableDebugging
                  , ...
                  }:
                  let
                    args = [
                      source
                      destination
                      user
                      # Home Manager doesn't seem to know about the user's group
                      (if group == null && user != null then users.${user}.group else group)
                      mode
                      umask
                      enableDebugging
                    ];
                  in
                  ''
                    ${createDirectories} ${escapeShellArgs args}
                  '';

                # Build an activation script which creates all persistent
                # storage directories we want to bind mount.
                dirCreationScript =
                  pkgs.writeShellScript "persistence-run-create-directories" ''
                    _status=0
                    trap "_status=1" ERR
                    ${concatMapStrings mkDirWithPerms sortedDirs.result}
                    exit $_status
                  '';

                persistFileScript =
                  pkgs.writeShellScript "persistence-persist-files" ''
                    _status=0
                    trap "_status=1" ERR
                    ${concatMapStrings mkPersistFile files}
                    exit $_status
                  '';
              in
              {
                "createPersistentStorageDirs" = {
                  deps = [ "users" "groups" ];
                  text = "${dirCreationScript}";
                };
                "persist-files" = {
                  deps = [ "createPersistentStorageDirs" ];
                  text = "${persistFileScript}";
                };
              };

            boot.initrd.postMountCommands =
              let
                neededForBootDirs = filter (dir: elem dir.destination pathsNeededForBoot) directories;
                mkBindMount = { source, destination, ... }:
                  let
                    target = concatPaths [ "/mnt-root" source ];
                  in
                  ''
                    mkdir -p ${escapeShellArg target}
                    mountFS ${escapeShellArgs [ target destination ]} bind none
                  '';
              in
              mkIf (options.boot.initrd.systemd.enable.visible or true && !config.boot.initrd.systemd.enable)
                (mkAfter (concatMapStrings mkBindMount neededForBootDirs));
          }

          # Work around an issue with persisting /etc/machine-id where the
          # systemd-machine-id-commit.service unit fails if the final
          # /etc/machine-id is bind mounted from persistent storage. For
          # more details, see
          # https://github.com/nix-community/impermanence/issues/229 and
          # https://github.com/nix-community/impermanence/pull/242
          (mkIf (any (f: f == "/etc/machine-id") (catAttrs "destination" files)) {
            boot.initrd.systemd.suppressedUnits = [ "systemd-machine-id-commit.service" ];
            systemd.services.systemd-machine-id-commit.unitConfig.ConditionFirstBoot = true;
          })

          # Assertions and warnings
          {
            assertions =
              let
                markedNeededForBoot = cond: fs:
                  if config.fileSystems ? ${fs} then
                    config.fileSystems.${fs}.neededForBoot == cond
                  else
                    cond;

                persistentStoragePaths = unique (catAttrs "persistentStoragePath" (files ++ directories));

                submoduleAssertions = flatten allPersistentStoragePaths.assertions;

                fileAssertions = flatten (catAttrs "assertions" files);

                directoryAssertions = flatten (catAttrs "assertions" directories);

                filePaths = catAttrs "destination" files;
                duplicateFiles = duplicates filePaths;

                dirPaths = catAttrs "destination" directories;
                duplicateDirs = duplicates dirPaths;

                # `/` is mounted in stage 1 whether or not
                # `fileSystems."/".neededForBoot` is set.
                allPaths = filter (p: p != "/") (unique (concatMap parentsOf (filePaths ++ dirPaths)));

                recursive = recursivePersistentPaths (sortedDirs.result or [ ]);
              in
              submoduleAssertions
              ++ fileAssertions
              ++ directoryAssertions
              ++ [
                {
                  # Assert that all persistent storage volumes we use are
                  # marked with neededForBoot.
                  assertion = all (markedNeededForBoot true) persistentStoragePaths;
                  message =
                    let
                      offenders = filter (markedNeededForBoot false) persistentStoragePaths;
                    in
                    ''
                      environment.persistence:
                          All filesystems used for persistent storage must
                          have the option "neededForBoot" set to true.

                          Please fix the following filesystems:
                            ${concatStringsSep "\n      " offenders}
                    '';
                }
                {
                  # Assert that all ephemeral storage volumes we
                  # create links into are marked with neededForBoot.
                  assertion = all (markedNeededForBoot true) allPaths;
                  message =
                    let
                      offenders = filter (markedNeededForBoot false) allPaths;
                    in
                    ''
                      environment.persistence:
                          All filesystems used for ephemeral storage must
                          have the option "neededForBoot" set to true.

                          Please fix the following filesystems:
                            ${concatStringsSep "\n      " offenders}
                    '';
                }
                {
                  assertion = duplicateFiles == [ ];
                  message = ''
                    environment.persistence:
                        The following files were specified two or more
                        times:
                          ${concatStringsSep "\n      " duplicateFiles}
                  '';
                }
                {
                  assertion = duplicateDirs == [ ];
                  message = ''
                    environment.persistence:
                        The following directories were specified two or more
                        times:
                          ${concatStringsSep "\n      " duplicateDirs}
                  '';
                }
                {
                  assertion = !(sortedDirs ? cycle);
                  message =
                    let
                      showChain = sep: concatMapStringsSep sep (dir: "'${dir.source}:${dir.destination}'");
                      dummyDir = { source = "<none>"; destination = "<none>"; };
                      cycle = showChain " -> " (sortedDirs.cycle or [ dummyDir ]);
                      loops = showChain ", " (sortedDirs.loops or [ dummyDir ]);
                    in
                    ''
                      environment.persistence:
                          Unable to topologically sort persistent storage source and destination directories (directories shown below as '<source>:<destination>'):

                          Persistent storage directory dependency path ${cycle} loops to ${loops}.

                          This can happen when the source path of one directory is a prefix of the source path of a second, and the destination path of the second directory is a prefix of the destination path of the first.

                          Issues like these prevent the 'environment.persistence' module from creating source and destination directories and setting their permissions in a stable and consistent order.
                    '';
                }
                {
                  assertion = recursive == [ ];
                  message = ''
                    environment.persistence:
                        Recursive persistent storage paths are not supported.
                          ${concatMapStringsSep "\n" (loop: ''
                          Destination path '${loop.destination}' for source '${loop.source}' is under persistent storage path '${loop.persistentStoragePath}'
                          '') recursive}
                  '';
                }
              ];

            warnings =
              let
                usersWithoutUid = attrNames (filterAttrs (_n: u: u.uid == null) config.users.users);
                groupsWithoutGid = attrNames (filterAttrs (_n: g: g.gid == null) config.users.groups);
                varLibNixosPersistent =
                  let
                    varDirs = parentsOf "/var/lib/nixos" ++ [ "/var/lib/nixos" ];
                    persistedDirs = catAttrs "destination" directories;
                    mountedDirs = catAttrs "mountPoint" (attrValues config.fileSystems);
                    persistedVarDirs = intersectLists varDirs persistedDirs;
                    mountedVarDirs = intersectLists varDirs mountedDirs;
                  in
                  persistedVarDirs != [ ] || mountedVarDirs != [ ];
              in
              mkIf (any id allPersistentStoragePaths.enableWarnings)
                (mkMerge [
                  (mkIf (!varLibNixosPersistent && (usersWithoutUid != [ ] || groupsWithoutGid != [ ])) [
                    ''
                      environment.persistence:
                          Neither /var/lib/nixos nor any of its parents are
                          persisted. This means all users/groups without
                          specified uids/gids will have them reassigned on
                          reboot.
                          ${optionalString (usersWithoutUid != [ ]) ''
                          The following users are missing a uid:
                                ${concatStringsSep "\n      " usersWithoutUid}
                          ''}
                          ${optionalString (groupsWithoutGid != [ ]) ''
                          The following groups are missing a gid:
                                ${concatStringsSep "\n      " groupsWithoutGid}
                          ''}
                    ''
                  ])
                ]);
          }
        ]))
    ];

}
