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
;; `pictl-event-functions' receives every event the server sends, including
;; `dialog.open' and `dialog.close'.  A user interface can build on that
;; hook; the commands here cover the common operations.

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
  "Pictl socket to talk to.
A string is either an abstract socket name, with an optional leading
`@', or a filesystem path.  Nil means use the PICTL_SOCKET environment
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
key, for example `dialog.open' or `dialog.close'.  Keep the hook quick:
it runs inside the process filter."
  :type 'hook)

(defvar pictl--process nil
  "Live pictl process, or nil.")

(defvar pictl--buffer ""
  "Unparsed bytes from the pictl process.")

(defvar pictl--next-id 0
  "Next request id.")

(defvar pictl--pending nil
  "Alist of request id to a (ID . RESPONSE) cell.
The cdr stays nil until the response arrives.")

(defvar pictl--socket nil
  "Socket value the live process was started for.")

(defvar pictl--stderr-buffer nil
  "Buffer collecting socat diagnostics, or nil.")

(defvar pictl--last-error nil
  "Error text from the last response that carried no request id, or nil.
The server sends such a response before it drops an oversized or
unparsable request line, and there is no pending request to fill.")

(define-error 'pictl-error "Pictl error")

(defun pictl-request (op &optional fields)
  "Send OP with FIELDS to pictl and return the response alist.
FIELDS is an alist appended to the request object.  Signal `pictl-error'
when the server answers with an error, or when the connection fails or
times out."
  (pictl--request op fields))

(defun pictl--request (op &optional fields)
  "Send OP with FIELDS and return the response alist.
Signal `pictl-error' on a server error, a closed connection or a timeout."
  (let* ((process (pictl--ensure-process))
         (id (cl-incf pictl--next-id))
         (line (pictl--request-line id op fields))
         (cell (cons id nil))
         (deadline (+ (float-time) pictl-timeout)))
    (setq pictl--last-error nil)
    (push cell pictl--pending)
    (unwind-protect
        (progn
          (condition-case err
              (process-send-string process line)
            (error
             (signal 'pictl-error
                     (list (format "Pictl: send failed: %s%s"
                                   (error-message-string err)
                                   (pictl--stderr-text))))))
          (while (and (null (cdr cell))
                      (process-live-p process)
                      (< (float-time) deadline))
            (accept-process-output process 0.1))
          (unless (cdr cell)
            (if (process-live-p process)
                (signal 'pictl-error
                        (list (format "Pictl: timed out after %s seconds"
                                      pictl-timeout)))
              (signal 'pictl-error
                      (list (format "Pictl: connection closed%s%s"
                                    (if pictl--last-error
                                        (format ": %s" pictl--last-error)
                                      "")
                                    (pictl--stderr-text))))))
          (pictl--check-response (cdr cell)))
      (setq pictl--pending (delq cell pictl--pending)))))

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
Strip one leading `@' from an abstract name.  A value starting with `/'
is a filesystem path; anything else must match a conservative abstract
name charset so socat parses it as one address."
  (let ((value (or pictl-socket (getenv "PICTL_SOCKET"))))
    (when (or (null value) (string-empty-p value))
      (user-error "Pictl: set PICTL_SOCKET or customize `pictl-socket'"))
    (when (string-prefix-p "@" value)
      (setq value (substring value 1)))
    (cond
     ((string-prefix-p "/" value) value)
     ((string-match-p "\\`[A-Za-z0-9_.-]+\\'" value) value)
     (t (user-error "Pictl: invalid socket name %S" value)))))

(defun pictl--ensure-process ()
  "Return a live pictl process, connecting when needed."
  (let ((socket (pictl--socket-value)))
    (unless (and pictl--process
                 (process-live-p pictl--process)
                 (equal pictl--socket socket))
      (pictl-disconnect)
      (setq pictl--socket socket)
      (condition-case err
          (setq pictl--process (pictl--start-process socket))
        (error
         (pictl-disconnect)
         (signal 'pictl-error
                 (list (format "Pictl: cannot connect to %s: %s"
                               socket (error-message-string err))))))
      (accept-process-output pictl--process 0.2)
      (unless (process-live-p pictl--process)
        (let ((stderr (pictl--stderr-text)))
          (pictl-disconnect)
          (signal 'pictl-error
                  (list (format "Pictl: connection to %s failed%s"
                                socket stderr))))))
    pictl--process))

(defun pictl--start-process (socket)
  "Start a process for SOCKET and return it.
A filesystem path uses a local network socket.  An abstract name goes
through socat, because Emacs cannot address the abstract namespace."
  (if (string-prefix-p "/" socket)
      (make-network-process :name "pictl"
                            :buffer nil
                            :family 'local
                            :service socket
                            :coding 'utf-8-unix
                            :noquery t
                            :filter #'pictl--filter
                            :sentinel #'pictl--sentinel)
    (unless (executable-find pictl-socat-program)
      (user-error "Pictl: `%s' not found; install socat"
                  pictl-socat-program))
    (setq pictl--stderr-buffer (generate-new-buffer " *pictl-socat-stderr*"))
    (make-process :name "pictl"
                  :buffer nil
                  :command (list pictl-socat-program
                                 "-"
                                 (concat "ABSTRACT-CONNECT:" socket))
                  :connection-type 'pipe
                  :coding 'utf-8-unix
                  :noquery t
                  :stderr pictl--stderr-buffer
                  :filter #'pictl--filter
                  :sentinel #'pictl--sentinel)))

(defun pictl--filter (_process chunk)
  "Accumulate CHUNK and dispatch every complete protocol line."
  (setq pictl--buffer (concat pictl--buffer chunk))
  (let (newline)
    (while (setq newline (string-match "\n" pictl--buffer))
      (let ((line (substring pictl--buffer 0 newline)))
        (setq pictl--buffer (substring pictl--buffer (1+ newline)))
        (unless (string-empty-p (string-trim line))
          (pictl--handle-line line))))))

(defun pictl--handle-line (line)
  "Dispatch one protocol LINE to a pending request or an event hook."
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
         (event (pictl--run-event parsed))
         (id (let ((cell (assoc id pictl--pending)))
               (when cell
                 (setcdr cell parsed))))
         ;; The server drops an oversized or unparsable line and sends this
         ;; error before it closes the connection, so there is no cell to fill.
         ((and (alist-get 'error parsed)
               (not (eq t (alist-get 'ok parsed))))
          (setq pictl--last-error (pictl--error-text parsed)))
         (t nil)))
    (error
     (message "Pictl: bad line: %s" (error-message-string err)))))

(defun pictl--run-event (event)
  "Run `pictl-event-functions' with EVENT, isolating hook errors."
  (condition-case err
      (run-hook-with-args 'pictl-event-functions event)
    (error
     (message "Pictl: event hook failed: %s" (error-message-string err)))))

(defun pictl--sentinel (process _event)
  "Clear the live process when PROCESS stops."
  (when (and (eq process pictl--process)
             (not (process-live-p process)))
    (setq pictl--process nil)))

(defun pictl--stderr-text ()
  "Return socat diagnostics as a prefixed string, or an empty string.
Emacs also writes its own `Process ...' notices into the buffer, so drop
those lines instead of reporting them as socat output."
  (if (not (buffer-live-p pictl--stderr-buffer))
      ""
    (let ((text (string-trim
                 (string-join
                  (seq-remove (lambda (line) (string-prefix-p "Process " line))
                              (split-string
                               (with-current-buffer pictl--stderr-buffer
                                 (buffer-string))
                               "\n"))
                  "\n"))))
      (if (string-empty-p text) "" (format ": %s" text)))))

;;;###autoload
(defun pictl-disconnect ()
  "Close the connection to pictl."
  (interactive)
  (when (process-live-p pictl--process)
    (delete-process pictl--process))
  (setq pictl--process nil
        pictl--buffer ""
        pictl--pending nil
        pictl--socket nil)
  (when (buffer-live-p pictl--stderr-buffer)
    (kill-buffer pictl--stderr-buffer))
  (setq pictl--stderr-buffer nil))

(add-hook 'kill-emacs-hook #'pictl-disconnect)

;;;###autoload
(defun pictl-set-text (text)
  "Replace the Pi prompt draft with TEXT."
  (interactive "sDraft: ")
  (pictl--request "editor.set" (list (cons 'text text)))
  (message "Pictl: draft set"))

;;;###autoload
(defun pictl-set-region (start end)
  "Replace the Pi prompt draft with the region between START and END."
  (interactive "r")
  (pictl-set-text (buffer-substring-no-properties start end)))

;;;###autoload
(defun pictl-insert-text (text)
  "Insert TEXT at the Pi prompt cursor."
  (interactive "sInsert: ")
  (pictl--request "editor.insert" (list (cons 'text text)))
  (message "Pictl: draft inserted"))

;;;###autoload
(defun pictl-insert-region (start end)
  "Insert the region between START and END at the Pi prompt cursor."
  (interactive "r")
  (pictl-insert-text (buffer-substring-no-properties start end)))

;;;###autoload
(defun pictl-submit ()
  "Submit the Pi prompt draft as if Enter were pressed."
  (interactive)
  (let ((response (pictl--request "editor.submit")))
    (if (eq t (alist-get 'submitted response))
        (message "Pictl: submitted")
      (message "Pictl: draft is empty; nothing submitted"))))

;;;###autoload
(defun pictl-clear ()
  "Clear the Pi prompt draft."
  (interactive)
  (pictl--request "editor.clear")
  (message "Pictl: draft cleared"))

;;;###autoload
(defun pictl-state ()
  "Print a short summary of the Pi prompt and dialogs."
  (interactive)
  (let* ((response (pictl--request "state"))
         (editor (alist-get 'editor response))
         (dialogs (alist-get 'dialogs response)))
    (message "Pictl: %d chars, focused=%s, %d dialog(s)"
             (length (or (alist-get 'text editor) ""))
             (if (eq t (alist-get 'focused editor)) "yes" "no")
             (length dialogs))
    response))

;;;###autoload
(defun pictl-list-dialogs ()
  "Return the open pictl dialogs.
When called interactively, also show their ids and kinds."
  (interactive)
  (let ((dialogs (alist-get 'dialogs (pictl--request "dialog.list"))))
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

(defun pictl--find-dialog (dialog-id)
  "Return the open dialog with DIALOG-ID, or nil."
  (seq-find (lambda (dialog)
              (equal (alist-get 'id dialog) dialog-id))
            (pictl-list-dialogs)))

(defun pictl--answerable-dialogs (dialogs)
  "Return the dialogs in DIALOGS that the server accepts commands for.
Only the top dialog of a stack can be answered, cancelled, keyed or
rendered; the server marks it with `focused' t and rejects the rest with
`not_top'.  Fall back to DIALOGS when the server sends no flag."
  (or (seq-filter (lambda (dialog) (eq t (alist-get 'focused dialog)))
                  dialogs)
      dialogs))

(defun pictl--read-dialog-id ()
  "Read the id of a dialog the server will accept a command for."
  (let ((dialogs (pictl--answerable-dialogs (pictl-list-dialogs))))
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
(defun pictl-answer-dialog (dialog-id value)
  "Answer DIALOG-ID with VALUE.
A select takes one of its option strings, a confirm takes t or
`:json-false', input and editor take a string, and a custom or rpiv
dialog takes an arbitrary JSON value."
  (interactive
   (let* ((id (pictl--read-dialog-id))
          (dialog (pictl--find-dialog id)))
     (list id (pictl--read-answer (alist-get 'kind dialog) dialog))))
  (pictl--request "dialog.answer"
                  (list (cons 'dialogId dialog-id)
                        (cons 'value value)))
  (message "Pictl: dialog %s answered" dialog-id))

;;;###autoload
(defun pictl-cancel-dialog (dialog-id)
  "Cancel DIALOG-ID."
  (interactive (list (pictl--read-dialog-id)))
  (pictl--request "dialog.cancel" (list (cons 'dialogId dialog-id)))
  (message "Pictl: dialog %s cancelled" dialog-id))

;;;###autoload
(defun pictl-keys (dialog-id keys)
  "Send DIALOG-ID the keys in KEYS.
KEYS is a list of key names such as \"down\", \"enter\" or a literal
string.  A key name follows the Pi key syntax."
  (interactive
   (list (pictl--read-dialog-id)
         (split-string (read-string "Keys: ") "[ \t]+" t)))
  (unless keys
    (user-error "Pictl: no keys given"))
  (let ((response (pictl--request "dialog.keys"
                                  (list (cons 'dialogId dialog-id)
                                        (cons 'keys keys)))))
    (message "Pictl: %s key(s) delivered"
             (alist-get 'keys response))))

;;;###autoload
(defun pictl-screen-dialog (dialog-id)
  "Show the rendered screen of DIALOG-ID."
  (interactive (list (pictl--read-dialog-id)))
  (let* ((response (pictl--request "dialog.screen"
                                   (list (cons 'dialogId dialog-id))))
         (lines (alist-get 'lines response)))
    (with-current-buffer (get-buffer-create "*pictl-dialog*")
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert (mapconcat #'identity lines "\n"))
        (goto-char (point-min)))
      (special-mode)
      (display-buffer (current-buffer)))))

(defun pictl-event-log (event)
  "Log EVENT from the pictl socket in the echo area."
  (message "Pictl: %s" (alist-get 'event event)))

(provide 'pictl)
;;; pictl.el ends here
