{
  description = "Control a running Pi TUI from Emacs";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    flake-parts.url = "github:hercules-ci/flake-parts";
    treefmt-nix = {
      url = "github:numtide/treefmt-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # The house Emacs package build, ERT run, lint gate and formatter.
    common.url = "github:nagy/common";
    # The table library that `pictl-session-mode' derives from.  It is not
    # in nixpkgs, so the package comes from its own flake; nixpkgs and the
    # house part follow ours, so both packages are built by one Emacs.
    emacs-list-mode = {
      url = "github:nagy/emacs-list-mode";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.common.follows = "common";
    };
  };

  outputs =
    inputs@{
      flake-parts,
      treefmt-nix,
      common,
      ...
    }:
    flake-parts.lib.mkFlake { inherit inputs; } {
      imports = [
        treefmt-nix.flakeModule
        common.flakeModules.treefmt
        common.flakeModules.emacs
      ];

      systems = [ "x86_64-linux" ];

      perSystem =
        { config, system, ... }:
        {
          nagy.emacs = {
            enable = true;
            src = ./.;
            name = "pictl";
            # The `Package-Requires' header names list-mode, so the package
            # has to be on the load path of the build, the ERT run and the
            # lint gate.
            packageRequires = [ inputs.emacs-list-mode.packages.${system}.default ];

            # list-mode is not in any archive that the lint gate can read, so
            # package-lint calls the header's dependency uninstallable until
            # `package-initialize' has stubbed the archive entry.
            lint.extraEval = [
              ''
                (advice-add 'package-initialize :after
                            (lambda (&rest _)
                              (push (cons 'list-mode
                                          (list (package-desc-create
                                                 :name 'list-mode
                                                 :version '(0 1 0))))
                                    package-alist)))
              ''
            ];
          };

          # The Emacs part runs ERT inside the package build, so keep the
          # package under `nix flake check' for the suite to stay in the gate.
          checks.default = config.packages.pictl;
        };
    };
}
