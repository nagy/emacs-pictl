# AGENTS.md — emacs-pictl

## Purpose

`pictl.el`: Emacs Lisp client for the `pictl` control socket of a running Pi TUI.
It edits and submits the Pi prompt draft, lists and answers extension dialogs, and exposes
dialog events through a hook.
Emacs 30.1 or newer.
License: AGPL-3.0-or-later.

## Layout

- `pictl.el` — transport, JSON protocol, commands, and the event hook.
- `test/pictl-test.el` — ERT suite for socket resolution, request encoding, response dispatch, and
  event hooks.
- `flake.nix` — `nagy.emacs` config of `github:nagy/common`, which supplies `melpaBuild`, the ERT
  run, the lint gate and the dev shell; plus `checks.default`. It states nothing about the package itself: version, description,
  licence, homepage and maintainers come from the header of `pictl.el`, the socat pin is the
  `;; NIX-EMACS-PROGRAM:` annotation next to its defcustom, and the long prose is the file's
  Commentary.
- `README.org` — user documentation.

## Build and test

`nix flake check` builds `checks.default` (the package, whose `doCheck` runs `test/*-test.el`),
`checks.lint` (package-lint and checkdoc), and `checks.treefmt`.

- `nix flake check` — the gate. Run it before you finish.
- `nix build` — the package only; `melpaBuild` runs the ERT suite.
- `nix fmt` — treefmt and nixfmt. Never run the formatters standalone.
- `nix develop` — Emacs, socat, and treefmt for interactive testing. socat is on `PATH` because of
  the annotation, not because of an `extraPackages` entry.
- Ad-hoc suite: `emacs --batch -L . -L test -l test/pictl-test.el -f ert-run-tests-batch-and-exit`.

## Architecture

A command calls `pictl--request`, which writes one JSON line and waits for the response with a
matching `id`.
The process filter splits lines; responses fill a pending cell, and events go to
`pictl-event-functions`.

### Transport

Pi binds an abstract Unix socket.
Emacs cannot address the abstract namespace: `make-network-process` copies `:service` up to the
first NUL.
Emacs bug #23068 asks for abstract socket support:
https://lists.gnu.org/archive/html/bug-gnu-emacs/2016-03/msg00898.html.
For an abstract name the package starts `socat - ABSTRACT-CONNECT:<name>` and uses its stdio as the
socket.
A value that starts with `/` is a filesystem path and uses `make-network-process :family 'local`.
The Nix build substitutes `pictl-socat-program` with the `pkgs.socat` store path; the
`;; NIX-EMACS-PROGRAM: pictl-socat-program socat` line above the defcustom is what asks for it.

### Protocol

One JSON object per line.
Requests carry `id`, `op`, and operation fields.
Responses echo `id` and `op` and carry `ok`; an error carries `code` and `message`.
Events carry `event`: `snapshot`, `dialog.open`, or `dialog.close`.

### State

`pictl--process` is the live process, `pictl--socket` the value it was started for,
`pictl--pending` an alist of request cells, and `pictl--buffer` the unparsed tail.
A socket change disconnects and reconnects on the next request.

## Rules

- Never silence a byte-compile warning. Fix it.
- Keep the full AGPL-3.0-or-later header in every `.el` file.
- The process filter must never signal: catch parse and hook errors, or one bad line stops the
  connection.
- Keep one connection per socket value. Compare `pictl--socket` before reusing `pictl--process`.
- Strip one leading `@` from an abstract name and accept only `[A-Za-z0-9_.-]+`; a value starting
  with `/` is a path. Reject anything else with `user-error`.
- Signal `pictl-error` for an error response, a closed connection, or a timeout. Never return a
  partial response alist.
- JSON false is `:json-false`; nil encodes as null. Confirm answers and parsed false values use
  `:json-false`.
- Keep the `;; NIX-EMACS-PROGRAM: pictl-socat-program socat` line directly above that defcustom, and
  keep its default a literal string. Without the line the packaged command is whatever `$PATH`
  finds at runtime; with a default the build cannot read, evaluation fails.
- Keep the `;; SPDX-License-Identifier: AGPL-3.0-or-later` header: `meta.license` is read from it.
  `URL:`, `Version:` and `Maintainer:` are where `meta` comes from, and a missing `Version:` or an
  address that nixpkgs does not know stops the build.
- Tests stay transport-independent: no Pi process, no socat, no network.
- Do not require Magit, Projectile, or any third-party Elisp. The package uses Emacs built-ins and
  socat only.

## Conventions

- Prefix public names with `pictl-` and private names with `pictl--`.
- Docstrings: imperative first line for functions, noun phrase for variables, `When non-nil, ...`
  for flags. Keep the first line under 80 columns.
- A command that changes the draft prints one short `message`; a library function returns the
  response alist.
- Event hooks receive the parsed alist. Do not assume more than `event`; inspect the payload.
- Keep event hooks fast. They run inside the process filter; defer blocking work with
  `run-at-time`.
- Use `json-encode` and `json-parse-string`; no third-party JSON library.

## Open work

- Add a dialog UI on `dialog.open` (minibuffer or `tabulated-list`).
- Add a friendly rpiv `answers` command; `pictl-answer-dialog` currently takes a raw JSON value for
  custom dialogs.
- Add instance discovery for several Pi sessions.
- Add a transient or minor-mode keymap for the commands.
- Add direct filesystem-socket support to the Pi extension only if Emacs needs it; today socat is
  the bridge.

## Workflow

- Commit messages: imperative subject, 72 columns or less.
- Commit `flake.lock`; do not edit it by hand.
