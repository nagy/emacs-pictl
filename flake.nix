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
        { config, ... }:
        {
          nagy.emacs = {
            enable = true;
            src = ./.;
            name = "pictl";
          };

          # The Emacs part runs ERT inside the package build, so keep the
          # package under `nix flake check' for the suite to stay in the gate.
          checks.default = config.packages.pictl;
        };
    };
}
