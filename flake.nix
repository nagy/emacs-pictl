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
  };

  outputs =
    inputs@{
      flake-parts,
      nixpkgs,
      treefmt-nix,
      ...
    }:
    # Modification date of the flake source as YYYY-MM-DD, folded into the
    # version string below.  A plain path import has no git metadata, so
    # fall back to the epoch instead of failing.
    let
      sourceInfo = inputs.self.sourceInfo or { };
      lastModifiedDate = sourceInfo.lastModifiedDate or "19700101000000";
      commitDate = "${builtins.substring 0 4 lastModifiedDate}-${
        builtins.substring 4 2 lastModifiedDate
      }-${builtins.substring 6 2 lastModifiedDate}";
    in
    flake-parts.lib.mkFlake { inherit inputs; } {
      # `nix fmt' formats the flake via treefmt; the module also adds
      # the `checks.treefmt' gate.
      imports = [ treefmt-nix.flakeModule ];

      # Emacs packages are pure Elisp: no ELF binaries, so one Linux
      # system is enough.  The package talks to Pi over a Linux abstract
      # socket, so darwin is out.
      systems = [ "x86_64-linux" ];

      perSystem =
        {
          pkgs,
          lib,
          config,
          ...
        }:
        let
          # The package stays overridable, so a consumer can swap the
          # Emacs, its package set, socat, or the source:
          #   inputs.pictl.packages.${system}.pictl.override {
          #     emacs = pkgs.emacs-nox;
          #   };
          pictl = lib.makeOverridable (
            {
              emacs ? pkgs.emacs,
              emacsPackages ? emacs.pkgs,
              socat ? pkgs.socat,
              version ? "0.1.0-unstable-${commitDate}",
              src ? lib.cleanSource ./.,
            }:
            emacsPackages.melpaBuild {
              pname = "pictl";
              inherit version src;

              preferLocalBuild = true;

              # Emacs cannot address an abstract Unix socket: its
              # `make-network-process' copies the service string up to
              # the first NUL.  The package therefore runs socat.  Pin
              # the executable to its store path so the installed
              # package works without anything on $PATH.
              postPatch = ''
                substituteInPlace pictl.el \
                  --replace-fail '(defcustom pictl-socat-program "socat"' '(defcustom pictl-socat-program "${lib.getExe' socat "socat"}"'
              '';

              # Byte-compilation warnings fail the build.  Keep it on:
              # it is the cheapest lint the package will ever get.
              turnCompilationWarningToError = true;

              # The ERT suite covers the transport-independent helpers;
              # it never starts Pi or socat.
              doCheck = true;

              checkPhase = ''
                runHook preCheck

                # melpaBuild stages only the files matched by `files'
                # (root *.el by default), so the test tree is not in the
                # build directory.  Copy it back from the store.
                cp -r ${./test} ./test

                # printf repeats "-l %s" once per match.  failglob makes
                # an empty glob a shell error, so the || guard fires even
                # without `set -e'; restore the default right after.
                # The unquoted $test_args is intentional: the words must
                # split into -l <file> pairs.
                shopt -s failglob
                test_args=$(printf -- "-l %s " test/*-test.el) || { echo 'no tests matched test/*-test.el' >&2; exit 1; }
                shopt -u failglob
                emacs --batch -L . -L test \
                  --eval "(require 'package)" \
                  -f package-initialize \
                  $test_args \
                  -f ert-run-tests-batch-and-exit

                runHook postCheck
              '';

              nativeCheckInputs = [
                # Gives Emacs a writable HOME without a shared $TMPDIR.
                pkgs.writableTmpDirAsHomeHook
              ];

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
                platforms = lib.platforms.linux;
              };
            }
          ) { };
        in
        {
          packages.pictl = pictl;
          packages.default = config.packages.pictl;

          checks = {
            # melpaBuild byte-compiles with warnings as errors and the
            # checkPhase runs the ERT suite.
            default = config.packages.pictl;

            # checkdoc + package-lint over the package and its tests:
            # catch what byte-compilation cannot.
            lint =
              pkgs.runCommandLocal "pictl-lint"
                {
                  nativeBuildInputs = [
                    (pkgs.emacsPackages.emacsWithPackages (p: [ p.package-lint ]))
                    # Gives the builder a writable HOME.
                    pkgs.writableTmpDirAsHomeHook
                  ];
                  src = config.packages.pictl.src;
                  meta.description = "checkdoc and package-lint for pictl.el and its tests";
                }
                ''
                  # `src' may be pre-filtered, so copy the whole tree
                  # instead of assuming what melpaBuild staged.
                  cp -r "$src"/. .
                  # package-lint-main-file keeps package-lint from treating
                  # each test file as its own package.
                  emacs --batch -l package-lint \
                    --eval '(setq package-lint-main-file "pictl.el")' \
                    -f package-lint-batch-and-exit \
                    *.el test/*.el
                  # checkdoc always exits zero; gate on its output instead.
                  lint_log=$(emacs --batch -l checkdoc \
                    --eval '(setq checkdoc-arguments-in-order-flag t)' \
                    --eval '(mapc (lambda (f) (checkdoc-file f)) command-line-args-left)' \
                    *.el test/*.el 2>&1)
                  if [ -n "$lint_log" ]; then printf '%s\n' "$lint_log"; exit 1; fi
                  touch $out
                '';
          };

          devShells.default = pkgs.mkShell {
            packages = [
              pkgs.emacs
              # The runtime bridge; also needed for interactive testing.
              pkgs.socat
              config.treefmt.build.wrapper
            ];
          };

          # treefmt-nix has no Elisp formatter, so this formats the flake
          # itself.
          treefmt = {
            projectRootFile = "flake.nix";
            programs.nixfmt.enable = true;
          };
        };
    };
}
