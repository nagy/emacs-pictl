{
  description = "Control a running Pi TUI from Emacs (Emacs package)";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    flake-parts.url = "github:hercules-ci/flake-parts";
    treefmt-nix = {
      url = "github:numtide/treefmt-nix";
      # One nixpkgs closure, no duplicates.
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

      # Emacs packages are pure Elisp: no ELF binaries, so one Linux system is
      # enough.  The package talks to Pi over a Linux abstract socket, so darwin
      # is out.
      systems = [ "x86_64-linux" ];

      perSystem =
        {
          config,
          lib,
          pkgs,
          ...
        }:
        {
          nagy.emacs = {
            enable = true;
            src = ./.;
            name = "pictl";

            # Emacs cannot address an abstract Unix socket: its
            # `make-network-process' copies the service string up to the first
            # NUL.  The package therefore runs socat.  Pin the executable to its
            # store path so the installed package works without anything on
            # $PATH.
            postPatch = ''
              substituteInPlace pictl.el \
                --replace-fail '(defcustom pictl-socat-program "socat"' '(defcustom pictl-socat-program "${lib.getExe' pkgs.socat "socat"}"'
            '';

            meta = {
              description = "Control a running Pi TUI from Emacs";
              longDescription = ''
                An Emacs client for pictl, the control socket of the Pi
                coding agent.  It sets, inserts and submits the Pi prompt
                draft, lists and answers extension dialogs, and exposes
                dialog events through a hook.

                Pi binds an abstract Unix socket.  Emacs cannot address the
                abstract namespace, so the package reaches the socket
                through socat, which the Nix build pins to its store path.
              '';
              # The license is declared in the file header.
              license = lib.licenses.agpl3Plus;
              homepage = "https://github.com/nagy/emacs-pictl";
              # flake-parts' `lib' is nixpkgs-lib, which has no maintainer
              # list; read it from the consumer's nixpkgs.
              maintainers = with pkgs.lib.maintainers; [ nagy ];
            };

            # The runtime bridge: needed to talk to a live Pi while developing.
            devShell.extraPackages = [ pkgs.socat ];
            devShell.isDefault = true;
          };

          # The Emacs part runs ERT inside the package build, so keep the
          # package under `nix flake check' for the suite to stay in the gate.
          checks.default = config.packages.pictl;
        };
    };
}
