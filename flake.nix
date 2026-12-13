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
        {
          config,
          pkgs,
          system,
          ...
        }:
        {
          nagy.emacs = {
            enable = true;
            src = ./.;
            name = "pictl";
            # Socat is not listed here: the `;; NIX-EMACS-PROGRAM:' annotation
            # above its defcustom in pictl.el makes the build substitute the
            # store path.

            # The `Package-Requires' header names list-mode, so the package
            # has to be on the load path of the build, the ERT run and the
            # lint gate.
            packageRequires = [ inputs.emacs-list-mode.packages.${system}.default ];

            # `RET' opens a JSON payload in `json-ts-mode', which needs the
            # tree-sitter JSON grammar.  The Emacs wrapper links a grammar's
            # `lib' and puts it on `treesit-extra-load-path', so the ERT run
            # and the dev shell find it; a user installs the grammar beside
            # this package the same way.
            buildRequires = [
              (pkgs.emacsPackages.treesit-grammars.with-grammars (grammars: [ grammars.tree-sitter-json ]))
            ];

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
