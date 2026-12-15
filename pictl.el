;;; pictl.el --- Control a running Pi TUI -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Daniel Nagy

;; This file is free software: you can redistribute it and/or modify
;; it under the terms of the GNU Affero General Public License as
;; published by the Free Software Foundation, either version 3 of the
;; License, or (at your option) any later version.

;; This file is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU Affero General Public License for more details.

;; You should have received a copy of the GNU Affero General Public
;; License along with this file.  If not, see
;; <https://www.gnu.org/licenses/>.

;; Author: Daniel Nagy <danielnagy@posteo.de>
;; Maintainer: Daniel Nagy <danielnagy@posteo.de>
;; Version: 0.1.0
;; Keywords: tools, processes
;; Package-Requires: ((emacs "31.1") (list-mode "0.1.0"))
;; URL: https://github.com/nagy/emacs-pictl
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; Emacs client for pictl, the control socket of the Pi coding agent.
;; Emacs starts Pi itself, so that the name it gives the session is the
;; name it connects to.  `pictl-start-function' is yours to set: it
;; launches one Pi process, and `pictl-start' calls it with PICTL_SOCKET
;; bound to the socket name:
;;
;;   (setq pictl-start-function
;;         (lambda () (start-process "pi" nil "foot" "pi")))
;;   (pictl-start "main")
;;
;; A launcher may open an external terminal and return nothing: the
;; package never reads Pi's standard input or output, it speaks the line
;; protocol over the socket.  An instance is a `pictl-instance' struct,
;; the first argument of every command; `pictl-instances' lists them and
;; `pictl-stop' closes one, its socket and the process that was started.
;; Nothing is discovered and nothing outside is adopted.
;;
;; Emacs cannot address an abstract Unix socket directly: its
;; `make-network-process' copies the service string up to the first NUL.
;; Emacs bug #23068 asks for abstract socket support:
;; https://lists.gnu.org/archive/html/bug-gnu-emacs/2016-03/msg00898.html
;; The package therefore runs
;;
;;   socat - ABSTRACT-CONNECT:<name>
;;
;; and speaks the line protocol over socat's standard input and output.
;; Install socat, or let the Nix package pin it.  A socket value that
;; starts with "/" is a filesystem path and connects directly.
;;
;; `pictl-event-functions' receives every event the server sends, including
;; `dialog.open' and `dialog.close', with the instance under the
;; `pictl-instance' key and its transport under `pictl-process'.  A user
;; interface can build on that hook; the commands here cover the common
;; operations.
;;
;; The same commands also drive Pi's RPC mode, which needs no extension:
;; `pictl-start-rpc' runs a command such as
;;
;;   (pictl-start-rpc '("pi" "--mode" "rpc"))
;;
;; and speaks the line protocol over the command's standard input and
;; output.  Both protocols share one envelope -- `type', `success' and
;; `data' -- so a reply and an event read the same way from either
;; instance, and the log, the table and the hooks do not care which one
;; filled them.  An RPC instance has no draft: the editor commands signal
;; `user-error' there, and `pictl-prompt' sends a prompt instead.  An
;; extension dialog arrives as `extension_ui_request' and is logged as
;; `dialog.open', so `pictl-list-dialogs' and `pictl-answer-dialog' work
;; on both.
;;
;; `pictl-list-events' prints the events of a running session as a table in
;; `pictl-session-mode', and `pictl-list-session-file' does the same for a
;; `.jsonl' log that Pi wrote.  A row is one event, `RET' shows its payload,
;; and a live table reprints by itself when Pi sends an event.  The table is
;; a `list-mode' table, so it keeps its point across a reprint, sorts by a
;; column, and a bookmark names the socket or the file together with the row.
;; `pictl-list-conversation' prints the same log folded: a start, its
;; updates and its end are one row that updates in place, except a turn,
;; whose start and end stay apart.  The raw log keeps its own buffer.
;; `pictl-display-event' completes over the events of a running session
;; and shows the payload of one; the prompt and the event table share a
;; `list-collection' from `list-mode-collection'.

;;; Code:

(require 'bookmark)
(require 'cl-lib)
(require 'json)
(require 'list-mode)
(require 'list-mode-collection)
(require 'map)
(require 'seq)
(require 'subr-x)

(defgroup pictl nil
  "Control a running Pi TUI over the pictl socket."
  :group 'tools
  :prefix "pictl-")

;; The annotation below names the program for the Nix build, which replaces
;; the literal default with the store path of `pkgs.socat'.  Without it the
;; build finds whatever socat is on PATH at runtime, and a default that the
;; build cannot read fails evaluation, so keep both as they are.
;; NIX-EMACS-PROGRAM: pictl-socat-program socat
(defcustom pictl-socat-program "socat"
  "Socat executable used to reach an abstract socket.
The Nix build pins this to the store path of `pkgs.socat'; elsewhere,
install socat and leave the default."
  :type 'string)

(defcustom pictl-timeout 10
  "Seconds to wait for a pictl response."
  :type 'number)

(defcustom pictl-stop-grace 2
  "Seconds to let an RPC child settle before `pictl-stop' kills it.
Pi asks a client to close stdin and let it exit, and a run in progress
can outlive this grace; the process is killed then."
  :type 'number)

(defcustom pictl-start-function nil
  "Function that starts one Pi process.
It takes no arguments.  `pictl-start' calls it inside
`with-environment-variables', which binds PICTL_SOCKET to the socket the
session is being started for, so a launcher that passes its environment
on, such as a terminal emulator, tells Pi where to listen.

The function need not return anything, and a terminal launcher cannot:
the terminal owns the child process.  When it does return a process,
`pictl-stop' kills that process too.  Starting a shell command that
returns at once, such as `foot pi', leaves the terminal to itself; start
it detached from a process that stays, or stop the terminal yourself."
  :type '(choice (const :tag "Unset" nil)
                 function))

(defcustom pictl-event-functions nil
  "Functions called with each event alist from pictl.
Each function receives the parsed alist, which has at least a `type'
key, for example `dialog.open' or `message_update', a `pictl-instance'
key naming the session that sent it, and a `pictl-process' key naming
that session's transport.  Keep the hook quick: it runs inside the
process filter."
  :type 'hook)

(defcustom pictl-event-limit 1000
  "Number of events kept in the log of one session.
An event is one `snapshot', `dialog.open' or `dialog.close' that Pi sent,
and the log is what a table over the session prints.  Past this limit the
oldest events go.  A value of nil keeps every event, and the log of a long
session then grows without a bound."
  :type '(choice (const :tag "Unlimited" nil) integer))

(defcustom pictl-session-detail-width 120
  "Characters of an event detail that a session table prints.
The detail column takes the room that the other columns leave, and the
printer never truncates the last column, so a message of many lines would
push the time and the kind out of the window."
  :type 'natnum)

(defvar pictl--instances nil
  "Pi sessions started by this Emacs, newest first.
Every entry came from `pictl-start', which is why the registry can be a
global: nothing is adopted from outside.  An entry leaves the list when
its transport dies or `pictl-stop' runs.  Use `pictl-instances' to read
it.")

(defvar pictl--sessions nil
  "Pi sessions started by this Emacs, newest first.
A session outlives the transports that reach Pi: its log is still
worth reading once the socket is gone.  `pictl-start' adds to the list
and `pictl-stop' removes from it.  Use `pictl-sessions' to read it.")

(cl-defstruct (pictl-instance (:constructor pictl--make-instance)
                              (:copier nil))
  "One Pi session that this Emacs started.
SOCKET is the identity of the instance: the normalized abstract name or
filesystem path of its control socket, or the label of an RPC instance.
PROTOCOL is `socket' or `rpc'.  COMMAND is the list `pictl-start-rpc'
was given and is nil for a socket.  START-PROCESS is what
`pictl-start-function' returned when it returned a process.
PROCESS is the transport; it is nil until the first request opens it,
and only a live one is kept.  CONNECTED is non-nil once that transport
has delivered a valid protocol line.  SESSION is the `pictl-session'
that this connection belongs to and that logs its events.  NEXT-ID is
the last request id used on this instance.  DIALOGS is the alist of
dialogs that an RPC instance opened and has not answered, oldest first.
DIRECTORY is the `default-directory' of the buffer that started an RPC
instance, and nil for a socket, whose cwd belongs to its launcher.
BUFFER, PENDING, LAST-ERROR, STDERR-BUFFER and STDERR-TEXT belong to the
transport.  BUFFER holds the unparsed tail, PENDING an alist of request
id to a (ID . RESPONSE) cell, LAST-ERROR the last response that carried
no request id, STDERR-BUFFER the socat or Pi diagnostics and
STDERR-TEXT what the sentinel saved from that buffer before killing
it."
  socket
  (protocol 'socket)
  command
  directory
  start-process
  process
  connected
  session
  (next-id 0)
  buffer
  pending
  last-error
  dialogs
  stderr-buffer
  stderr-text)

(define-error 'pictl-error "Pictl error")

(defun pictl-rpc-instance-p (instance)
  "Return non-nil when INSTANCE is a handle that speaks Pi's RPC mode."
  (and (pictl-instance-p instance)
       (eq 'rpc (pictl-instance-protocol instance))))

;;; Sessions and their events

(cl-defstruct (pictl-event (:constructor pictl--make-event)
                           (:copier nil))
  "One event that a Pi session received.
KIND is the `event' string of the protocol, such as `snapshot' or
`dialog.open', or the `type' of a line read from a session file, such as
`message'.  TIME is `float-time' when the line arrived, or the line's
`timestamp' for a file, which is accurate to the second.  PAYLOAD is the
parsed alist as Pi sent it.  A folded row that `pictl-session-view'
builds for an open message carries the role and the text streamed so far
instead.  KEY is the value that the row of the event keeps across a
reprint, and nil makes the event itself that value.

An event is a map over the first three fields, so `map-elt' reads one
field by name and `map-keys' names them all."
  kind
  time
  payload
  key)

(cl-defstruct (pictl-session (:constructor pictl--make-session)
                             (:copier nil))
  "One Pi session, which outlives the transports that reach Pi.
SOCKET is the normalized abstract name or filesystem path of a live
session, and it is the identity of that session: two live sessions never
share one.  FILE is the `.jsonl' log that `pictl-session-read' parsed,
and a session has a socket or a file, never both.  INSTANCE is the
`pictl-instance' of the current connection, or nil while the first
request has not opened one, after the transport died, and always for a
session read from a file.  EVENTS is the log, oldest first, capped by
`pictl-event-limit' for a live session and never capped for a file.
INFO is the alist of header fields a file carried: `id', `version',
`cwd', the last `name', the last `model' and the last `thinking-level'.
It is nil for a live session.

A session is a sequence over its events, so `seq-do' walks the log and
`seq-filter' picks from it."
  socket
  file
  instance
  events
  info)

;; These seven methods are the set that `seq.el' names for a new sequence
;; type.  Every other seq function builds on them, so this is all a
;; `pictl-session' has to answer.
(cl-defmethod seqp ((_session pictl-session))
  "Return non-nil, because a session answers the other seq generics."
  t)

(cl-defmethod seq-elt ((session pictl-session) n)
  "Return the event of SESSION at N, counting the oldest first."
  (nth n (pictl-session-events session)))

(cl-defmethod seq-length ((session pictl-session))
  "Return the number of events in SESSION."
  (length (pictl-session-events session)))

(cl-defmethod seq-do (function (session pictl-session))
  "Call FUNCTION with each event of SESSION and return SESSION."
  (mapc function (pictl-session-events session))
  session)

(cl-defmethod seq-subseq ((session pictl-session) start &optional end)
  "Return the events of SESSION from START to END."
  (seq-subseq (pictl-session-events session) start end))

(cl-defmethod seq-copy ((session pictl-session))
  "Return a copy of SESSION whose log is a copy as well."
  (pictl--make-session
   :socket (pictl-session-socket session)
   :file (pictl-session-file session)
   :instance (pictl-session-instance session)
   :events (copy-sequence (pictl-session-events session))
   :info (copy-tree (pictl-session-info session))))

(cl-defmethod seq-into-sequence ((session pictl-session))
  "Return the events of SESSION as a list."
  (pictl-session-events session))

(cl-defmethod seq-into ((session pictl-session) type)
  "Return the events of SESSION as a sequence of TYPE."
  (seq-into (pictl-session-events session) type))

(defconst pictl-event--fields '(kind time payload)
  "The fields that a `pictl-event' answers as a map, in order.
KEY is not one of them: it is the identity that the row keeps across a
reprint, not part of what Pi sent.")

;; `map-keys', `map-values', `map-pairs', `map-length', `map-empty-p' and
;; `map-apply' answer through `map-do', so a map type defines `mapp',
;; `map-do', `map-elt' and `map-copy' and gets the rest for free.
(cl-defmethod mapp ((_event pictl-event))
  "Return non-nil, because an event answers the other map generics."
  t)

(cl-defmethod map-do (function (event pictl-event))
  "Call FUNCTION with each field of EVENT and return nil."
  (funcall function 'kind (pictl-event-kind event))
  (funcall function 'time (pictl-event-time event))
  (funcall function 'payload (pictl-event-payload event))
  nil)

(cl-defmethod map-elt ((event pictl-event) key &optional default _testfn)
  "Return the value that EVENT gives for KEY, or DEFAULT when it has none."
  (pcase key
    ('kind (pictl-event-kind event))
    ('time (pictl-event-time event))
    ('payload (pictl-event-payload event))
    (_ default)))

(cl-defmethod map-copy ((event pictl-event))
  "Return a copy of EVENT."
  (pictl--make-event :kind (pictl-event-kind event)
                     :time (pictl-event-time event)
                     :payload (pictl-event-payload event)
                     :key (pictl-event-key event)))

(cl-defmethod map-contains-key ((_event pictl-event) key &optional _testfn)
  "Return non-nil when EVENT has the field KEY."
  (and (memq key pictl-event--fields) t))

;;; Session files

(defun pictl-session-read (file)
  "Return the Pi session logged in FILE as a `pictl-session'.
FILE names one `.jsonl' file that Pi wrote.  The session is read, not
connected: it has no instance and is not in `pictl-sessions'.  Its log
holds one `pictl-event' per line, oldest first, whose kind is the line's
`type', such as `session', `message' or `model_change'.
Signal `user-error' when FILE cannot be read, and `pictl-error' when a
line is not a JSON object, naming the line number."
  (let ((path (expand-file-name file)))
    (unless (and (file-regular-p path)
                 (file-readable-p path))
      (user-error "Pictl: cannot read %s" path))
    (let ((session (pictl--make-session :file path))
          (events nil)
          (info nil)
          (number 0))
      (with-temp-buffer
        (insert-file-contents path)
        (goto-char (point-min))
        (while (< (point) (point-max))
          (let ((line (buffer-substring (line-beginning-position)
                                        (line-end-position))))
            (setq number (1+ number))
            (forward-line 1)
            (unless (string-blank-p line)
              (condition-case err
                  (let ((entry (pictl--parse-entry path number line)))
                    (push (pictl--make-event
                           :kind (alist-get 'type entry)
                           :time (pictl--entry-time entry)
                           :payload entry)
                          events)
                    (setq info (pictl--merge-info info entry)))
                (pictl-error
                 (signal (car err) (cdr err)))
                (error
                 (signal 'pictl-error
                         (list (format "Pictl: %s:%d: %s" path number
                                       (error-message-string err)))))))))
       (setf (pictl-session-events session) (nreverse events)
             (pictl-session-info session) (nreverse info))
       session))))

(defun pictl--parse-entry (path number line)
  "Return the Pi session entry of PATH at line NUMBER.
LINE is the text of that line.  Signal `pictl-error' when it is not a
JSON object with a `type'."
  (let ((entry (condition-case err
                   (json-parse-string line
                                      :object-type 'alist
                                      :array-type 'list
                                      :null-object nil
                                      :false-object :json-false)
                 (json-error
                  (signal 'pictl-error
                          (list (format "Pictl: %s:%d: %s" path number
                                        (error-message-string err))))))))
    (unless (and (consp entry)
                 (symbolp (car-safe (car entry)))
                 (stringp (alist-get 'type entry)))
      (signal 'pictl-error
              (list (format "Pictl: %s:%d: not a session entry"
                            path number))))
    entry))

(defun pictl--entry-time (entry)
  "Return the `timestamp' of ENTRY as `float-time', or nil.
The timestamp has millisecond precision and `date-to-time' drops the
fraction, which the log order does not depend on."
  (when-let* ((timestamp (alist-get 'timestamp entry)))
    (float-time (date-to-time timestamp))))

(defun pictl--merge-info (info entry)
  "Return INFO with what ENTRY says about the session header added.
The `session' line names the session, the last `model_change' wins, and
so does the last `thinking_level_change'.  The caller keeps the returned
alist, because a first header on a nil value builds a new one."
  (pcase (alist-get 'type entry)
    ("session"
     (setf (alist-get 'id info) (alist-get 'id entry)
           (alist-get 'version info) (alist-get 'version entry)
           (alist-get 'cwd info) (alist-get 'cwd entry)))
    ("session_info"
     (setf (alist-get 'name info) (alist-get 'name entry)))
    ("model_change"
     (setf (alist-get 'model info)
           (format "%s/%s" (alist-get 'provider entry)
                   (alist-get 'modelId entry))))
    ("thinking_level_change"
     (setf (alist-get 'thinking-level info) (alist-get 'thinkingLevel entry))))
  info)

(defun pictl-session-file-p (session)
  "Return non-nil when SESSION was read from a file rather than a socket."
  (and (pictl-session-file session) t))

(defun pictl-session-key (session)
  "Return the value that identifies SESSION.
That is its socket, or the truename of the file it was read from, so two
spellings of one log name one session."
  (if-let* ((file (pictl-session-file session)))
      (file-truename file)
    (pictl-session-socket session)))

(defun pictl-session-messages (session)
  "Return the messages of SESSION, oldest first.
Each element is the `message' entry that Pi wrote, which keeps the `id'
and `parentId' of the line; `pictl-message-role' and `pictl-message-text'
read one."
  (seq-keep (lambda (event)
              (when (equal "message" (pictl-event-kind event))
                (pictl-event-payload event)))
            session))

(defun pictl--message-body (message)
  "Return the `message' alist of MESSAGE.
MESSAGE is a `message' entry from a session log, or the message alist
inside one, and both are accepted so that either can be passed on."
  (or (alist-get 'message message) message))

(defun pictl-message-role (message)
  "Return the role of MESSAGE as the string Pi wrote.
That is \"user\", \"assistant\", \"toolResult\", \"system\" or
\"bashExecution\".  It stays a string, because a role from a file must not
intern a symbol for every spelling it happens to contain."
  (alist-get 'role (pictl--message-body message)))

(defun pictl-message-text (message)
  "Return the text of MESSAGE.
Its text parts are joined with newlines, and a `thinking' part and a
`toolCall' part carry no text and are skipped.  Content that is a plain
string is returned as it is, and a bash execution, which has no content,
gives its command and its output.  MESSAGE is a `message' entry from a
session log, or the message alist inside one."
  (let* ((body (pictl--message-body message))
         (content (alist-get 'content body)))
    (cond
     ((stringp content) content)
     ((consp content)
      (string-join
       (seq-keep (lambda (part)
                   (when (equal "text" (alist-get 'type part))
                     (alist-get 'text part)))
                 content)
       "\n"))
     ((equal "bashExecution" (alist-get 'role body))
      (string-join (seq-keep #'identity (list (alist-get 'command body)
                                              (alist-get 'output body)))
                   "\n"))
     (t ""))))

;;; Collapsed view

(cl-defstruct (pictl--event-group (:constructor pictl--make-event-group)
                                  (:copier nil))
  "One row of a collapsed session view.
An event that starts a lifecycle opens a group, its updates join the
group, and its end closes it.  STEM is the kind without its `_start',
`_update' or `_end' suffix, and nil for an event that stands alone.
START is the event that opened the group and keeps the row's position,
time and key.  LAST is the latest event of the group.  OPEN is non-nil
until the group sees its end.  TEXT is the text that an open message
streamed, newest chunk first, and THINKING is non-nil once it streamed
reasoning."
  stem
  start
  last
  open
  text
  thinking)

(defconst pictl--event-group-exempt '("turn" "summarization_retry_attempt")
  "Lifecycle stems that stay one row per event.
A turn names a boundary that a reader wants to see, so its start and its
end print as they are.  A summarization retry starts with
`summarization_retry_attempt_start' and ends with
`summarization_retry_finished', so folding it would leave the group open
forever.")

(defun pictl--event-lifecycle (event)
  "Return the lifecycle of EVENT as a cons of its stem and role.
The stem is the kind without its `_start', `_update' or `_end' suffix,
and the role is `start', `update' or `end' as a string.  The answer is
nil when the kind has no lifecycle, and also when its stem is in
`pictl--event-group-exempt'."
  (let ((kind (pictl-event-kind event)))
    (when (and (stringp kind)
               (string-match "\\`\\(.+\\)_\\(start\\|update\\|end\\)\\'" kind))
      (let ((stem (match-string 1 kind)))
        (unless (member stem pictl--event-group-exempt)
          (cons stem (match-string 2 kind)))))))

(defun pictl--event-key (event stem)
  "Return the key that pairs EVENT with an open group of STEM.
A tool execution carries a `toolCallId', so parallel calls pair one to
one; every other kind pairs with the open group of its stem."
  (list stem (alist-get 'toolCallId (pictl-event-payload event))))

(defun pictl--event-accumulate (group event)
  "Add to GROUP the text that EVENT streamed."
  (when-let* ((update (alist-get 'assistantMessageEvent
                                 (pictl-event-payload event))))
    (pcase (alist-get 'type update)
      ("text_delta"
       (push (alist-get 'delta update) (pictl--event-group-text group)))
      ((or "thinking_start" "thinking_delta")
       (setf (pictl--event-group-thinking group) t)))))

(defun pictl--event-group-text-string (group)
  "Return the text that GROUP streamed so far."
  (apply #'concat (reverse (pictl--event-group-text group))))

(defun pictl--event-group-payload (group)
  "Return the payload that the row of GROUP prints.
A closed group prints the payload of its end, which is the authoritative
one.  An open message prints its role and the text it streamed or already
carried, and any other open group prints the payload that opened it."
  (let ((payload (pictl-event-payload (pictl--event-group-start group))))
    (cond
     ((not (pictl--event-group-open group))
      (pictl-event-payload (pictl--event-group-last group)))
     ((equal "message" (pictl--event-group-stem group))
      (let* ((streamed (pictl--event-group-text-string group))
             (text (if (string-empty-p streamed)
                       (pictl-message-text payload)
                     streamed))
             (role (or (pictl-message-role payload) "assistant"))
             (shown (cond ((not (string-empty-p text)) text)
                          ((pictl--event-group-thinking group) "thinking…")
                          (t ""))))
        (list (cons 'type "message")
              (cons 'message
                    (list (cons 'role role)
                          (cons 'content
                                (list (list (cons 'type "text")
                                            (cons 'text shown)))))))))
     (t payload))))

(defun pictl--event-group-row (group)
  "Return the event row that GROUP prints."
  (let* ((start (pictl--event-group-start group))
         (stem (pictl--event-group-stem group)))
    (if (null stem)
        start
      (pictl--make-event :kind stem
                         :time (pictl-event-time start)
                         :payload (pictl--event-group-payload group)
                         :key start))))

(defun pictl--event-rows (events)
  "Return EVENTS folded into one row per lifecycle.
EVENTS is a sequence of `pictl-event', such as a `pictl-session'.  A
start, the updates that follow it and the end that closes it print as
one row at the position of the start.  An update whose start scrolled
out of a capped log opens the group again when its stem has an end in
the log.  A lifecycle whose end never arrives prints the payload that it
has.  Every other event, including a `turn', prints as the event
itself."
  (let ((groups nil)
        (open (make-hash-table :test #'equal))
        (paired (make-hash-table :test #'equal)))
    ;; A start can go over `pictl-event-limit' while its message is still
    ;; streaming.  Record which stems have an end in the log, so the first
    ;; update of such a stem can open the group again.
    (seq-do (lambda (event)
              (when-let* ((lifecycle (pictl--event-lifecycle event)))
                (when (equal (cdr lifecycle) "end")
                  (puthash (car lifecycle) t paired))))
            events)
    (seq-do
     (lambda (event)
       (let* ((lifecycle (pictl--event-lifecycle event))
              (stem (car lifecycle))
              (role (cdr lifecycle))
              (key (and stem (pictl--event-key event stem))))
         (cond
          ((null stem)
           (push (pictl--make-event-group :start event :last event) groups))
          ((equal role "start")
           (let ((group (pictl--make-event-group
                         :stem stem :start event :last event :open t)))
             (puthash key group open)
             (push group groups)))
          ((gethash key open)
           (let ((group (gethash key open)))
             (setf (pictl--event-group-last group) event)
             (pictl--event-accumulate group event)
             (when (equal role "end")
               (setf (pictl--event-group-open group) nil)
               (remhash key open))))
          ((and (equal role "update") (gethash stem paired))
           (let ((group (pictl--make-event-group
                         :stem stem :start event :last event :open t)))
             (puthash key group open)
             (pictl--event-accumulate group event)
             (push group groups)))
          (t
           (push (pictl--make-event-group :start event :last event)
                 groups)))))
     events)
    (mapcar #'pictl--event-group-row (nreverse groups))))

(defun pictl-session-view (session)
  "Return SESSION as one row per lifecycle.
A `*_start' event, the updates that follow it and its `*_end' collapse
into the row of the start, which a table updates while Pi streams.  A
tool execution pairs by `toolCallId', so parallel calls keep their own
rows.  `turn' keeps its start and end as two rows, and every other event
stays a row of its own."
  (pictl--event-rows session))

;;; Session table

(defconst pictl-session--columns
  [("Time" 8 t)
   ("Kind" 14 t :face font-lock-keyword-face)
   ("Detail" 0 nil)]
  "Columns of a session table.
The clock time is fixed width, so sorting it as text is chronological.
The detail column is flexible and takes the room that the other two
leave.")

(defvar-local pictl-session-mode--session nil
  "The `pictl-session' that the current session table prints.")

(defvar-local pictl-session-mode--view nil
  "View that the current session table prints.
nil prints every event of the log, and `conversation' prints one row per
lifecycle, as `pictl-session-view' folds it.")

(defvar-local pictl-session-mode--refresh-timer nil
  "Pending reprint of the current table buffer, or nil.")

(defun pictl--event-time-text (event)
  "Return the arrival time of EVENT as a clock time, or an empty string."
  (if-let* ((time (pictl-event-time event)))
      (format-time-string "%H:%M:%S" time)
    ""))

(defun pictl--one-line (text)
  "Return TEXT as one line, with every run of whitespace folded to a space."
  (string-trim (replace-regexp-in-string "[ \t\n\r\f]+" " " (or text ""))))

(defun pictl--event-detail (event)
  "Return the one-line detail of EVENT, cut to `pictl-session-detail-width'.
A `message' names its role and its text, a dialog names itself, and every
other kind prints its payload as one line of JSON, which the table shows
rather than hides when it does not know the shape."
  (let* ((payload (pictl-event-payload event))
         (detail
          (pcase (pictl-event-kind event)
            ("message"
             (let ((role (pictl-message-role payload))
                   (text (pictl--one-line (pictl-message-text payload))))
               (cond ((null role) text)
                     ((string-empty-p text) role)
                     (t (format "%s: %s" role text)))))
            ((or "dialog.open" "dialog.close")
             (let ((dialog (alist-get 'dialog payload)))
               (and (consp dialog)
                    (alist-get 'id dialog)
                    (pictl--dialog-label dialog))))
            ("agent"
             (if (assoc 'messages payload)
                 (let ((count (length (alist-get 'messages payload))))
                   (format "%d message%s" count (if (= count 1) "" "s")))
               "running"))
            ("tool_execution"
             (when-let* ((name (alist-get 'toolName payload)))
               (let ((failure (alist-get 'isError payload)))
                 (cond ((and failure (not (eq :json-false failure)))
                        (format "%s: error" name))
                       ((assoc 'result payload)
                        (format "%s: done" name))
                       (t name)))))
            ("turn_end"
             (let ((results (alist-get 'toolResults payload)))
               (if (consp results)
                   (let ((count (length results)))
                     (format "%d tool result%s" count
                             (if (= count 1) "" "s")))
                 "")))
            ("turn_start" "")
            (_ nil))))
    (truncate-string-to-width
     (or detail (and payload (pictl--one-line (json-encode payload))) "")
     pictl-session-detail-width nil nil "…")))

;; An event is a leaf row: it has no child rows and keeps no expansion
;; state, so the state generics answer nil and the setters ignore their
;; value.  `list-mode' asks for all of them, because a row type of a mode's
;; own answers the whole protocol, and the table prints the events of a
;; session as they are, with no adapter row around them.
(cl-defmethod list-row-key ((event pictl-event))
  "Return the identity that the row of EVENT keeps across a reprint.
That is KEY when the row stands for a lifecycle, and the event itself
otherwise."
  (or (pictl-event-key event) event))

(cl-defmethod list-row-cells ((event pictl-event) _columns)
  "Return the cells of the event row EVENT."
  (vector (pictl--event-time-text event)
          (or (pictl-event-kind event) "")
          (pictl--event-detail event)))

(cl-defmethod list-row-expanded ((_event pictl-event))
  "Return nil, because an event never shows child rows."
  nil)

(cl-defmethod (setf list-row-expanded) (_value (_event pictl-event))
  "Do nothing, because an event keeps no expansion state."
  nil)

(cl-defmethod list-row-child-rows ((_event pictl-event))
  "Return nil, because an event has no child rows."
  nil)

(cl-defmethod (setf list-row-child-rows) (_value (_event pictl-event))
  "Do nothing, because an event has no child rows to cache."
  nil)

(cl-defmethod list-row-expandable-p ((_event pictl-event))
  "Return nil, because an event has no child rows."
  nil)

(defun pictl--event-json-text (event)
  "Return the payload of EVENT as pretty-printed JSON."
  (with-temp-buffer
    (insert (json-encode (pictl-event-payload event)))
    (json-pretty-print (point-min) (point-max))
    (buffer-string)))

(defun pictl-event-show (event)
  "Show EVENT, with its payload, in a buffer of its own.
A message shows its text when it has one, and every other kind shows its
payload as JSON in `json-ts-mode', which needs the tree-sitter JSON
grammar.  The arrival time and the kind go in the header line, so the
body of a JSON buffer is the payload and nothing else."
  (unless (pictl-event-p event)
    (user-error "Pictl: no event given"))
  (with-current-buffer (get-buffer-create "*pictl-event*")
    (let* ((text (and (equal "message" (pictl-event-kind event))
                      (pictl-message-text (pictl-event-payload event))))
           (json (null text))
           (inhibit-read-only t))
      (erase-buffer)
      (insert (if json (pictl--event-json-text event) text))
      (if json
          (json-ts-mode)
        (special-mode))
      (when json
        (use-local-map (copy-keymap (current-local-map)))
        (keymap-set (current-local-map) "q" #'quit-window)
        (setq-local buffer-read-only t))
      (setq header-line-format
            (concat (pictl--event-time-text event)
                    "  "
                    (or (pictl-event-kind event) "")))
      (goto-char (point-min)))
    (display-buffer (current-buffer))))

(cl-defmethod list-row-visit ((event pictl-event))
  "Show the payload of EVENT."
  (pictl-event-show event))

(defconst pictl-session-mode--views '(nil conversation)
  "Views that a session table prints.")

(defun pictl-session-mode--buffer-name (session &optional view)
  "Return the name of the table buffer of SESSION for VIEW."
  (format "*pictl-%s %s*"
          (if (eq view 'conversation) "conversation" "session")
          (pictl-session-key session)))

(defun pictl--session-rows (session view)
  "Return the rows of SESSION for VIEW as a list.
VIEW is nil for the raw log or `conversation' for the folded view."
  (if (eq view 'conversation)
      (pictl-session-view session)
    (pictl-session-events session)))

(defun pictl-session-mode--rows (session)
  "Return the rows that the current table prints for SESSION."
  (pictl--session-rows session pictl-session-mode--view))

(defun pictl-session-mode--refresh ()
  "Read the session of the current table again and print it.
A file session reads its log again, because the file may have grown past
the last line that the table printed.  A live session prints the log
that it already collects: the events arrive through the process filter."
  (let ((session pictl-session-mode--session))
    (when (pictl-session-file session)
      (setq session (pictl-session-read (pictl-session-file session)))
      (setq-local pictl-session-mode--session session))
    (list-mode-set-rows (pictl-session-mode--rows session))))

(defun pictl-session-mode--follow (event)
  "Schedule a reprint of the session tables that EVENT belongs to.
Runs from `pictl-event-functions' inside the process filter, so it only
schedules one: an RPC run sends an event per text delta, and repainting
every row on each of them would stall Emacs.  A session that no buffer
prints costs a buffer lookup per view.  The event is already in the log
when the hook runs."
  (let ((instance (alist-get 'pictl-instance event)))
    (when (pictl-instance-p instance)
      (when-let* ((session (pictl-instance-session instance)))
        (dolist (view pictl-session-mode--views)
          (when-let* ((buffer (get-buffer
                               (pictl-session-mode--buffer-name
                                session view))))
            (with-current-buffer buffer
              (when (and (derived-mode-p 'pictl-session-mode)
                         (eq pictl-session-mode--session session)
                         (eq pictl-session-mode--view view)
                         (not (timerp pictl-session-mode--refresh-timer)))
                (setq pictl-session-mode--refresh-timer
                      (run-at-time 0.1 nil
                                   #'pictl-session-mode--refresh-deferred
                                   buffer))))))))))

(defun pictl-session-mode--refresh-deferred (buffer)
  "Reprint the session table in BUFFER after a short delay."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (setq pictl-session-mode--refresh-timer nil)
      (when (and (derived-mode-p 'pictl-session-mode)
                 pictl-session-mode--session)
        (list-mode-set-rows
         (pictl-session-mode--rows pictl-session-mode--session))))))

(defun pictl-session-mode--goto-event (key)
  "Move point to the row of the event that KEY names.
KEY is the arrival time and the kind of the event, which is what a
bookmark record holds.  Signal `user-error' when the table does not
print that event."
  (goto-char (point-min))
  (catch 'found
    (while (not (eobp))
      (when-let* ((event (list-mode-row-at-point)))
        (when (equal (cons (pictl-event-time event)
                           (pictl-event-kind event))
                     key)
          (throw 'found t)))
      (forward-line 1))
    (user-error "Pictl: the event is not in the table")))

(defun pictl-session-mode--bookmark-record ()
  "Return a bookmark record for the current row of a session table.
The record names the socket or the file, and the arrival time and the
kind of the row, so that a jump returns to the line."
  (let ((session pictl-session-mode--session)
        (event (list-mode-row-at-point)))
    (unless (pictl-session-p session)
      (user-error "Pictl: this buffer shows no session"))
    (append
     (list (format "pictl %s" (pictl-session-key session))
           (cons 'handler #'pictl-session-mode--bookmark-jump)
           (cons 'session (pictl-session-key session))
           (cons 'file (pictl-session-file session))
           (cons 'view pictl-session-mode--view))
     (when (pictl-event-p event)
       (list (cons 'event (cons (pictl-event-time event)
                                (pictl-event-kind event))))))))

(defun pictl-session-mode--bookmark-jump (record)
  "Jump to the session table row that RECORD names.
A live session answers only while it is registered; a session read from a
file is read again."
  (let* ((file (alist-get 'file record))
         (key (alist-get 'session record))
         (session (if file
                      (pictl-session-read file)
                    (or (seq-find (lambda (session)
                                    (equal (pictl-session-key session) key))
                                  (pictl-sessions))
                        (user-error "Pictl: %s is not running" key))))
         (buffer (pictl-session-show session (alist-get 'view record))))
    (when-let* ((event (alist-get 'event record)))
      (with-current-buffer buffer
        (pictl-session-mode--goto-event event)))
    buffer))

(define-derived-mode pictl-session-mode list-mode "Pictl-Session"
  "Table of the events of one Pi session.

Every row is a `pictl-event', printed in the order of the log, oldest
first, and the log is one session's, whether live or read from a file.
`RET' shows the payload of the row at point, `g' reads the log again,
and `C-x r m' stores a bookmark that names the socket or the file, the
view and the row.  `pictl-list-events' shows the raw log of a running
session, `pictl-list-conversation' shows it folded, and
`pictl-list-session-file' shows a recorded one."
  :interactive nil
  (setq-local list-mode-columns (copy-tree pictl-session--columns t))
  (setq-local list-mode-refresh-function #'pictl-session-mode--refresh)
  (setq-local bookmark-make-record-function
              #'pictl-session-mode--bookmark-record)
  (list-mode-init))

(defun pictl-session-show (session &optional view)
  "Show SESSION as a table and return its buffer.
VIEW is nil for the raw log, or `conversation' for one row per lifecycle.
One buffer per session and view, so a socket and a file keep their own
and the two views of one session never share one; a second call prints
in the buffer that the first one made.  A live session reprints by
itself when Pi sends an event."
  (unless (pictl-session-p session)
    (user-error "Pictl: no session given"))
  (unless (memq view pictl-session-mode--views)
    (user-error "Pictl: unknown view %S" view))
  (add-hook 'pictl-event-functions #'pictl-session-mode--follow)
  (let ((buffer (get-buffer-create
                 (pictl-session-mode--buffer-name session view))))
    (with-current-buffer buffer
      (unless (derived-mode-p 'pictl-session-mode)
        (pictl-session-mode))
      (setq-local pictl-session-mode--session session
                  pictl-session-mode--view view)
      (list-mode-set-rows (pictl-session-mode--rows session)))
    (pop-to-buffer buffer)
    buffer))

(defvar pictl-session-history nil
  "History of session prompts.")

(defvar pictl-event-history nil
  "History of event prompts.")

(defun pictl--session-collection ()
  "Return the `list-collection' of running Pi sessions.
The rows are `pictl-sessions', labelled by `pictl-session-key' and
annotated with their event count."
  (list-collection-create
   :name 'pictl-session
   :category 'pictl-session
   :history 'pictl-session-history
   :rows (lambda (_context) (pictl-sessions))
   :label (lambda (session _context)
            (pictl-session-key session))
   :annotation (lambda (session _context)
                 (let ((count (length (pictl-session-events session))))
                   (format "  %d event%s"
                           count (if (= count 1) "" "s"))))))

(defun pictl--event-collection ()
  "Return the `list-collection' of the events of a Pi session.
The context is a plist with `:session' and `:view'; the view is nil
for the raw log or `conversation' for the folded view.  Each label
starts with the position of the row in that view, so two equal
looking events stay separate candidates.  Visiting a row calls
`list-row-visit', which shows its payload, and the table opener
shows the session table for the same context."
  (let ((positions (make-hash-table :test #'eq)))
    (list-collection-create
     :name 'pictl-event
     :category 'pictl-event
     :history 'pictl-event-history
     :rows (lambda (context)
             (let* ((session (plist-get context :session))
                    (view (plist-get context :view))
                    (rows (progn
                            (unless (pictl-session-p session)
                              (user-error "Pictl: no session given"))
                            (unless (memq view pictl-session-mode--views)
                              (user-error "Pictl: unknown view %S" view))
                            (pictl--session-rows session view))))
               (clrhash positions)
               (cl-loop for row in rows
                        for index from 1
                        do (puthash row index positions))
               rows))
     :label (lambda (row _context)
              (let ((parts (list (number-to-string
                                  (or (gethash row positions) 0))
                                 (pictl--event-time-text row)
                                 (or (pictl-event-kind row) "")
                                 (pictl--event-detail row))))
                (mapconcat #'identity
                           (seq-filter (lambda (part)
                                         (not (string-empty-p part)))
                                       parts)
                           "  ")))
     :open (lambda (context)
             (pictl-session-show (plist-get context :session)
                                 (plist-get context :view))))))

(defun pictl--read-session ()
  "Return the running session that an interactive command shows.
The only session answers without prompting, and several prompt by socket
name.  With none the function signals `user-error', because this package
discovers no session and adopts none."
  (let ((sessions (pictl-sessions)))
    (cond
     ((null sessions) (user-error "Pictl: no running sessions"))
     ((null (cdr sessions)) (car sessions))
     (t (list-collection-read-row (pictl--session-collection)
                                  "Session: ")))))

;;;###autoload
(defun pictl-display-event ()
  "Read one event of a running Pi session and show its payload.
The session is chosen with `pictl--read-session', then the event with
completion from its raw log.  `pictl-list-events' opens the table of
the whole log instead."
  (interactive)
  (let ((session (pictl--read-session)))
    (list-collection-display
     (pictl--event-collection)
     "Event: "
     (list :session session :view nil))))

;;;###autoload
(defun pictl-list-events ()
  "Show the event table of a running Pi session.
Every event is one row, in the order that Pi sent them; a session whose
connection died still answers, because its log outlives the transport
that filled it.  `pictl-list-conversation' shows the same log folded,
and `pictl-display-event' shows one event through completion."
  (interactive)
  (let ((session (pictl--read-session)))
    (list-collection-display-list
     (pictl--event-collection)
     (list :session session :view nil))))

;;;###autoload
(defun pictl-list-conversation ()
  "Show the folded conversation of a running Pi session.
A message, a tool execution and an agent run print as one row, which the
table updates while Pi streams, instead of one row for each start, update
and end.  A turn keeps its start and end.  `pictl-list-events' prints the
same log uncollapsed."
  (interactive)
  (let ((session (pictl--read-session)))
    (list-collection-display-list
     (pictl--event-collection)
     (list :session session :view 'conversation))))

;;;###autoload
(defun pictl-list-session-file (file)
  "Show the events of the Pi session logged in FILE.
The table has no instance: the log is read, not connected.  A file
holds one entry per message, with no lifecycle events, so the folded
view adds nothing to it and this command prints the rows as they are."
  (interactive "fSession file: ")
  (list-collection-display-list
   (pictl--event-collection)
   (list :session (pictl-session-read file) :view nil)))

(defun pictl--register (key make-fields)
  "Register the instance for KEY and return it.
Signal `user-error' when a live instance already owns KEY; a session
whose instance went away is revived.  MAKE-FIELDS is called only after
that check and returns the remaining `pictl--make-instance' arguments,
so a refusal happens before a launcher starts anything."
  (let ((session (pictl--session-for-socket key)))
    (when (and session (pictl-session-instance session))
      (user-error "Pictl: %s is already started" key))
    (unless session
      (setq session (pictl--make-session :socket key))
      (push session pictl--sessions))
    (let ((instance (apply #'pictl--make-instance
                           :socket key :session session
                           (funcall make-fields))))
      (setf (pictl-session-instance session) instance)
      (push instance pictl--instances)
      instance)))

;;;###autoload
(defun pictl-start (socket)
  "Start a Pi session that listens on SOCKET and return its instance.
SOCKET is an abstract socket name, with an optional leading `@', or a
filesystem path when it starts with `/'.  `pictl-start-function' starts
Pi, with PICTL_SOCKET bound to SOCKET.  The call returns when that
function does; the socket is opened by the first request.
Signal `user-error' when a live instance already owns SOCKET, or when
`pictl-start-function' is unset.  A session whose transport died is
still registered, and starting its socket again revives it: the log of
the old connection stays, and the new instance appends to it.
A request issued before Pi listens fails with a connection error; the
instance stays registered, so the command can simply be repeated.
To drive Pi's RPC mode instead, use `pictl-start-rpc'."
  (interactive (list (read-string "Pi socket: ")))
  (let ((socket (pictl--normalize-socket socket)))
    (unless (functionp pictl-start-function)
      (user-error "Pictl: set `pictl-start-function' to a launcher for Pi"))
    (pictl--register
     socket
     (lambda ()
       (let ((started (with-environment-variables (("PICTL_SOCKET" socket))
                        (funcall pictl-start-function))))
         (list :protocol 'socket
               :start-process (and (processp started) started)))))))

;;;###autoload
(defun pictl-start-rpc (command &optional label)
  "Start a Pi in RPC mode and return its instance.
COMMAND is the argument list, for example
`(\"pi\" \"--mode\" \"rpc\")'.  The package runs COMMAND itself
and speaks the line protocol over its standard input and output, so no
extension and no socket are involved.  LABEL names the instance and its
session, and defaults to `rpc:<program>'.  Signal `user-error' when
COMMAND is not a non-empty list of strings, when its program is not on the
variable `exec-path', or when a live instance already holds LABEL.
The command is opened by the first request, as a socket is."
  (interactive
   (let ((line (read-string "Pi RPC command: " "pi --mode rpc")))
     (list (split-string line "[ \t]+" t))))
  (unless (and (consp command)
               (seq-every-p #'stringp command)
               (car command))
    (user-error "Pictl: COMMAND must be a non-empty list of strings"))
  (when (and label (or (not (stringp label)) (string-empty-p label)))
    (user-error "Pictl: LABEL must be a non-empty string"))
  (unless (executable-find (car command))
    (user-error "Pictl: `%s' not found" (car command)))
  (pictl--register (or label (format "rpc:%s" (car command)))
                   (lambda ()
                     (list :protocol 'rpc
                           :command (copy-sequence command)
                           :directory default-directory))))

;;;###autoload
(defun pictl-stop (instance)
  "Stop INSTANCE: close its transport and its Pi.
The instance leaves `pictl-instances', and its session leaves
`pictl-sessions' with its log.  An RPC child gets stdin closed and
`pictl-stop-grace' seconds to settle before it is killed.  A launcher
that returned nothing, such as a terminal emulator, keeps running;
close it yourself."
  (interactive (list (pictl--read-instance)))
  (unless (pictl-instance-p instance)
    (user-error "Pictl: no instance given"))
  (let ((process (pictl-instance-process instance))
        (start (pictl-instance-start-process instance))
        (session (pictl-instance-session instance)))
    (setq pictl--instances (delq instance pictl--instances))
    (when session
      (when (eq (pictl-session-instance session) instance)
        (setf (pictl-session-instance session) nil))
      (setq pictl--sessions (delq session pictl--sessions)))
    (when (process-live-p process)
      (when (pictl-rpc-instance-p instance)
        ;; Pi asks for stdin EOF to settle its session before exiting, so
        ;; ask, then fall through to the kill when it did not take.
        (condition-case nil
            (process-send-eof process)
          (error nil))
        (let ((deadline (+ (float-time) pictl-stop-grace)))
          (while (and (process-live-p process)
                      (< (float-time) deadline))
            (accept-process-output process 0.1))))
      (when (process-live-p process)
        (delete-process process)))
    (pictl--save-stderr instance)
    (setf (pictl-instance-process instance) nil
          (pictl-instance-connected instance) nil
          (pictl-instance-pending instance) nil
          (pictl-instance-buffer instance) ""
          (pictl-instance-dialogs instance) nil
          (pictl-instance-session instance) nil)
    (when (process-live-p start)
      (delete-process start))
    (setf (pictl-instance-start-process instance) nil)
    (message "Pictl: %s stopped" (pictl-instance-socket instance))))

(defun pictl-instances ()
  "Return the Pi sessions this Emacs started, newest first.
Each element is a `pictl-instance'.  The list is a copy."
  (copy-sequence pictl--instances))

(defun pictl-sessions ()
  "Return the sessions this Emacs started, newest first.
Each element is a `pictl-session', which is a sequence over the events it
received.  A session read from a file is not in this list; see
`pictl-session-read'.  The list is a copy."
  (copy-sequence pictl--sessions))

(defun pictl--session-for-socket (socket)
  "Return the registered session that owns SOCKET, or nil."
  (seq-find (lambda (session)
              (equal (pictl-session-socket session) socket))
            pictl--sessions))

(defun pictl-request (instance op &optional fields)
  "Send INSTANCE the request OP with FIELDS and return the response alist.
INSTANCE is a `pictl-instance'.  FIELDS is an alist appended to the
request object; it must not contain `id', `op' or `type'.  Signal
`pictl-error' when the server answers with an error, or when the
connection fails or
times out."
  (pictl--request instance op fields))

(defun pictl--next-id (instance)
  "Return the next request id for INSTANCE.
An RPC instance uses a string, because that is the id its protocol
documents; the socket accepts either and keeps a number."
  (let ((id (incf (pictl-instance-next-id instance))))
    (if (pictl-rpc-instance-p instance) (number-to-string id) id)))

(defun pictl--request (instance op &optional fields)
  "Send INSTANCE the request OP with FIELDS and return the response.
Open the transport first when it is not open yet.  Signal `pictl-error'
on a server error, a closed connection or a timeout."
  (unless (pictl-instance-p instance)
    (user-error "Pictl: no instance given"))
  (let* ((process (pictl--transport instance))
         (id (pictl--next-id instance))
         (line (pictl--request-line instance id op fields))
         (cell (cons id nil))
         (deadline (+ (float-time) pictl-timeout)))
    (setf (pictl-instance-last-error instance) nil
          (pictl-instance-pending instance)
          (cons cell (pictl-instance-pending instance)))
    (unwind-protect
        (progn
          (condition-case err
              (process-send-string process line)
            (error
             (signal 'pictl-error
                     (list (format "Pictl: send failed: %s%s"
                                   (error-message-string err)
                                   (pictl--stderr-text instance))))))
          (while (and (null (cdr cell))
                      (process-live-p process)
                      (< (float-time) deadline))
            (accept-process-output process 0.1))
          (unless (cdr cell)
            (if (process-live-p process)
                (signal 'pictl-error
                        (list (format "Pictl: timed out after %s seconds"
                                      pictl-timeout)))
              (let ((last-error (pictl-instance-last-error instance)))
                (signal 'pictl-error
                        (list (format "Pictl: connection closed%s%s"
                                      (if last-error
                                          (format ": %s" last-error)
                                        "")
                                      (pictl--stderr-text instance)))))))
          (pictl--check-response (cdr cell)))
      (setf (pictl-instance-pending instance)
            (delq cell (pictl-instance-pending instance))))))

(defun pictl--transport (instance)
  "Return INSTANCE's live transport process, opening the socket when needed.
The first request opens it; later ones reuse it while it lives.  A
reaped instance, and one that `pictl-stop' removed, signals `pictl-error'
instead of reconnecting.  Signal `pictl-error' as well when the socket
cannot be reached."
  (let ((process (pictl-instance-process instance)))
    (cond
     ((process-live-p process) process)
     ((not (memq instance pictl--instances))
      (signal 'pictl-error
              (list (format "Pictl: %s is no longer running"
                            (pictl-instance-socket instance)))))
     (process
      ;; The transport died before its sentinel ran.  Clean it up now so it
      ;; cannot reap a newer transport later, then retry when the instance
      ;; is still registered.
      (pictl--sentinel process "client cleanup")
      (if (memq instance pictl--instances)
          (pictl--transport instance)
        (signal 'pictl-error
                (list (format "Pictl: %s is no longer running"
                              (pictl-instance-socket instance))))))
     (t (let ((process (pictl--open instance)))
          ;; The slot goes in before the wait, so the filter and the sentinel
          ;; see the same instance the caller is about to use.
          (setf (pictl-instance-process instance) process
                (pictl-instance-connected instance) nil)
          (accept-process-output process 0.2)
          (if (process-live-p process)
              process
            (let ((stderr (pictl--stderr-text instance)))
              ;; A connect attempt that never delivered is not a dead
              ;; session.  Release the diagnostics buffer here as well as
              ;; in the sentinel, then leave the instance registered.
              (process-put process 'pictl--instance nil)
              (pictl--save-stderr instance)
              (setf (pictl-instance-process instance) nil
                    (pictl-instance-connected instance) nil
                    (pictl-instance-pending instance) nil
                    (pictl-instance-buffer instance) "")
              (delete-process process)
              (signal 'pictl-error
                      (list (format "Pictl: connection to %s failed%s"
                                    (pictl-instance-socket instance)
                                    stderr))))))))))

(defun pictl--request-line (instance id op fields)
  "Return the JSON line for INSTANCE's request ID, OP, and FIELDS.
A socket names the operation `op' and an RPC instance names it `type';
both echo the id.  Signal `user-error' when FIELDS contains a name that
the envelope already uses."
  (when (seq-some (lambda (field)
                    (let ((key (car-safe field)))
                      (or (memq key '(id op type))
                          (member key '("id" "op" "type")))))
                  fields)
    (user-error "Pictl: request fields must not contain `id', `op' or `type'"))
  (concat (json-encode (append (list (cons 'id id)
                                     (cons (if (pictl-rpc-instance-p instance)
                                               'type
                                             'op)
                                           op))
                               fields))
          "\n"))

(defun pictl--error-text (response)
  "Return the message of an error RESPONSE, with its code when it has one.
The socket nests `code' and `message'; RPC mode sends one string."
  (let* ((error (alist-get 'error response))
         (code (and (consp error) (alist-get 'code error)))
         (message (cond ((stringp error) error)
                        ((consp error)
                         (or (alist-get 'message error) "request failed"))
                        (t "request failed"))))
    (if code (format "%s (%s)" message code) message)))

;; A stray `id' never marks a reply: RPC's `bash_execution_update' repeats
;; the id of the command that started it and is still an event, so `type'
;; `response' is the only test.
(defun pictl--response-p (parsed)
  "Return non-nil when PARSED is a reply rather than an event."
  (equal "response" (alist-get 'type parsed)))

(defun pictl--response-ok-p (response)
  "Return non-nil when RESPONSE reports success."
  (eq t (alist-get 'success response)))

(defun pictl--check-response (response)
  "Return RESPONSE, or signal `pictl-error' for an error response.
The payload lands under `data', which both protocols nest the same way;
splice it into the reply so a caller reads one shape from either."
  (unless (pictl--response-ok-p response)
    (signal 'pictl-error (list (format "Pictl: %s"
                                       (pictl--error-text response)))))
  (let ((data (alist-get 'data response)))
    ;; The envelope goes first, so a payload key cannot shadow `id', `type'
    ;; or `success'.
    (if (listp data) (append response data) response)))

(defun pictl--normalize-socket (value)
  "Return VALUE as an abstract socket name or a filesystem path.
An abstract name drops one leading `@' and keeps only `[A-Za-z0-9_.-]'.
A value that starts with `/' is a filesystem path, and that test runs
before the `@' is stripped, so `@/' stays a name.  Signal `user-error'
for anything else, including an empty VALUE."
  (when (or (null value) (string-empty-p value))
    (user-error "Pictl: no socket given"))
  (let ((name (if (string-prefix-p "@" value) (substring value 1) value)))
    (cond
     ((string-prefix-p "/" value) value)
     ((string-match-p "\\`[A-Za-z0-9_.-]+\\'" name) name)
     (t (user-error "Pictl: invalid socket name %S" value)))))

(defun pictl--open (instance)
  "Open the transport for INSTANCE and return the raw process.
The caller waits for it and decides whether it is alive."
  (condition-case err
      (pictl--start-process instance)
    (error
     (if (error-has-type-p err 'user-error)
         (signal err)
       (signal 'pictl-error
               (list (format "Pictl: cannot connect to %s: %s"
                             (pictl-instance-socket instance)
                             (error-message-string err))))))))

(defun pictl--start-process (instance)
  "Start the transport process for INSTANCE and return it.
An RPC instance runs its command on a pipe.  A socket instance uses a
local network socket when its identity is a path, and socat for an
abstract name, because Emacs cannot address the abstract namespace."
  (let* ((socket (pictl-instance-socket instance))
         (rpc (pictl-rpc-instance-p instance))
         (abstract (and (not rpc) (not (string-prefix-p "/" socket))))
         process
         stderr)
    (when abstract
      (unless (executable-find pictl-socat-program)
        (user-error "Pictl: `%s' not found; install socat"
                    pictl-socat-program)))
    (when (or rpc abstract)
      (setq stderr (generate-new-buffer " *pictl-stderr*")))
    (condition-case err
        (setq process
              (cond
               (rpc
                ;; The transport opens on the first request, from whatever
                ;; buffer issues it, so Pi's working folder comes from the
                ;; slot that `pictl-start-rpc' filled.
                (let ((default-directory
                        (or (pictl-instance-directory instance)
                            default-directory)))
                  (make-process :name (format "pictl %s" socket)
                                :buffer nil
                                :command (pictl-instance-command instance)
                                :connection-type 'pipe
                                :coding 'utf-8-unix
                                :noquery t
                                :stderr stderr
                                :filter #'pictl--filter
                                :sentinel #'pictl--sentinel)))
               (abstract
                (make-process :name (format "pictl %s" socket)
                              :buffer nil
                              :command (list pictl-socat-program
                                             "-"
                                             (concat "ABSTRACT-CONNECT:"
                                                     socket))
                              :connection-type 'pipe
                              :coding 'utf-8-unix
                              :noquery t
                              :stderr stderr
                              :filter #'pictl--filter
                              :sentinel #'pictl--sentinel))
               (t
                (make-network-process :name (format "pictl %s" socket)
                                      :buffer nil
                                      :family 'local
                                      :service socket
                                      :coding 'utf-8-unix
                                      :noquery t
                                      :filter #'pictl--filter
                                      :sentinel #'pictl--sentinel))))
      (error
       (when (buffer-live-p stderr)
         (kill-buffer stderr))
       (signal err)))
    ;; The back-pointer goes in first, so the sentinel finds the struct even
    ;; when the connection dies before this returns.  Filters and sentinels
    ;; only run from the event loop, so no output can arrive before the
    ;; slots are in place.
    (process-put process 'pictl--instance instance)
    (setf (pictl-instance-buffer instance) ""
          (pictl-instance-connected instance) nil
          (pictl-instance-pending instance) nil
          (pictl-instance-last-error instance) nil
          (pictl-instance-stderr-buffer instance) stderr
          (pictl-instance-stderr-text instance) nil)
    process))

(defun pictl--instance-for-process (process)
  "Return the instance that owns PROCESS, or nil.
The `pictl--instance' process property is the only thing kept on a
process; the rest of the state lives in the struct."
  (and (processp process) (process-get process 'pictl--instance)))

(defun pictl--filter (process chunk)
  "Accumulate PROCESS's CHUNK and dispatch every complete protocol line.
The tail lives in the instance, so an event hook that sends a request and
runs the filter again never has to share a local variable with this call.
A stale process and a malformed line never signal out of the filter."
  (condition-case err
      (when-let* ((instance (pictl--instance-for-process process)))
        (when (eq (pictl-instance-process instance) process)
          (setf (pictl-instance-buffer instance)
                (concat (pictl-instance-buffer instance) chunk))
          (let (newline)
            (while (setq newline (string-match "\n" (pictl-instance-buffer instance)))
              (let ((line (substring (pictl-instance-buffer instance) 0 newline)))
                (setf (pictl-instance-buffer instance)
                      (substring (pictl-instance-buffer instance) (1+ newline)))
                (unless (string-empty-p (string-trim line))
                  (pictl--handle-line instance process line)))))))
    (error
     (message "Pictl: filter failed: %s" (error-message-string err)))))

(defun pictl--handle-line (instance process line)
  "Dispatch INSTANCE's protocol line from PROCESS, one LINE at a time.
A reply fills a pending request cell, and anything else with a string
`type' is an event.  A valid line from the current transport also marks
the connection as established."
  (condition-case err
      (let* ((line (string-remove-suffix "\r" line))
             (parsed (json-parse-string line
                                        :object-type 'alist
                                        :array-type 'list
                                        :null-object nil
                                        :false-object :json-false))
             (type (alist-get 'type parsed))
             (id (alist-get 'id parsed)))
        (when (and (consp parsed)
                   (eq (pictl-instance-process instance) process))
          (setf (pictl-instance-connected instance) t))
        (cond
         ((pictl--response-p parsed)
          (let ((cell (assoc id (pictl-instance-pending instance))))
            (if cell
                (setcdr cell parsed)
              ;; The server drops an oversized or unparsable line and replies
              ;; before it closes the connection, so there is no cell to fill.
              (unless (pictl--response-ok-p parsed)
                (setf (pictl-instance-last-error instance)
                      (pictl--error-text parsed))))))
         ((stringp type) (pictl--run-event instance parsed))
         (t nil)))
    (error
     (message "Pictl: bad line: %s" (error-message-string err)))))

(defun pictl--run-event-hook (hook event)
  "Run HOOK with EVENT, reporting an error without stopping the hook run.
Return nil so `run-hook-wrapped' calls the remaining hooks."
  (condition-case err
      (funcall hook event)
    (error
     (message "Pictl: event hook %s failed: %s"
              (if (symbolp hook) hook "anonymous")
              (error-message-string err))))
  nil)

(defconst pictl--rpc-dialog-methods '("select" "confirm" "input" "editor")
  "Extension UI methods of Pi's RPC mode that wait for an answer.")

(defun pictl--rpc-dialog (instance dialog-id)
  "Return INSTANCE's open dialog DIALOG-ID, or nil."
  (seq-find (lambda (dialog) (equal dialog-id (alist-get 'id dialog)))
            (pictl-instance-dialogs instance)))

(defun pictl--rpc-dialogs (instance)
  "Return INSTANCE's open dialogs, the newest marked `focused'.
Only the top of the stack can be answered, which is the flag that
`pictl--answerable-dialogs' reads."
  (let ((top (car (last (pictl-instance-dialogs instance)))))
    (mapcar (lambda (dialog)
              (cons (cons 'focused (eq dialog top)) dialog))
            (pictl-instance-dialogs instance))))

(defun pictl--translate-event (instance event)
  "Return what INSTANCE should log for the parsed EVENT.
An RPC extension dialog is logged as the `dialog.open' that the socket
sends, because `pictl-list-dialogs' and `pictl-answer-dialog' answer
both the same way.  A fire-and-forget request and every other record
keep their own `type'."
  (if (and (pictl-rpc-instance-p instance)
           (equal "extension_ui_request" (alist-get 'type event))
           (member (alist-get 'method event) pictl--rpc-dialog-methods))
      (let ((dialog (list (cons 'id (alist-get 'id event))
                          (cons 'kind (alist-get 'method event))
                          (cons 'title (alist-get 'title event))
                          (cons 'options (alist-get 'options event))
                          (cons 'message (alist-get 'message event))
                          (cons 'prefill (alist-get 'prefill event)))))
        (setf (pictl-instance-dialogs instance)
              (append (pictl-instance-dialogs instance) (list dialog)))
        (list (cons 'type "dialog.open")
              (cons 'dialog (cons (cons 'focused t) dialog))))
    event))

(defun pictl--run-event (instance event)
  "Log INSTANCE's EVENT and run the event hooks.
The event joins the log of the instance's session before the hooks run,
so a hook that prints the table already finds it.  INSTANCE is named
under `pictl-instance' and its transport under `pictl-process'.  One
failing hook does not stop the others."
  (let ((event (pictl--translate-event instance event)))
    (pictl--log-event instance event)
    (let ((event (cons (cons 'pictl-instance instance)
                       (cons (cons 'pictl-process
                                   (pictl-instance-process instance))
                             event))))
      (run-hook-wrapped 'pictl-event-functions
                        #'pictl--run-event-hook
                        event))))

(defun pictl--log-event (instance event)
  "Log INSTANCE's EVENT as the newest of its session's events.
The log keeps oldest first and drops the oldest events past
`pictl-event-limit'.  An instance without a session logs nothing: a
transport that `pictl-start' did not build has no log to belong to."
  (when-let* ((session (pictl-instance-session instance)))
    (setf (pictl-session-events session)
          (nconc (pictl-session-events session)
                 (list (pictl--make-event
                        :kind (alist-get 'type event)
                        :time (float-time)
                        :payload event))))
    (when (and pictl-event-limit
               (> (length (pictl-session-events session)) pictl-event-limit))
      (setf (pictl-session-events session)
            (last (pictl-session-events session) pictl-event-limit)))
    t))

(defun pictl--sentinel (process _event)
  "Release what PROCESS owns once the transport has stopped.
The process diagnostics live in a buffer, and Emacs does not collect a
buffer nobody kills, so read the text into the `stderr-text' slot for the
error message and kill the buffer here.  A transport that never delivered
a protocol line is a failed connect attempt: the instance stays
registered and its launcher keeps running, so the next request can try
again.  An established transport reaps the instance, because nothing
reconnects over a dead transport, and kills the launcher that still lives.
The session stays registered without an instance, so its log survives and
`pictl-start' on the same socket revives it.
A stale process never changes the current transport's state.
`delete-process' runs this sentinel too."
  (unless (process-live-p process)
    (when-let* ((instance (pictl--instance-for-process process)))
      (when (eq (pictl-instance-process instance) process)
        (let ((start (pictl-instance-start-process instance))
              (connected (pictl-instance-connected instance))
              (session (pictl-instance-session instance)))
          (pictl--save-stderr instance)
          (setf (pictl-instance-process instance) nil
                (pictl-instance-connected instance) nil
                (pictl-instance-pending instance) nil
                (pictl-instance-buffer instance) "")
          (when connected
            (when (process-live-p start)
              (delete-process start))
            (setf (pictl-instance-start-process instance) nil)
            (when (and session
                       (eq (pictl-session-instance session) instance))
              (setf (pictl-session-instance session) nil))
            (setq pictl--instances
                  (delq instance pictl--instances))))))))

(defun pictl--diagnostics (buffer)
  "Return the diagnostics in BUFFER as a prefixed string, or an empty string.
Emacs also writes its own `Process ...' notices into the buffer, so drop
those lines instead of reporting them as transport output."
  (let ((text (string-trim
               (string-join
                (seq-remove (lambda (line) (string-prefix-p "Process " line))
                            (split-string
                             (with-current-buffer buffer
                               (buffer-string))
                             "\n"))
                "\n"))))
    (if (string-empty-p text) "" (format ": %s" text))))

(defun pictl--save-stderr (instance)
  "Save and kill INSTANCE's diagnostics buffer, when it has one."
  (let ((buffer (pictl-instance-stderr-buffer instance)))
    (when (buffer-live-p buffer)
      (setf (pictl-instance-stderr-text instance)
            (pictl--diagnostics buffer))
      (kill-buffer buffer))
    (setf (pictl-instance-stderr-buffer instance) nil)))

(defun pictl--stderr-text (instance)
  "Return diagnostics for INSTANCE as a prefixed string.
Return an empty string when there are none.  The sentinel keeps the last
text after the buffer is gone, so this works once the transport has died
as well."
  (let ((buffer (pictl-instance-stderr-buffer instance)))
    (if (buffer-live-p buffer)
        (pictl--diagnostics buffer)
      (or (pictl-instance-stderr-text instance) ""))))

(defun pictl--read-instance ()
  "Return the instance to run an interactive command against.
Return the only one without prompting, otherwise complete over the
instance keys: socket names and RPC labels.  With none started, signal
`user-error': nothing is discovered and nothing outside is adopted, so
the user starts Pi with `pictl-start' or `pictl-start-rpc'."
  (let ((instances pictl--instances)
        (keys (mapcar #'pictl-instance-socket pictl--instances)))
    (cond
     ((null instances)
      (user-error "Pictl: no instance; start Pi with `pictl-start'"))
     ((null (cdr instances)) (car instances))
     (t (let ((chosen (completing-read "Pi instance: " keys
                                       nil t (car keys))))
          (seq-find (lambda (instance)
                      (equal (pictl-instance-socket instance) chosen))
                    instances))))))

(defun pictl--require-socket (instance command)
  "Signal `user-error' unless INSTANCE has a Pi prompt draft for COMMAND."
  (when (pictl-rpc-instance-p instance)
    (user-error "Pictl: %s needs the pictl socket; an RPC instance has no draft"
                command)))

(defun pictl--require-rpc (instance command)
  "Signal `user-error' unless INSTANCE is in RPC mode, which COMMAND needs."
  (unless (pictl-rpc-instance-p instance)
    (user-error "Pictl: %s needs an RPC instance" command)))

;;;###autoload
(defun pictl-set-text (instance text)
  "Replace the Pi prompt draft of INSTANCE with TEXT."
  (interactive (list (pictl--read-instance) (read-string "Draft: ")))
  (pictl--require-socket instance 'pictl-set-text)
  (pictl--request instance "editor.set" (list (cons 'text text)))
  (message "Pictl: draft set"))

;;;###autoload
(defun pictl-set-region (instance start end)
  "Replace the draft of INSTANCE with the region between START and END."
  (interactive (list (pictl--read-instance) (region-beginning) (region-end)))
  (pictl-set-text instance (buffer-substring-no-properties start end)))

;;;###autoload
(defun pictl-insert-text (instance text)
  "Send INSTANCE TEXT to insert at its prompt cursor."
  (interactive (list (pictl--read-instance) (read-string "Insert: ")))
  (pictl--require-socket instance 'pictl-insert-text)
  (pictl--request instance "editor.insert" (list (cons 'text text)))
  (message "Pictl: draft inserted"))

;;;###autoload
(defun pictl-insert-region (instance start end)
  "Send INSTANCE the region between START and END to insert at its cursor."
  (interactive (list (pictl--read-instance) (region-beginning) (region-end)))
  (pictl-insert-text instance (buffer-substring-no-properties start end)))

;;;###autoload
(defun pictl-submit (instance)
  "Submit the Pi prompt draft of INSTANCE as if Enter were pressed."
  (interactive (list (pictl--read-instance)))
  (pictl--require-socket instance 'pictl-submit)
  (let ((response (pictl--request instance "editor.submit")))
    (if (eq t (alist-get 'submitted response))
        (message "Pictl: submitted")
      (message "Pictl: draft is empty; nothing submitted"))))

;;;###autoload
(defun pictl-prompt (instance text)
  "Send INSTANCE the prompt TEXT.
Over the socket this sets the draft and submits it; an RPC instance gets
the `prompt' command, because it keeps no draft of its own."
  (interactive (list (pictl--read-instance) (read-string "Prompt: ")))
  (prog1 (if (pictl-rpc-instance-p instance)
             (pictl--request instance "prompt" (list (cons 'message text)))
           (pictl--request instance "editor.set" (list (cons 'text text)))
           (pictl--request instance "editor.submit"))
    (message "Pictl: prompted")))

;;;###autoload
(defun pictl-abort (instance)
  "Abort INSTANCE's current run and wait until it is idle."
  (interactive (list (pictl--read-instance)))
  (pictl--require-rpc instance 'pictl-abort)
  (prog1 (pictl--request instance "abort")
    (message "Pictl: aborted")))

;;;###autoload
(defun pictl-set-model (instance provider model-id)
  "Switch INSTANCE to PROVIDER's MODEL-ID."
  (interactive (list (pictl--read-instance)
                     (read-string "Provider: ")
                     (read-string "Model: ")))
  (pictl--require-rpc instance 'pictl-set-model)
  (let ((response (pictl--request instance "set_model"
                                  (list (cons 'provider provider)
                                        (cons 'modelId model-id)))))
    (message "Pictl: %s" (or (alist-get 'name response)
                             (format "%s/%s" provider model-id)))
    response))

;;;###autoload
(defun pictl-set-thinking-level (instance level)
  "Set INSTANCE's thinking LEVEL, such as \"low\" or \"high\"."
  (interactive (list (pictl--read-instance)
                     (completing-read "Thinking level: "
                                      '("off" "minimal" "low" "medium"
                                        "high" "xhigh" "max")
                                      nil t)))
  (pictl--require-rpc instance 'pictl-set-thinking-level)
  (prog1 (pictl--request instance "set_thinking_level"
                         (list (cons 'level level)))
    (message "Pictl: thinking level %s" level)))

;;;###autoload
(defun pictl-clear (instance)
  "Clear the Pi prompt draft of INSTANCE."
  (interactive (list (pictl--read-instance)))
  (pictl--require-socket instance 'pictl-clear)
  (pictl--request instance "editor.clear")
  (message "Pictl: draft cleared"))

;;;###autoload
(defun pictl-state (instance)
  "Print a short summary of INSTANCE, its prompt and its dialogs."
  (interactive (list (pictl--read-instance)))
  (if (pictl-rpc-instance-p instance)
      (let ((response (pictl--request instance "get_state")))
        (message "Pictl: %s, %d message(s), streaming=%s, %d dialog(s)"
                 (or (alist-get 'sessionName response) "session")
                 (or (alist-get 'messageCount response) 0)
                 (if (eq t (alist-get 'isStreaming response)) "yes" "no")
                 (length (pictl-instance-dialogs instance)))
        response)
    (let* ((response (pictl--request instance "state"))
           (editor (alist-get 'editor response))
           (dialogs (alist-get 'dialogs response)))
      (message "Pictl: %d chars, focused=%s, %d dialog(s)"
               (length (or (alist-get 'text editor) ""))
               (if (eq t (alist-get 'focused editor)) "yes" "no")
               (length dialogs))
      response)))

;;;###autoload
(defun pictl-list-dialogs (instance)
  "Return the open dialogs of INSTANCE.
An RPC instance answers from its own record of `extension_ui_request'
lines, because Pi offers no way to list them again.
When called interactively, also show their ids and kinds."
  (interactive (list (pictl--read-instance)))
  (let ((dialogs (if (pictl-rpc-instance-p instance)
                     (pictl--rpc-dialogs instance)
                   (alist-get 'dialogs
                              (pictl--request instance "dialog.list")))))
    (when (called-interactively-p 'interactive)
      (if dialogs
          (message "Pictl: %s"
                   (mapconcat #'pictl--dialog-label dialogs ", "))
        (message "Pictl: no open dialogs")))
    dialogs))

(defun pictl--rpc-answer (instance dialog-id value cancelled)
  "Answer INSTANCE's open dialog DIALOG-ID and log the close.
VALUE is the answer, or nil when CANCELLED is non-nil.  Pi sends no
reply to an `extension_ui_response', so the function writes the line,
drops the dialog from the record, logs the `dialog.close' event and
returns it."
  (let ((dialog (pictl--rpc-dialog instance dialog-id)))
    (unless dialog
      (user-error "Pictl: dialog %s is not open" dialog-id))
    (let ((reply (append (list (cons 'type "extension_ui_response")
                               (cons 'id dialog-id))
                         (cond (cancelled (list (cons 'cancelled t)))
                               ((equal "confirm" (alist-get 'kind dialog))
                                (list (cons 'confirmed
                                            (if (eq t value) t :json-false))))
                               (t (list (cons 'value value)))))))
      (process-send-string (pictl--transport instance)
                           (concat (json-encode reply) "\n")))
    (setf (pictl-instance-dialogs instance)
          (delq dialog (pictl-instance-dialogs instance)))
    (let ((event (append (list (cons 'type "dialog.close")
                               (cons 'dialogId dialog-id)
                               (cons 'answeredBy "local"))
                         (unless cancelled (list (cons 'value value))))))
      (pictl--run-event instance event)
      event)))

(defun pictl--dialog-label (dialog)
  "Return a one-line label for DIALOG."
  (let ((title (alist-get 'title dialog)))
    (format "#%s %s%s"
            (alist-get 'id dialog)
            (alist-get 'kind dialog)
            (if (and title (not (string-empty-p title)))
                (format " — %s" title)
              ""))))

(defun pictl--answerable-dialogs (dialogs)
  "Return the dialogs in DIALOGS that the server accepts commands for.
Only the top dialog of a stack can be answered, cancelled, keyed or
rendered; the server marks it with `focused' t and rejects the rest with
`not_top'.  Fall back to DIALOGS only when no dialog carries the flag."
  (if (seq-some (lambda (dialog) (assq 'focused dialog)) dialogs)
      (seq-filter (lambda (dialog) (eq t (alist-get 'focused dialog)))
                  dialogs)
    dialogs))

(defun pictl--read-dialog (instance)
  "Read an answerable dialog on INSTANCE and return it.
Signal `user-error' when there is no open or no answerable dialog."
  (let ((dialogs (pictl-list-dialogs instance)))
    (unless dialogs
      (user-error "Pictl: no open dialogs"))
    (let ((answerable (pictl--answerable-dialogs dialogs)))
      (unless answerable
        (user-error "Pictl: no answerable dialogs"))
      (if (null (cdr answerable))
          (car answerable)
        (let ((choices (mapcar (lambda (dialog)
                                 (cons (pictl--dialog-label dialog)
                                       (alist-get 'id dialog)))
                               answerable)))
          (cdr (assoc (completing-read "Dialog: " choices nil t)
                      choices)))))))

(defun pictl--read-dialog-id (instance)
  "Read the id of an answerable dialog on INSTANCE."
  (alist-get 'id (pictl--read-dialog instance)))

(defun pictl--read-answer (kind dialog)
  "Read an answer of KIND for DIALOG."
  (pcase kind
    ("select"
     (let ((options (alist-get 'options dialog)))
       (if options
           (completing-read "Answer: " options nil t)
         (read-string "Answer: "))))
    ("confirm"
     (if (y-or-n-p (format "Answer %s? "
                           (or (alist-get 'title dialog) "dialog")))
         t
       :json-false))
    ((or "input" "editor")
     (read-string "Answer: "))
    (_
     (let ((text (read-string "JSON value: ")))
       (condition-case err
           (json-parse-string text
                              :object-type 'alist
                              :array-type 'list
                              :null-object nil
                              :false-object :json-false)
         (error
          (user-error "Pictl: invalid JSON: %s" (error-message-string err))))))))

;;;###autoload
(defun pictl-answer-dialog (instance dialog-id value)
  "Answer INSTANCE's dialog DIALOG-ID with VALUE.
A select takes one of its option strings, a confirm takes t or
`:json-false', input and editor take a string, and a custom or rpiv
dialog takes an arbitrary JSON value."
  (interactive
   (let* ((instance (pictl--read-instance))
          (dialog (pictl--read-dialog instance))
          (id (alist-get 'id dialog)))
     (list instance id (pictl--read-answer (alist-get 'kind dialog) dialog))))
  (prog1 (if (pictl-rpc-instance-p instance)
             (pictl--rpc-answer instance dialog-id value nil)
           (pictl--request instance "dialog.answer"
                           (list (cons 'dialogId dialog-id)
                                 (cons 'value value))))
    (message "Pictl: dialog %s answered" dialog-id)))

;;;###autoload
(defun pictl-cancel-dialog (instance dialog-id)
  "Cancel INSTANCE's dialog DIALOG-ID."
  (interactive (let ((instance (pictl--read-instance)))
                 (list instance (pictl--read-dialog-id instance))))
  (prog1 (if (pictl-rpc-instance-p instance)
             (pictl--rpc-answer instance dialog-id nil t)
           (pictl--request instance "dialog.cancel"
                           (list (cons 'dialogId dialog-id))))
    (message "Pictl: dialog %s cancelled" dialog-id)))

;;;###autoload
(defun pictl-keys (instance dialog-id keys)
  "Send INSTANCE's dialog DIALOG-ID the keys in KEYS.
KEYS is a list of key names such as \"down\", \"enter\" or a literal
string.  A key name follows the Pi key syntax."
  (interactive
   (let ((instance (pictl--read-instance)))
     (list instance
           (pictl--read-dialog-id instance)
           (split-string (read-string "Keys: ") "[ \t]+" t))))
  (pictl--require-socket instance 'pictl-keys)
  (unless keys
    (user-error "Pictl: no keys given"))
  (let ((response (pictl--request instance "dialog.keys"
                                  (list (cons 'dialogId dialog-id)
                                        (cons 'keys keys)))))
    (message "Pictl: %s key(s) delivered"
             (alist-get 'keys response))))

;;;###autoload
(defun pictl-screen-dialog (instance dialog-id)
  "Show the rendered screen of INSTANCE's dialog DIALOG-ID."
  (interactive (let ((instance (pictl--read-instance)))
                 (list instance (pictl--read-dialog-id instance))))
  (pictl--require-socket instance 'pictl-screen-dialog)
  (let* ((response (pictl--request instance "dialog.screen"
                                   (list (cons 'dialogId dialog-id))))
         (lines (alist-get 'lines response)))
    (with-current-buffer (get-buffer-create
                          (format "*pictl-dialog %s*"
                                  (pictl-instance-socket instance)))
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert (mapconcat #'identity lines "\n"))
        (goto-char (point-min)))
      (special-mode)
      (display-buffer (current-buffer)))))

(defun pictl-event-log (event)
  "Log EVENT from the pictl socket in the echo area."
  (message "Pictl %s: %s"
           (pictl-instance-socket (alist-get 'pictl-instance event))
           (alist-get 'type event)))

(provide 'pictl)
;;; pictl.el ends here
