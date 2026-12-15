# AGENTS.md — emacs-pictl

## Purpose

`pictl.el` is an Emacs Lisp client for a running Pi coding agent: it drives the `pictl` control
socket of Pi's TUI and Pi's own `--mode rpc`, starts Pi, edits and submits the prompt draft,
answers extension dialogs, and prints each session's events as a table.
Emacs 31.1 or newer. License: AGPL-3.0-or-later.
`README.org` is the user manual: the wire protocol, the session-file format and the table keys.

## Layout

- `pictl.el` — the whole package.
- `test/pictl-test.el` — ERT suite.
- `flake.nix` — package build, checks, dev shell and formatter.
- `README.org` — user documentation.

## Build and test

- `nix flake check` — the gate. Run it before you finish.
- Fast loop, with `github:nagy/emacs-list-mode` checked out beside this repository:
  `emacs --batch -L . -L test -L ../emacs-list-mode -l test/pictl-test.el -f
  ert-run-tests-batch-and-exit`
- `nix fmt` — the formatter. Never run treefmt or nixfmt alone.
- `nix build` — the package only.
- `nix develop` — Emacs, socat and treefmt for interactive work.

## Architecture

A command calls `pictl--request`, which writes one JSON line and waits for the reply that carries
the same `id`. The process filter splits lines into replies, which fill a pending cell, and events,
which join the session log and then run `pictl-event-functions`.

### Transport

Emacs cannot open an abstract Unix socket: `make-network-process` copies `:service` up to the first
NUL, and Emacs bug #23068 asks for the support that is missing. So an abstract name runs
`socat - ABSTRACT-CONNECT:<name>` and uses its stdio, while a value that starts with `/` is a
filesystem path that connects directly.
An RPC instance is a pipe to the command that `pictl-start-rpc` ran, so Emacs owns the child and
the transport is also the launcher.

### State

`pictl--instances` is the only global. A `pictl-session` outlives the transport that reached Pi,
and its log is chronological, oldest first, whether it is live or read from a file.

### Presentation

A view folds a session into a sequence of `pictl-event`, and `pictl-session-mode` is a `list-mode`
table over those rows, so no adapter stands between the log and the table.  Event completion and
the table share one `list-collection` from `list-mode-collection`, whose rows come from the same
view helper and whose opener shows the session table.

## Rules

- Never silence a byte-compile warning. Fix it.
- Keep the AGPL-3.0-or-later header, including the `;; SPDX-License-Identifier` line, in every
  `.el` file: `meta.license` is read from that line.
- Keep the process filter from signalling: catch parse and hook errors, or one bad line stops the
  connection.
- Keep one session per identity: `pictl-start` refuses a socket and `pictl-start-rpc` a label that
  a live instance already owns, and both revive a session whose instance went away.
- Never register a session that `pictl-session-read` returned: `pictl--sessions` names the sessions
  this Emacs started, and a file session has no instance.
- Keep per-instance state in the struct, never in process properties. The only property on a
  process is `pictl--instance`, the back-pointer. Release a buffer that a transport left behind in
  `pictl--sentinel`, which also runs on `delete-process`.
- Kill the launcher in `pictl--sentinel` when an established transport dies. A transport that never
  delivered a protocol line is a failed connect: leave the instance registered and the launcher
  running, so the next request retries.
- Detect a reply by `type` `response`, never by a stray `id`: RPC's `bash_execution_update` repeats
  the id of the command that started it and must stay an event.
- Never send `extension_ui_response` through `pictl--request`: Pi answers it with nothing.
  `pictl--rpc-answer` writes the line and logs the close itself.
- Name the socket explicitly. Never read `PICTL_SOCKET` or another environment variable, never pick
  a default socket, never scan for listeners: the caller that started Pi knows the name. The
  package only binds that variable around the `pictl-start-function` call, which stays a function
  of no arguments that may return nothing.
- An RPC child belongs to Emacs: bind the `default-directory` that `pictl-start-rpc` captured
  around its `make-process`, and send stdin EOF in `pictl-stop` before killing it.
- JSON false is `:json-false`; nil encodes as null.
- Keep the `;; NIX-EMACS-PROGRAM:` line directly above `pictl-socat-program` and its default a
  literal string; the build replaces that default with the socat store path.
- Keep `checks.default` in `flake.nix`: it is what runs the ERT suite in the gate. The tests stay
  transport-independent, with no Pi, no socat and no network.
- Keep a view a pure transformation of a session into a sequence of `pictl-event`: a folded row may
  be a new event, but it answers the `pictl-event` row methods, so no adapter type and no second
  row protocol appears.
- Keep `pictl-list-events` on the raw log and `pictl-list-conversation` on the folded view, keep
  `turn` out of the fold, and keep the start event as the `key` of a folded row with `key` out of
  the event map: a reprint finds the row by that key.
- Keep event completion and the session tables on one `list-collection`: `pictl-display-event`,
  `pictl-list-events`, `pictl-list-conversation` and `pictl-list-session-file` share its rows,
  row visit and table opener.
- Keep event candidate labels distinct by their position in the view, because equal-looking events
  can share one session.
- `list-mode` (including `list-mode-collection`) is the only third-party Elisp and `json.el` the
  only JSON library; do not add another package.

## Conventions

- Prefix public names with `pictl-` and private names with `pictl--`.
- Docstrings: imperative first line for a function, noun phrase for a variable, `When non-nil, ...`
  for a flag. Keep the first line under 80 columns.
- Give every public function that talks to Pi the instance as its first argument, and read it in the
  interactive form with `pictl--read-instance`.
- Reject a value that is not a `pictl-instance` with `pictl-instance-p` instead of writing to a
  process.
- Gate a command that needs one protocol with `pictl--require-socket` or `pictl--require-rpc`.
- A command that changes the draft prints one short `message`; a library function returns the
  response alist.
- Keep an event hook fast, because it runs inside the process filter, and defer blocking work with
  `run-at-time`.

## Open work

- Add `pictl-session-directory` and `pictl-session-files` to encode a working directory to Pi's
  session directory name and list its files; `pictl-session-read` takes one path today. Keep it off
  `subagent-artifacts/`, whose transcripts carry `recordType` and no `type`.
- Resolve the tree of a session file: `parentId` makes the log a tree and `context_edit` replaces
  the content of an earlier entry, so a `pictl-session-thread` would walk from the leaf to the root
  and apply the edits.
- Link a live session to its file, once a `snapshot` event carries the session id, so the log of a
  running Pi can be read back from disk.
- Add a dialog UI on `dialog.open`, in the minibuffer or as a second table.
- Add a friendly rpiv `answers` command; `pictl-answer-dialog` takes a raw JSON value for a custom
  dialog today.
- Add a transient or minor-mode keymap for the commands.
- Teach the Pi extension to bind a filesystem socket only if Emacs ever needs one; an abstract name
  goes through socat today.

## Workflow

- Commit messages: imperative subject, 72 columns or less.
- Commit `flake.lock`; do not edit it by hand.
