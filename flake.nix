{
  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-unstable";
    home-manager.url = "github:nix-community/home-manager";
    home-manager.inputs.nixpkgs.follows = "nixpkgs";
  };

  outputs = { self, nixpkgs, home-manager }:
    let
      inherit (nixpkgs) lib;
      forAllSystems = lib.genAttrs lib.systems.flakeExposed;
    in
    {
      lib = import ./lib.nix { inherit lib; };

      nixosModules.default = self.nixosModules.impermanence;
      nixosModules.impermanence = import ./nixos.nix;

      # Deprecated
      homeManagerModules.default = self.homeManagerModules.impermanence;
      homeManagerModules.impermanence = {
        assertions = [
          {
            assertion = false;
            message = ''
              home.persistence: The Home Manager flake outputs are deprecated!

                The Home Manager module will be automatically imported by the NixOS
                module. Please remove any manual imports.

                See https://github.com/nix-community/impermanence?tab=readme-ov-file#home-manager
                for updated usage instructions.
            '';
          }
        ];
      };
      nixosModule = self.nixosModules.impermanence;
      nixosModules.home-manager.impermanence = self.homeManagerModules.impermanence;

      devShells = forAllSystems
        (system:
          let
            pkgs = nixpkgs.legacyPackages.${system};
          in
          {
            default =
              pkgs.mkShell {
                packages = [
                  pkgs.nixpkgs-fmt
                ];
              };
          }
        );

      checks = forAllSystems
        (system:
          let
            pkgs = nixpkgs.legacyPackages.${system};
            importCheck = test:
              import test {
                inherit nixpkgs system;
                modules = [ self.nixosModule ];
              };
            mkTest = { name, configuration }:
              pkgs.testers.runNixOSTest {
                inherit name;
                nodes = {
                  persistence =
                    { ... }:
                    {
                      virtualisation.diskImage = "./persistent.qcow2";
                      virtualisation.graphics = false;

                      boot.initrd.verbose = true;

                      imports = [
                        self.nixosModule
                        configuration
                      ];

                      services.openssh.enable = true;

                      users.users.bird = {
                        isNormalUser = true;
                        uid = 1000;
                      };

                      users.users.fish = {
                        isNormalUser = true;
                        uid = 1001;
                      };

                      virtualisation.fileSystems = {
                        "/" = {
                          fsType = lib.mkForce "tmpfs";
                          device = lib.mkForce "none";
                          neededForBoot = true;
                        };
                        "/home" = {
                          fsType = lib.mkForce "tmpfs";
                          device = lib.mkForce "none";
                          neededForBoot = true;
                        };
                        "/persistent" = {
                          device = "/dev/vda";
                          fsType = "ext4";
                          neededForBoot = true;
                        };
                      };

                      environment.persistence.main = {
                        persistentStoragePath = "/persistent";
                        enableDebugging = true;
                        files = [
                          "/etc/machine-id"
                          "/etc/ssh/ssh_host_ed25519_key"
                          { file = "/etc/ssh/ssh_host_ed25519_key.pub"; method = "symlink"; }
                          "/etc/ssh/ssh_host_rsa_key"
                          "/etc/ssh/ssh_host_rsa_key.pub"
                        ];
                        directories = [
                          { directory = "/etc/nixos"; mode = "0700"; user = "bird"; group = "users"; }
                          "/var/log"
                          "/var/lib/bluetooth"
                          "/var/lib/nixos"
                          "/var/lib/systemd/coredump"
                          "/etc/NetworkManager/system-connections"
                        ];
                      };
                    };
                };

                testScript = { nodes, ... }:
                  let
                    nixos = nodes.persistence.environment.persistence.main;
                    nixos-users = nodes.persistence.environment.persistence.main.users.bird or { };
                    home-manager = nodes.persistence.home-manager.users.bird.home.persistence.main or { };
                    main = lib.zipAttrsWith
                      (name: values:
                        if lib.elem name [ "files" "directories" "hierarchy" ] then
                          lib.concatMap lib.attrValues (lib.flatten values)
                        else
                          lib.flatten values)
                      [ nixos nixos-users home-manager ];
                  in
                  ''
                    persistence.start(allow_reboot=True)

                    persistence.wait_for_unit("sshd.service")

                    persistence.succeed("echo potato > '/home/bird/.config/persistence_test'")

                    ${lib.concatMapStrings (file:
                      let
                        targetFile = file.source;
                      in ''
                        persistence.wait_for_file("${targetFile}", 1)
                        persistence.succeed("diff ${targetFile} ${file.destination}")
                      '')
                      main.files}

                    ${lib.concatMapStrings (dir:
                      let
                        targetDir = dir.source;
                        group =
                          if dir.group == null then
                            nodes.persistence.users.users.${dir.user}.group
                          else
                            dir.group;
                      in ''
                        persistence.wait_for_file("${targetDir}", 1)
                        persistence.succeed("diff <(stat -c '%Hd %Ld %i' ${targetDir}) <(stat -c '%Hd %Ld %i' ${dir.destination})")
                        persistence.succeed("test ${dir.user} = $(stat -c %U ${targetDir})")
                        persistence.succeed("test ${group} = $(stat -c %G ${targetDir})")
                        persistence.succeed("test ${dir.mode} = $(stat -c %#01a ${targetDir})")
                        ${lib.concatMapStrings (parent:
                          let
                            user = if dir.home != null then "bird" else "root";
                            group = if dir.home != null then "users" else "root";
                            parentDir =
                              if dir.home != null then
                                self.lib.concatPaths [ dir.home parent ]
                              else
                                parent;
                            persistentParentDir = self.lib.concatPaths [ dir.persistentStoragePath parentDir ];
                          in ''
                            persistence.succeed("test ${user} = $(stat -c %U ${parentDir})")
                            persistence.succeed("test ${group} = $(stat -c %G ${parentDir})")
                            persistence.succeed("test ${user} = $(stat -c %U ${persistentParentDir})")
                          '')
                          (self.lib.parentsOf dir.directory)}
                      '')
                      main.directories}

                    persistence.reboot()

                    persistence.wait_for_console_text("reviving user .* with UID")

                    ${lib.concatMapStrings (file:
                      let
                        targetFile = file.source;
                      in ''
                        persistence.wait_for_file("${targetFile}", 1)
                        ${if file.method == "auto" then ''
                          persistence.succeed("diff <(stat -c '%Hd %Ld %i' ${targetFile}) <(stat -c '%Hd %Ld %i' ${file.destination})")
                        '' else ''
                          persistence.succeed("test ${targetFile} = $(readlink -f ${file.destination})")
                        ''}
                        persistence.succeed("diff ${targetFile} ${file.destination}")
                      '')
                      main.files}
                  '';
              };
          in
          {
            formatter = pkgs.callPackage
              ({ lib, runCommand, self }: runCommand "impermanence-flake-formatter-check"
                {
                  inherit self;
                  check = lib.getExe (self.formatter.${system}.override { checkMode = true; });
                } ''
                cd "$self" || exit
                "$check" || exit
                echo OK > "$out"
              '')
              {
                inherit self;
              };
            modules = importCheck ./tests/modules.nix;
            nixos-permissions = importCheck ./tests/nixos.nix;
            nixos = mkTest {
              name = "nixos-persistence";
              configuration = {
                environment.persistence.main.users.bird = {
                  directories = [
                    "Downloads"
                    "Music"
                    "Pictures"
                    "Documents"
                    "Videos"
                    ".local/share/subdir"
                    { directory = "owned/by/other/user"; user = "fish"; }
                  ];
                  files = [
                    ".config/persistence_test"
                  ];
                };
              };
            };
            home-manager = mkTest {
              name = "hm-persistence";
              configuration = { config, ... }:
                {
                  imports = [
                    home-manager.nixosModules.home-manager
                  ];

                  home-manager.sharedModules = [{ home.stateVersion = config.system.stateVersion; }];

                  home-manager.users.bird =
                    {
                      home.persistence.main = {
                        persistentStoragePath = "/persistent";
                        directories = [
                          "Downloads"
                          "Music"
                          "Pictures"
                          "Documents"
                          "Videos"
                          ".local/share/subdir"
                          { directory = "owned/by/other/user"; user = "fish"; }
                        ];
                        files = [
                          ".config/persistence_test"
                        ];
                      };
                    };

                  home-manager.users.fish =
                    {
                      home.file = {
                        "useless".text = ''
                          a useless file
                        '';
                      };
                    };
                };
            };
          }
        );

      formatter = forAllSystems (system:
        let
          formatterPkgs = lib.makeScope nixpkgs.legacyPackages.${system}.newScope (self:
            let
              inherit (self) callPackage;
            in
            {
              filterByMimeType = callPackage
                ({ file
                 , findutils
                 , lib
                 , writers
                 }: writers.writeBashBin "filter-by-mime-type"
                  {
                    makeWrapperArgs = [
                      "--prefix"
                      "PATH"
                      ":"
                      (lib.makeBinPath [ file findutils ])
                    ];
                  } ''
                  mime_type="''${1?missing require MIME type}"
                  shift &>/dev/null || :

                  xargs -0 "$@" -- file --mime-type --no-pad --print0 --print0 | while read -d $'\0' next; do
                    if [[ -z "''${file:-}" ]]; then
                      file="$next"
                    else
                      if [[ "$next" = "$mime_type" ]]; then
                        printf -- '%s\0' "$file"
                      fi
                      unset file
                    fi
                  done
                '')
                { };

              filterShellScripts = callPackage
                ({ filterByMimeType
                 , lib
                 , writers
                 }: writers.writeBashBin "filter-shell-scripts" ''
                  exec -a "$0" ${lib.getExe filterByMimeType} 'text/x-shellscript'
                '')
                { };

              filterTextFiles = callPackage
                ({ filterByMimeType
                 , lib
                 , writers
                 }: writers.writeBashBin "filter-text-files" ''
                  exec -a "$0" ${lib.getExe filterByMimeType} 'text/plain'
                '')
                { };

              formatter = callPackage
                ({ deadnix
                 , filterShellScripts
                 , filterTextFiles
                 , findutils
                 , nixpkgs-fmt
                 , shellcheck
                 , shfmt
                 , lib
                 , writers
                 , checkMode ? false
                 }: writers.writeBashBin "impermanence-flake-formatter"
                  {
                    makeWrapperArgs = [
                      "--prefix"
                      "PATH"
                      ":"
                      (lib.makeBinPath [ deadnix filterShellScripts filterTextFiles findutils nixpkgs-fmt shellcheck shfmt ])
                    ];
                  } ''
                  rc=0

                  if (( "$#" == 0 )); then
                    set -- .
                  fi

                  nix_expressions() {
                    find "$@" -type f -name '*.nix' -print0 | filter-text-files
                  }

                  shell_scripts() {
                    find "$@" -type f -print0 | filter-shell-scripts
                  }

                  declare -a failed=()

                  { nix_expressions | xargs -0 -- nixpkgs-fmt ${lib.optionalString checkMode "--check"} ; } || {
                    rc="$?"
                    failed+=(nixpkgs-fmt)
                  }

                  { nix_expressions | xargs -0 -- deadnix ${if checkMode then "--fail" else "--edit"} ; } || {
                      rc="$?"
                      failed+=('nixpkgs-fmt')
                  }

                  { shell_scripts | xargs -0 -- shfmt -i 4 ${if checkMode then "-d" else "-w"} ; } || {
                    rc="$?"
                    failed+=(shfmt)
                  }

                  ${lib.optionalString checkMode ''
                  { shell_scripts | xargs -0 -- shellcheck ; } || {
                      rc="$?"
                      failed+=('shellcheck')
                  }

                  if (( "''${#failed[@]}" > 0 )); then
                    printf 1>&2 -- 'FAIL: %s\n' "''${failed[@]}"
                  fi
                  ''}

                  exit "$rc"
                '')
                { };
            });
        in
        formatterPkgs.formatter);
    };
}
