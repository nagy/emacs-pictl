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
;; Package-Requires: ((emacs "30.1"))
;; URL: https://github.com/nagy/emacs-pictl
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; Emacs client for pictl, the control socket of the Pi coding agent.
;; Start Pi with PICTL_SOCKET set to an abstract socket name:
;;
;;   PICTL_SOCKET=pictl pi
;;
;; Then use the commands below to set or submit the Pi prompt draft, and
;; to list, inspect and answer extension dialogs.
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
;; Every connection is an Emacs process.  `pictl-connect' returns one, and the
;; commands take it as their first argument, so several Pi sessions can be
;; driven from one Emacs.  `pictl-instances' lists the live connections; hand
;; one to `delete-process' to close it.
;;
;; `pictl-event-functions' receives every event the server sends, including
;; `dialog.open' and `dialog.close', with the connection under the
;; `pictl-process' key.  A user interface can build on that hook; the commands
;; here cover the common operations.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'seq)
(require 'subr-x)

(defgroup pictl nil
  "Control a running Pi TUI over the pictl socket."
  :group 'tools
  :prefix "pictl-")

(defcustom pictl-socket nil
  "Default pictl socket.
A string is either an abstract socket name, with an optional leading
`@', or a filesystem path.  `pictl-connect' falls back to this socket
when it is given none; nil means use the PICTL_SOCKET environment
variable."
  :type '(choice (const :tag "From PICTL_SOCKET" nil)
                 (string :tag "Socket name or path")))

;; NIX-EMACS-PROGRAM: pictl-socat-program socat
(defcustom pictl-socat-program "socat"
  "Socat executable used to reach an abstract socket.
The Nix build pins this to the store path of `pkgs.socat'; elsewhere,
install socat and leave the default."
  :type 'string)

(defcustom pictl-timeout 10
  "Seconds to wait for a pictl response."
  :type 'number)

(defcustom pictl-event-functions nil
  "Functions called with each event alist from pictl.
Each function receives the parsed alist, which has at least an `event'
key, for example `dialog.open' or `dialog.close', and a `pictl-process'
key naming the connection that sent it.  Keep the hook quick: it runs
inside the process filter."
  :type 'hook)

(defvar pictl--next-id 0
  "Next request id.")

;; Everything that belongs to one connection is a property of its process:
;; `pictl--socket' marks it and names the socket, `pictl--buffer' holds the
;; unparsed tail, `pictl--pending' an alist of request id to a (ID . RESPONSE)
;; cell, `pictl--last-error' the last response that carried no request id,
;; `pictl--stderr-buffer' the socat diagnostics, and `pictl--stderr-text'
;; what the sentinel saved from that buffer before killing it.

(define-error 'pictl-error "Pictl error")

(defun pictl-connect (&optional socket)
  "Return a live connection to SOCKET, connecting when needed.
SOCKET is an abstract socket name, with an optional leading `@', or a
filesystem path when it starts with `/'.  Nil means the value of
`pictl-socket', or the PICTL_SOCKET environment variable when that is
nil too.  The result is an Emacs process: it is the first argument of
every command here, and `delete-process' closes it."
  (pictl--connect socket))

(defun pictl-connection-socket (process)
  "Return the socket PROCESS is connected to.
Return nil when PROCESS is not a pictl connection.  The socket lives in
the `pictl--socket' process property, which is what marks it as ours."
  (and (processp process) (process-get process 'pictl--socket)))

(defun pictl-instances ()
  "Return the live pictl connections.
A pictl connection is a process with the `pictl--socket' property, so
processes belonging to other packages never appear in the list."
  (seq-filter (lambda (process)
                (and (process-live-p process)
                     (pictl-connection-socket process)))
              (process-list)))

(defun pictl-request (process op &optional fields)
  "Send PROCESS the request OP with FIELDS and return the response alist.
PROCESS is a connection from `pictl-connect', or nil for the default
socket.  FIELDS is an alist appended to the request object.  Signal
`pictl-error' when the server answers with an error, or when the
connection fails or times out."
  (pictl--request process op fields))

(defun pictl--request (process op &optional fields)
  "Send the live PROCESS the request OP with FIELDS and return the response.
Signal `pictl-error' on a server error, a closed connection or a timeout."
  (let* ((process (pictl--ensure-process process))
         (id (cl-incf pictl--next-id))
         (line (pictl--request-line id op fields))
         (cell (cons id nil))
         (deadline (+ (float-time) pictl-timeout)))
    (process-put process 'pictl--last-error nil)
    (process-put process 'pictl--pending
                 (cons cell (process-get process 'pictl--pending)))
    (unwind-protect
        (progn
          (condition-case err
              (process-send-string process line)
            (error
             (signal 'pictl-error
                     (list (format "Pictl: send failed: %s%s"
                                   (error-message-string err)
                                   (pictl--stderr-text process))))))
          (while (and (null (cdr cell))
                      (process-live-p process)
                      (< (float-time) deadline))
            (accept-process-output process 0.1))
          (unless (cdr cell)
            (if (process-live-p process)
                (signal 'pictl-error
                        (list (format "Pictl: timed out after %s seconds"
                                      pictl-timeout)))
              (let ((last-error (process-get process 'pictl--last-error)))
                (signal 'pictl-error
                        (list (format "Pictl: connection closed%s%s"
                                      (if last-error
                                          (format ": %s" last-error)
                                        "")
                                      (pictl--stderr-text process)))))))
          (pictl--check-response (cdr cell)))
      (process-put process 'pictl--pending
                   (delq cell (process-get process 'pictl--pending))))))

(defun pictl--ensure-process (&optional process)
  "Return the live process for PROCESS.
PROCESS is a connection from `pictl-connect'; a dead one is reopened on
the socket it was made for.  Nil or a socket name connects the default
socket or that socket instead."
  (cond
   ((null process) (pictl--connect nil))
   ((not (processp process)) (pictl--connect process))
   ((null (pictl-connection-socket process))
    (signal 'pictl-error (list "Pictl: not a pictl connection")))
   ((process-live-p process) process)
   (t (pictl--connect (pictl-connection-socket process)))))

(defun pictl--connect (socket)
  "Return a live connection to SOCKET, opening one when needed.
SOCKET is normalized first, so a leading `@' is stripped.  Nil means
`pictl-socket', or the PICTL_SOCKET environment variable."
  (let ((socket (if socket
                    (pictl--normalize-socket socket)
                  (pictl--socket-value))))
    (or (seq-find (lambda (process)
                    (equal (pictl-connection-socket process) socket))
                  (pictl-instances))
        (pictl--open socket))))

(defun pictl--request-line (id op fields)
  "Return the JSON line for request ID, OP, and FIELDS."
  (concat (json-encode (append (list (cons 'id id)
                                     (cons 'op op))
                               fields))
          "\n"))

(defun pictl--error-text (response)
  "Return the message and code of an error RESPONSE."
  (let* ((error (alist-get 'error response))
         (code (or (alist-get 'code error) "unknown"))
         (message (or (alist-get 'message error) "request failed")))
    (format "%s (%s)" message code)))

(defun pictl--check-response (response)
  "Return RESPONSE, or signal `pictl-error' for an error response."
  (if (eq t (alist-get 'ok response))
      response
    (signal 'pictl-error (list (format "Pictl: %s"
                                       (pictl--error-text response))))))

(defun pictl--socket-value ()
  "Return the configured socket name or path.
A leading `@' is stripped from an abstract name, and a value starting
with `/` is a filesystem path; anything else must match a conservative
abstract name charset so socat parses it as one address.  Signal
`user-error' when nothing is configured."
  (or (pictl--configured-socket)
      (user-error "Pictl: set PICTL_SOCKET or customize `pictl-socket'")))

(defun pictl--configured-socket ()
  "Return the normalized `pictl-socket' or PICTL_SOCKET value, or nil."
  (let ((value (or pictl-socket (getenv "PICTL_SOCKET"))))
    (and value
         (not (string-empty-p value))
         (pictl--normalize-socket value))))

(defun pictl--normalize-socket (value)
  "Return VALUE as an abstract socket name or a filesystem path.
Signal `user-error' when VALUE is empty or not a plausible socket."
  (when (or (null value) (string-empty-p value))
    (user-error "Pictl: set PICTL_SOCKET or customize `pictl-socket'"))
  (let ((value (if (string-prefix-p "@" value) (substring value 1) value)))
    (cond
     ((string-prefix-p "/" value) value)
     ((string-match-p "\\`[A-Za-z0-9_.-]+\\'" value) value)
     (t (user-error "Pictl: invalid socket name %S" value)))))

(defun pictl--open (socket)
  "Open a connection to the normalized SOCKET and return it."
  (let ((process (condition-case err
                     (pictl--start-process socket)
                   (error
                    (if (eq (car err) 'user-error)
                        (signal (car err) (cdr err))
                      (signal 'pictl-error
                              (list (format "Pictl: cannot connect to %s: %s"
                                            socket
                                            (error-message-string err)))))))))
    (accept-process-output process 0.2)
    (if (process-live-p process)
        process
      (let ((stderr (pictl--stderr-text process)))
        (delete-process process)
        (signal 'pictl-error
                (list (format "Pictl: connection to %s failed%s"
                              socket stderr)))))))

(defun pictl--start-process (socket)
  "Start a process for the normalized SOCKET and return it.
A filesystem path uses a local network socket.  An abstract name goes
through socat, because Emacs cannot address the abstract namespace."
  (let ((abstract (not (string-prefix-p "/" socket)))
        process
        stderr)
    (when abstract
      (unless (executable-find pictl-socat-program)
        (user-error "Pictl: `%s' not found; install socat"
                    pictl-socat-program))
      (setq stderr (generate-new-buffer " *pictl-socat-stderr*")))
    (condition-case err
        (setq process
              (if abstract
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
                                :sentinel #'pictl--sentinel)
                (make-network-process :name (format "pictl %s" socket)
                                      :buffer nil
                                      :family 'local
                                      :service socket
                                      :coding 'utf-8-unix
                                      :noquery t
                                      :filter #'pictl--filter
                                      :sentinel #'pictl--sentinel)))
      (error
       (when (buffer-live-p stderr)
         (kill-buffer stderr))
       (signal (car err) (cdr err))))
    ;; Filters and sentinels only run from the event loop, so no output can
    ;; arrive before these properties are in place.
    (process-put process 'pictl--socket socket)
    (process-put process 'pictl--buffer "")
    (process-put process 'pictl--pending nil)
    (process-put process 'pictl--last-error nil)
    (process-put process 'pictl--stderr-buffer stderr)
    process))

(defun pictl--filter (process chunk)
  "Accumulate PROCESS's CHUNK and dispatch every complete protocol line.
The tail lives on PROCESS, so an event hook that sends a request and runs
the filter again never has to share a local variable with this call."
  (process-put process 'pictl--buffer
               (concat (process-get process 'pictl--buffer) chunk))
  (let (newline)
    (while (setq newline (string-match "\n" (process-get process 'pictl--buffer)))
      (let ((line (substring (process-get process 'pictl--buffer) 0 newline)))
        (process-put process 'pictl--buffer
                     (substring (process-get process 'pictl--buffer)
                                (1+ newline)))
        (unless (string-empty-p (string-trim line))
          (pictl--handle-line process line))))))

(defun pictl--handle-line (process line)
  "Dispatch PROCESS's protocol LINE to a request or an event hook."
  (condition-case err
      (let* ((line (string-remove-suffix "\r" line))
             (parsed (json-parse-string line
                                        :object-type 'alist
                                        :array-type 'list
                                        :null-object nil
                                        :false-object :json-false))
             (event (alist-get 'event parsed))
             (id (alist-get 'id parsed)))
        (cond
         (event (pictl--run-event process parsed))
         (id (let ((cell (assoc id (process-get process 'pictl--pending))))
               (when cell
                 (setcdr cell parsed))))
         ;; The server drops an oversized or unparsable line and sends this
         ;; error before it closes the connection, so there is no cell to fill.
         ((and (alist-get 'error parsed)
               (not (eq t (alist-get 'ok parsed))))
          (process-put process 'pictl--last-error (pictl--error-text parsed)))
         (t nil)))
    (error
     (message "Pictl: bad line: %s" (error-message-string err)))))

(defun pictl--run-event (process event)
  "Run the event hooks for PROCESS with EVENT, which names PROCESS."
  (let ((event (cons (cons 'pictl-process process) event)))
    (condition-case err
        (run-hook-with-args 'pictl-event-functions event)
      (error
       (message "Pictl: event hook failed: %s" (error-message-string err))))))

(defun pictl--sentinel (process _event)
  "Release what PROCESS owns once the connection has stopped.
The socat diagnostics live in a buffer, and Emacs does not collect a
buffer nobody kills, so read the text into the `pictl-stderr-text'
property for the error message and kill the buffer here.
`delete-process' runs this sentinel too."
  (unless (process-live-p process)
    (let ((buffer (process-get process 'pictl--stderr-buffer)))
      (when (buffer-live-p buffer)
        (process-put process 'pictl--stderr-text (pictl--diagnostics buffer))
        (kill-buffer buffer))
      (process-put process 'pictl--stderr-buffer nil))))

(defun pictl--diagnostics (buffer)
  "Return the socat diagnostics in BUFFER as a prefixed string, or an empty string.
Emacs also writes its own `Process ...' notices into the buffer, so drop
those lines instead of reporting them as socat output."
  (let ((text (string-trim
               (string-join
                (seq-remove (lambda (line) (string-prefix-p "Process " line))
                            (split-string
                             (with-current-buffer buffer
                               (buffer-string))
                             "\n"))
                "\n"))))
    (if (string-empty-p text) "" (format ": %s" text))))

(defun pictl--stderr-text (process)
  "Return socat diagnostics for PROCESS as a prefixed string, or an empty string.
The sentinel keeps the last text after the buffer is gone, so this works
once the connection has died as well."
  (let ((buffer (process-get process 'pictl--stderr-buffer)))
    (if (buffer-live-p buffer)
        (pictl--diagnostics buffer)
      (or (process-get process 'pictl--stderr-text) ""))))

(defun pictl--read-process ()
  "Return a connection to run a command against.
Return the only live connection without prompting when it is the default
socket, or when no socket is configured.  Otherwise complete over the
live socket names with `pictl-socket' preselected, so a configured socket
is never bypassed; a typed name is connected on demand."
  (let* ((sockets (mapcar #'pictl-connection-socket (pictl-instances)))
         (default (or (pictl--configured-socket) (car sockets))))
    (pictl-connect
     (cond
      ((null sockets) default)
      ((equal sockets (list default)) default)
      (t (completing-read "Pi instance: " sockets
                          nil nil nil nil default))))))

;;;###autoload
(defun pictl-set-text (process text)
  "Replace the Pi prompt draft of PROCESS with TEXT."
  (interactive (list (pictl--read-process) (read-string "Draft: ")))
  (pictl--request process "editor.set" (list (cons 'text text)))
  (message "Pictl: draft set"))

;;;###autoload
(defun pictl-set-region (process start end)
  "Replace the draft of PROCESS with the region between START and END."
  (interactive (list (pictl--read-process) (region-beginning) (region-end)))
  (pictl-set-text process (buffer-substring-no-properties start end)))

;;;###autoload
(defun pictl-insert-text (process text)
  "Send PROCESS TEXT to insert at its prompt cursor."
  (interactive (list (pictl--read-process) (read-string "Insert: ")))
  (pictl--request process "editor.insert" (list (cons 'text text)))
  (message "Pictl: draft inserted"))

;;;###autoload
(defun pictl-insert-region (process start end)
  "Send PROCESS the region between START and END to insert at its cursor."
  (interactive (list (pictl--read-process) (region-beginning) (region-end)))
  (pictl-insert-text process (buffer-substring-no-properties start end)))

;;;###autoload
(defun pictl-submit (process)
  "Submit the Pi prompt draft of PROCESS as if Enter were pressed."
  (interactive (list (pictl--read-process)))
  (let ((response (pictl--request process "editor.submit")))
    (if (eq t (alist-get 'submitted response))
        (message "Pictl: submitted")
      (message "Pictl: draft is empty; nothing submitted"))))

;;;###autoload
(defun pictl-clear (process)
  "Clear the Pi prompt draft of PROCESS."
  (interactive (list (pictl--read-process)))
  (pictl--request process "editor.clear")
  (message "Pictl: draft cleared"))

;;;###autoload
(defun pictl-state (process)
  "Print a short summary of PROCESS, its prompt and its dialogs."
  (interactive (list (pictl--read-process)))
  (let* ((response (pictl--request process "state"))
         (editor (alist-get 'editor response))
         (dialogs (alist-get 'dialogs response)))
    (message "Pictl: %d chars, focused=%s, %d dialog(s)"
             (length (or (alist-get 'text editor) ""))
             (if (eq t (alist-get 'focused editor)) "yes" "no")
             (length dialogs))
    response))

;;;###autoload
(defun pictl-list-dialogs (process)
  "Return the open dialogs of PROCESS.
When called interactively, also show their ids and kinds."
  (interactive (list (pictl--read-process)))
  (let ((dialogs (alist-get 'dialogs (pictl--request process "dialog.list"))))
    (when (called-interactively-p 'interactive)
      (if dialogs
          (message "Pictl: %s"
                   (mapconcat #'pictl--dialog-label dialogs ", "))
        (message "Pictl: no open dialogs")))
    dialogs))

(defun pictl--dialog-label (dialog)
  "Return a one-line label for DIALOG."
  (let ((title (alist-get 'title dialog)))
    (format "#%s %s%s"
            (alist-get 'id dialog)
            (alist-get 'kind dialog)
            (if (and title (not (string-empty-p title)))
                (format " — %s" title)
              ""))))

(defun pictl--find-dialog (process dialog-id)
  "Return PROCESS's open dialog with DIALOG-ID, or nil."
  (seq-find (lambda (dialog)
              (equal (alist-get 'id dialog) dialog-id))
            (pictl-list-dialogs process)))

(defun pictl--answerable-dialogs (dialogs)
  "Return the dialogs in DIALOGS that the server accepts commands for.
Only the top dialog of a stack can be answered, cancelled, keyed or
rendered; the server marks it with `focused' t and rejects the rest with
`not_top'.  Fall back to DIALOGS when the server sends no flag."
  (or (seq-filter (lambda (dialog) (eq t (alist-get 'focused dialog)))
                  dialogs)
      dialogs))

(defun pictl--read-dialog-id (process)
  "Read the id of a dialog on PROCESS the server will accept a command for."
  (let ((dialogs (pictl--answerable-dialogs (pictl-list-dialogs process))))
    (unless dialogs
      (user-error "Pictl: no open dialogs"))
    (if (= 1 (length dialogs))
        (alist-get 'id (car dialogs))
      (let ((choices (mapcar (lambda (dialog)
                               (cons (pictl--dialog-label dialog)
                                     (alist-get 'id dialog)))
                             dialogs)))
        (cdr (assoc (completing-read "Dialog: " choices nil t)
                    choices))))))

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
(defun pictl-answer-dialog (process dialog-id value)
  "Answer PROCESS's dialog DIALOG-ID with VALUE.
A select takes one of its option strings, a confirm takes t or
`:json-false', input and editor take a string, and a custom or rpiv
dialog takes an arbitrary JSON value."
  (interactive
   (let* ((process (pictl--read-process))
          (id (pictl--read-dialog-id process))
          (dialog (pictl--find-dialog process id)))
     (list process id (pictl--read-answer (alist-get 'kind dialog) dialog))))
  (pictl--request process "dialog.answer"
                  (list (cons 'dialogId dialog-id)
                        (cons 'value value)))
  (message "Pictl: dialog %s answered" dialog-id))

;;;###autoload
(defun pictl-cancel-dialog (process dialog-id)
  "Cancel PROCESS's dialog DIALOG-ID."
  (interactive (let ((process (pictl--read-process)))
                 (list process (pictl--read-dialog-id process))))
  (pictl--request process "dialog.cancel" (list (cons 'dialogId dialog-id)))
  (message "Pictl: dialog %s cancelled" dialog-id))

;;;###autoload
(defun pictl-keys (process dialog-id keys)
  "Send PROCESS's dialog DIALOG-ID the keys in KEYS.
KEYS is a list of key names such as \"down\", \"enter\" or a literal
string.  A key name follows the Pi key syntax."
  (interactive
   (let ((process (pictl--read-process)))
     (list process
           (pictl--read-dialog-id process)
           (split-string (read-string "Keys: ") "[ \t]+" t))))
  (unless keys
    (user-error "Pictl: no keys given"))
  (let ((response (pictl--request process "dialog.keys"
                                  (list (cons 'dialogId dialog-id)
                                        (cons 'keys keys)))))
    (message "Pictl: %s key(s) delivered"
             (alist-get 'keys response))))

;;;###autoload
(defun pictl-screen-dialog (process dialog-id)
  "Show the rendered screen of PROCESS's dialog DIALOG-ID."
  (interactive (let ((process (pictl--read-process)))
                 (list process (pictl--read-dialog-id process))))
  (let* ((response (pictl--request process "dialog.screen"
                                   (list (cons 'dialogId dialog-id))))
         (lines (alist-get 'lines response)))
    (with-current-buffer (get-buffer-create
                          (format "*pictl-dialog %s*"
                                  (pictl-connection-socket process)))
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert (mapconcat #'identity lines "\n"))
        (goto-char (point-min)))
      (special-mode)
      (display-buffer (current-buffer)))))

(defun pictl-event-log (event)
  "Log EVENT from the pictl socket in the echo area."
  (message "Pictl %s: %s"
           (pictl-connection-socket (alist-get 'pictl-process event))
           (alist-get 'event event)))

(provide 'pictl)
;;; pictl.el ends here
