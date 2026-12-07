# AGENTS.md — emacs-pictl

## Purpose

`pictl.el`: Emacs Lisp client for the `pictl` control socket of a running Pi TUI.
It starts Pi, edits and submits the Pi prompt draft, lists and answers extension dialogs, records
the events that Pi sends, and prints them as a table.
One Emacs can drive several Pi sessions: a session is a `pictl-session` struct that logs events and
holds the instance of the current connection, and every command takes that instance as its first
argument.
Emacs 31.1 or newer.
License: AGPL-3.0-or-later.

## Layout

- `pictl.el` — transport, JSON protocol, lifecycle, sessions and their event log, reading a
  session file, commands, the event hook, and the session table.
- `test/pictl-test.el` — ERT suite for socket resolution, request encoding, response dispatch,
  event hooks, instance and session state, the sequence and map methods, session files, the session
  table, and the start and stop lifecycle. A pipe process stands in for a transport, and a temporary
  `.jsonl` file stands in for Pi's log.
- `flake.nix` — `nagy.emacs` config of `github:nagy/common`, which supplies `melpaBuild`, the ERT
  run, the lint gate and the dev shell; plus `checks.default`. It states nothing about the package itself: version, description,
  licence, homepage and maintainers come from the header of `pictl.el`, the socat pin is the
  `;; NIX-EMACS-PROGRAM:` annotation next to its defcustom, and the long prose is the file's
  Commentary. The `emacs-list-mode` input supplies the one Elisp dependency, as `packageRequires`,
  and `lint.extraEval` stubs the archive entry that package-lint wants for it.
- `README.org` — user documentation.

## Build and test

`nix flake check` builds `checks.default` (the package, whose `doCheck` runs `test/*-test.el`),
`checks.lint` (package-lint and checkdoc), and `checks.treefmt`.

- `nix flake check` — the gate. Run it before you finish.
- `nix build` — the package only; `melpaBuild` runs the ERT suite.
- `nix fmt` — treefmt and nixfmt. Never run the formatters standalone.
- `nix develop` — Emacs, socat, and treefmt for interactive testing. socat is on `PATH` because of
  the annotation, not because of an `extraPackages` entry.
- Ad-hoc suite: `emacs --batch -L . -L test -L ../emacs-list-mode -l test/pictl-test.el -f
  ert-run-tests-batch-and-exit`, with `github:nagy/emacs-list-mode` checked out beside this
  repository.

## Architecture

A command calls `pictl--request` with an instance, which writes one JSON line and waits for the
response with a matching `id`.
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

An instance is a `pictl-instance` struct.
Its socket is named by whoever starts it: the package has no default socket and never reads one
from the environment, though it binds `PICTL_SOCKET` for the launcher.
The struct holds the socket, the process the launcher returned, the transport, whether that
transport has delivered a valid protocol line, the next request id, the unparsed tail, the pending
request cells, the last response that carried no request id, and the socat diagnostics buffer
together with the text saved from it.
The only thing kept on a process is the `pictl--instance` property, the back-pointer from the
transport to its struct; everything else lives in the struct.
`pictl-instances` returns a copy of the global registry `pictl--instances`, which holds the structs
that `pictl-start` created. Request ids are per instance and live in the struct, so
`pictl--instances` is the only global.

`pictl-start` normalizes the socket, refuses one that a registered instance already owns, calls
`pictl-start-function` inside `with-environment-variables`, and registers the struct.
The transport opens lazily, on the first request, in `pictl--transport`, which keeps it only while
it lives.
A transport counts as established only after it delivers a valid protocol line.
A connect attempt that never delivered is not a death: the sentinel saves the socat diagnostics,
kills the buffer, clears the transport slot, and leaves the instance registered and the launcher
running, so the next request tries again.
`pictl--transport` also detaches the back-pointer and releases the diagnostics buffer on its own
failure path.
The sentinel releases what a real transport death leaves behind: it reads the socat diagnostics into
the struct, kills the buffer, which no garbage collector would collect, kills the launcher process
that is still live, and reaps the instance from the registry, because nothing reconnects over a dead
socket.
A stale process never changes the current transport's state.
`delete-process` runs that sentinel too; `pictl-stop` closes the transport, kills the launcher
process and removes the instance.

`pictl--read-instance` picks the target of an interactive command: the only instance without
prompting, otherwise a prompt over the socket names.
With none it signals `user-error`, because nothing is discovered and nothing outside is adopted.

### Sessions and events

A session outlives the transports that reach Pi: the sentinel detaches a dead instance and the log
stays, and `pictl-start` on the same socket revives the session with a new instance.
Only `pictl-start` adds to `pictl--sessions`; `pictl-stop` removes from it.
An event is what the socket delivered, parsed, with the arrival time and the kind that Pi put in its
`event` field; it is logged before the hooks run, so a hook that prints a table finds the event
that woke it.
The log is chronological, oldest first, for both a socket and a file, so `seq-elt` counts from the
top and the table prints in reading order.
A session carries either a socket or a file, never both: `pictl-session-read` parses one `.jsonl`
file Pi wrote into the same struct, one event per line, with the line's `type` as the kind and its
`timestamp` as the time.
A file session has no instance and never enters `pictl--sessions`, which stays the list of sessions
this Emacs started; `pictl-session-key` returns the socket or the truename.
Reading a file is strict: a line that is not a JSON object with a `type` signals `pictl-error` with
its line number, and the missing file is a `user-error`.
`pictl-event-limit` bounds the live log only; a file is already bounded by its size.
`pictl-session-info` collects the header lines, `pictl-session-messages` picks the message entries,
and `pictl-message-role` and `pictl-message-text` read one entry without the caller walking the
content parts.
Both structures answer Emacs generic protocols rather than printing themselves: a session is a
`seqp` over its events and an event is a `mapp` over its fields, so a table mode consumes them
without an adapter layer.
The seq methods are `seq-elt`, `seq-length`, `seq-do`, `seq-subseq`, `seq-copy`, `seq-into-sequence`
and `seq-into`, which is the set that `seq.el` names for a new sequence type; everything else in
`seq.el` builds on them.
For a map, `map-do`, `map-elt`, `map-copy` and `mapp` are the ones to define, because `map-keys`,
`map-values`, `map-pairs`, `map-length`, `map-empty-p`, `map-contains-key` and `map-apply` answer
through `map-do`.

### Session table

`pictl-session-mode` derives from `list-mode`, and its rows are the `pictl-event` objects of the
session itself: `list-mode-set-rows` takes the session, because it is a `seqp`, and the row generics
are methods on `pictl-event`, so no adapter struct stands between the log and the table.
An event is a leaf, so `list-row-expanded`, `list-row-child-rows` and `list-row-expandable-p` answer
nil and the two setters ignore their value.
`pictl-session--columns` holds the three columns, and `pictl--event-detail` is the only place that
knows how a kind reads on one line: a message names its role and its text, a dialog names itself,
and any other kind prints its payload as one line of JSON.
One buffer per session, named by `pictl-session-key`, so a socket and a file never share one, and
`pictl-session-show` creates or updates the buffer that a second call finds.
`pictl-session-mode--follow` rides `pictl-event-functions` and reprints the buffer of the session
that received the event; it runs inside the process filter, so it finds that buffer by name and
touches nothing else.
A file session re-reads its log from `list-mode-refresh-function`, which `g` and `auto-revert-mode`
call; a live session prints the log that it already collects.
The bookmark record names the socket or the file, and the arrival time and kind of the row, which
are plain data that the bookmark file can print and read; a jump finds the session again and moves
point to the first row that carries that pair.
`list-mode` is in no ELPA archive, so the flake input `emacs-list-mode` provides it as
`packageRequires`, and `lint.extraEval` stubs the archive entry that package-lint insists on.

## Rules

- Never silence a byte-compile warning. Fix it.
- Keep the full AGPL-3.0-or-later header in every `.el` file.
- The process filter must never signal: catch parse and hook errors, or one bad line stops the
  connection.
- Keep one session per socket value: `pictl-start` refuses a socket that a live instance already
  owns, and revives a session whose instance went away.
- Keep the event log chronological, oldest first, and never register a session that
  `pictl-session-read` returned: `pictl--sessions` names the sessions this Emacs started, and
  `pictl-stop` removes from it. A file session has no instance.
- Keep per-instance state in the struct, never in process properties. The only property on a
  process is `pictl--instance`, the back-pointer to the struct. Release buffers and other
  non-collectable resources in `pictl--sentinel`, which also runs on `delete-process`. The
  registry `pictl--instances` is a global on purpose: only `pictl-start` adds to it, and every
  entry leaves when its transport dies or `pictl-stop` runs. A failed connect attempt reaps nothing.
- Kill the launcher in `pictl--sentinel` when an established transport dies: a tracked launcher
  process that outlives the instance would be unreachable from `pictl-instances`. A transport that
  never delivered a protocol line leaves the launcher running for a retry.
- Reject a value that is not a `pictl-instance` instead of writing to a process: `pictl-instance-p`
  is the test.
- Strip one leading `@` from an abstract name and accept only `[A-Za-z0-9_.-]+`; a value starting
  with `/` is a path. Check for the path before stripping `@`, so `@/` is not a path. Reject anything
  else with `user-error`.
- Name the socket explicitly. Never read `PICTL_SOCKET` or any other environment variable, never
  pick a default socket, and never scan for listeners: that variable configures the Pi side, and
  the caller that started Pi knows the name it gave it. The package only binds it, around the
  `pictl-start-function` call. A nil socket is a `user-error`.
- Keep `pictl-start-function` a function of no arguments, called inside
  `with-environment-variables`: that is what lets a user start an external terminal, which owns
  its child and cannot hand back a usable process. Accept that the launcher returns nothing.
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
- Tests stay transport-independent: no Pi process, no socat, no network. A pipe process stands in
  for a transport, a launcher is a `cl-letf' of `pictl-start-function`, and a session file is a
  temporary `.jsonl` file.
- `list-mode` is the one third-party library the package loads, and it is a hard dependency of the
  session table: the header names it, the flake provides it as `packageRequires`, and the lint gate
  stubs the archive entry that package-lint wants. Do not add Magit, Projectile, or any other
  third-party Elisp; everything else uses Emacs built-ins and socat.

## Conventions

- Prefix public names with `pictl-` and private names with `pictl--`.
- Docstrings: imperative first line for functions, noun phrase for variables, `When non-nil, ...`
  for flags. Keep the first line under 80 columns.
- A command that changes the draft prints one short `message`; a library function returns the
  response alist.
- Every public function that talks to Pi takes the instance as its first argument; an interactive
  form reads it with `pictl--read-instance`.
- Event hooks receive the parsed alist. Do not assume more than `event`, `pictl-instance` and
  `pictl-process`; inspect the payload.
- Keep event hooks fast. They run inside the process filter; defer blocking work with
  `run-at-time`.
- Use `json-encode` and `json-parse-string`; no third-party JSON library.

## Open work

- Add `pictl-session-directory` and `pictl-session-files`, which encode a working directory to
  Pi's session directory name and list its files.  `pictl-session-read` takes one path today, and a
  file picker is what would need the list.  Keep it off `subagent-artifacts/`: a subagent
  transcript is a different format, with `recordType` and no `type`.
- Resolve the tree of a session file: `parentId` makes the log a tree and `context_edit` replaces
  the content of an earlier entry, so the log is the history, not what the model saw.  A
  `pictl-session-thread` would walk from the leaf to the root and apply the edits.
- Link a live session to its file, once a `snapshot` event carries the session id, so the log of a
  running Pi can be read back from disk.
- Add a dialog UI on `dialog.open` (minibuffer or a second table).
- Add a friendly rpiv `answers` command; `pictl-answer-dialog` currently takes a raw JSON value for
  custom dialogs.
- Add a transient or minor-mode keymap for the commands.
- Add direct filesystem-socket support to the Pi extension only if Emacs needs it; today socat is
  the bridge.

## Workflow

- Commit messages: imperative subject, 72 columns or less.
- Commit `flake.lock`; do not edit it by hand.
