;;; pictl-test.el --- Tests for pictl -*- lexical-binding: t; -*-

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

;;; Commentary:

;; ERT tests for the transport-independent helpers: socket resolution,
;; request encoding, response and event dispatch, instance state, the
;; session and event structures, session files, the collapsed view, the
;; session table, and the start and stop lifecycle.  A pipe process
;; stands in for a transport, and session files are temporary files, so
;; no Pi, socat or network is involved.

;;; Code:

(require 'cl-lib)
(require 'ert)
(require 'json)
(require 'pictl)

(define-error 'pictl-test-prompt "An interactive prompt was reached")

(defun pictl-test-make-instance (socket)
  "Return a live test instance for SOCKET whose transport is a pipe.
The pipe is registered with the instance through the back-pointer, as a
real transport is."
  (let* ((process (make-pipe-process :name (format "pictl-test-%s" socket)
                                     :buffer nil
                                     :noquery t
                                     :sentinel #'pictl--sentinel))
         (instance (pictl--make-instance :socket socket
                                         :process process
                                         :connected t
                                         :buffer ""
                                         :pending nil)))
    (process-put process 'pictl--instance instance)
    instance))

(defmacro pictl-test-with-instance (&rest body)
  "Run BODY with `instance' bound to a tracked test instance.
`process' is its pipe transport and `pictl--instances' holds the
instance alone."
  (declare (indent 0) (debug t))
  `(let* ((instance (pictl-test-make-instance "test"))
          (process (pictl-instance-process instance))
          (pictl--instances (list instance))
          (pictl--sessions nil))
     (unwind-protect
         (progn ,@body)
       (mapc (lambda (each)
               (let ((transport (pictl-instance-process each)))
                 (when (process-live-p transport)
                   (delete-process transport))))
             pictl--instances)
       (setq pictl--instances nil))))

(ert-deftest pictl-test-normalize-socket-strips-at ()
  (should (equal (pictl--normalize-socket "@main") "main")))

(ert-deftest pictl-test-normalize-socket-keeps-path ()
  (should (equal (pictl--normalize-socket "/tmp/pictl.sock")
                 "/tmp/pictl.sock")))

(ert-deftest pictl-test-normalize-socket-rejects-bad-name ()
  (should-error (pictl--normalize-socket "a/b") :type 'user-error))

(ert-deftest pictl-test-normalize-socket-rejects-empty ()
  (should-error (pictl--normalize-socket "") :type 'user-error))

(ert-deftest pictl-test-request-line ()
  (let* ((instance (pictl--make-instance :socket "test"))
         (line (pictl--request-line instance 7 "editor.set" '((text . "hi"))))
         (parsed (json-parse-string (string-trim line)
                                    :object-type 'alist
                                    :array-type 'list)))
    (should (equal (alist-get 'id parsed) 7))
    (should (equal (alist-get 'op parsed) "editor.set"))
    (should (equal (alist-get 'text parsed) "hi"))))

(ert-deftest pictl-test-request-line-for-rpc ()
  (let* ((instance (pictl--make-instance :socket "rpc:pi" :protocol 'rpc))
         (line (pictl--request-line instance "3" "prompt" '((message . "hi"))))
         (parsed (json-parse-string (string-trim line)
                                    :object-type 'alist
                                    :array-type 'list)))
    (should (equal (alist-get 'type parsed) "prompt"))
    (should-not (alist-get 'op parsed))
    (should (equal (alist-get 'id parsed) "3"))
    (should (equal (alist-get 'message parsed) "hi"))))

(ert-deftest pictl-test-request-ids-are-strings-on-rpc ()
  (let ((instance (pictl--make-instance :socket "rpc:pi" :protocol 'rpc)))
    (should (equal (pictl--next-id instance) "1"))))

(ert-deftest pictl-test-request-line-keeps-json-false ()
  (let* ((instance (pictl--make-instance :socket "test"))
         (line (pictl--request-line instance 1 "dialog.answer"
                                    '((value . :json-false))))
         (parsed (json-parse-string (string-trim line)
                                    :object-type 'alist
                                    :false-object :json-false)))
    (should (eq (alist-get 'value parsed) :json-false))))

(ert-deftest pictl-test-filter-splits-lines ()
  (pictl-test-with-instance
    (setf (pictl-instance-pending instance) (list (cons 1 nil)))
    (pictl--filter process "{\"id\":1,")
    (should-not (cdr (assoc 1 (pictl-instance-pending instance))))
    (pictl--filter process "\"type\":\"response\",\"success\":true}\n")
    (should (eq t (alist-get 'success
                             (cdr (assoc 1
                                         (pictl-instance-pending
                                          instance))))))))

(ert-deftest pictl-test-filter-keeps-partial-line ()
  (pictl-test-with-instance
    (pictl--filter process "{\"id\":1")
    (should (equal (pictl-instance-buffer instance) "{\"id\":1"))))

(ert-deftest pictl-test-filter-ignores-foreign-process ()
  (pictl-test-with-instance
    (let ((other (make-pipe-process :name "pictl-test-foreign"
                                    :buffer nil
                                    :noquery t
                                    :sentinel #'ignore)))
      (unwind-protect
          (progn
            (pictl--filter other "not json\n")
            (should (equal (pictl-instance-buffer instance) "")))
        (delete-process other)))))

(ert-deftest pictl-test-handle-response ()
  (pictl-test-with-instance
    (setf (pictl-instance-pending instance) (list (cons 7 nil)))
    (pictl--handle-line instance process
                        "{\"id\":7,\"type\":\"response\",\"success\":true,\"data\":{\"text\":\"hi\"}}")
    (should (equal (alist-get 'text
                              (alist-get 'data
                                         (cdr (assoc 7
                                                     (pictl-instance-pending
                                                      instance)))))
                   "hi"))))

(ert-deftest pictl-test-handle-event-names-instance ()
  (pictl-test-with-instance
    (let* ((seen nil)
           (pictl-event-functions (list (lambda (event) (push event seen)))))
      (pictl--handle-line instance process
                          "{\"type\":\"dialog.open\",\"dialog\":{\"id\":3}}")
      (should (equal (alist-get 'type (car seen)) "dialog.open"))
      (should (equal (alist-get 'id (alist-get 'dialog (car seen))) 3))
      (should (eq (alist-get 'pictl-instance (car seen)) instance))
      (should (eq (alist-get 'pictl-process (car seen)) process)))))

(ert-deftest pictl-test-check-response-ok ()
  (let* ((response '((id . 1) (type . "response") (success . t)
                     (data (text . "x"))))
         (checked (pictl--check-response response)))
    (should (eq t (alist-get 'success checked)))
    (should (equal "x" (alist-get 'text checked)))))

(ert-deftest pictl-test-check-response-error ()
  (should-error
   (pictl--check-response
    '((type . "response")
      (success . :json-false)
      (error . ((code . "not_open") (message . "no")))))
   :type 'pictl-error))

(ert-deftest pictl-test-check-response-error-string ()
  (should-error
   (pictl--check-response
    '((type . "response")
      (success . :json-false)
      (error . "Model not found: invalid/model")))
   :type 'pictl-error))

(ert-deftest pictl-test-answerable-dialogs-keeps-top ()
  (let ((dialogs '(((id . 1) (kind . "select") (focused . :json-false))
                   ((id . 2) (kind . "confirm") (focused . t)))))
    (should (equal (alist-get 'id (car (pictl--answerable-dialogs dialogs)))
                   2))))

(ert-deftest pictl-test-answerable-dialogs-without-flag ()
  (let ((dialogs '(((id . 1) (kind . "select")) ((id . 2) (kind . "input")))))
    (should (equal (pictl--answerable-dialogs dialogs) dialogs))))

(ert-deftest pictl-test-handle-idless-error ()
  (pictl-test-with-instance
    (pictl--handle-line
     instance process
     "{\"type\":\"response\",\"success\":false,\"error\":{\"code\":\"too_large\",\"message\":\"line exceeds 1 MiB\"}}")
    (should (equal (pictl-instance-last-error instance)
                   "line exceeds 1 MiB (too_large)"))))

(ert-deftest pictl-test-stderr-drops-sentinel-noise ()
  (pictl-test-with-instance
    (let ((stderr (generate-new-buffer " *pictl-test-stderr*")))
      (unwind-protect
          (progn
            (setf (pictl-instance-stderr-buffer instance) stderr)
            (with-current-buffer stderr
              (insert "socat: Connection refused\n\nProcess pictl test stderr finished\n"))
            (should (equal (pictl--stderr-text instance)
                           ": socat: Connection refused")))
        (kill-buffer stderr)))))

(ert-deftest pictl-test-stderr-text-without-buffer ()
  (pictl-test-with-instance
    (should (equal (pictl--stderr-text instance) ""))))

(ert-deftest pictl-test-sentinel-keeps-diagnostics ()
  (pictl-test-with-instance
    (let ((stderr (generate-new-buffer " *pictl-test-stderr*")))
      (setf (pictl-instance-stderr-buffer instance) stderr)
      (with-current-buffer stderr
        (insert "socat: Connection refused\n"))
      (delete-process process)
      (should-not (buffer-live-p stderr))
      (should-not (pictl-instance-stderr-buffer instance))
      (should (equal (pictl--stderr-text instance)
                     ": socat: Connection refused")))))

(ert-deftest pictl-test-instances-returns-registry ()
  (pictl-test-with-instance
    (should (equal (pictl-instances) (list instance)))))

(ert-deftest pictl-test-sentinel-reaps-instance ()
  (pictl-test-with-instance
    (delete-process process)
    (should-not (pictl-instances))
    (should-not (pictl-instance-process instance))))

(ert-deftest pictl-test-sentinel-kills-the-launcher ()
  (let* ((launcher (make-pipe-process :name "pictl-test-launcher"
                                      :buffer nil
                                      :noquery t
                                      :sentinel #'ignore))
         (instance (pictl--make-instance :socket "test"
                                         :start-process launcher
                                         :connected t
                                         :buffer ""
                                         :pending nil))
         (pictl--instances (list instance))
         (pictl--sessions nil)
         (transport (make-pipe-process :name "pictl-test-transport"
                                       :buffer nil
                                       :noquery t
                                       :sentinel #'pictl--sentinel)))
    (unwind-protect
        (progn
          (process-put transport 'pictl--instance instance)
          (setf (pictl-instance-process instance) transport)
          (delete-process transport)
          (should-not (process-live-p launcher))
          (should-not (pictl-instance-start-process instance))
          (should-not (pictl-instances)))
      (delete-process launcher)
      (delete-process transport))))

(ert-deftest pictl-test-failed-connect-keeps-the-instance ()
  (let* ((instance (pictl--make-instance :socket "test" :buffer "" :pending nil))
         (pictl--instances (list instance))
         (pictl--sessions nil)
         (stderr (generate-new-buffer " *pictl-test-stderr*"))
         (dead (make-pipe-process :name "pictl-test-dead"
                                  :buffer nil
                                  :noquery t
                                  :sentinel #'pictl--sentinel)))
    (delete-process dead)
    (setf (pictl-instance-stderr-buffer instance) stderr)
    (with-current-buffer stderr
      (insert "socat: Connection refused\n"))
    (unwind-protect
        (progn
          (cl-letf (((symbol-function 'pictl--open)
                     (lambda (_instance) dead)))
            (should-error (pictl--transport instance) :type 'pictl-error))
          (should (equal (pictl-instances) (list instance)))
          (should-not (pictl-instance-process instance))
          (should-not (buffer-live-p stderr))
          (should (equal (pictl--stderr-text instance)
                         ": socat: Connection refused")))
      (when (buffer-live-p stderr)
        (kill-buffer stderr)))))

(ert-deftest pictl-test-stop-requires-an-instance ()
  (should-error (pictl-stop nil) :type 'user-error))

(ert-deftest pictl-test-start-binds-socket-for-the-launcher ()
  (let* (seen
         (pictl-start-function (lambda () (setq seen (getenv "PICTL_SOCKET"))))
         (pictl--instances nil)
         (pictl--sessions nil))
    (let ((instance (pictl-start "main")))
      (should (equal seen "main"))
      (should (equal (pictl-instance-socket instance) "main"))
      (should (equal (pictl-instances) (list instance))))))

(ert-deftest pictl-test-start-normalizes-socket ()
  (let ((pictl-start-function #'ignore)
        (pictl--instances nil)
        (pictl--sessions nil))
    (should (equal (pictl-instance-socket (pictl-start "@main")) "main"))))

(ert-deftest pictl-test-start-requires-a-socket ()
  (let ((pictl-start-function #'ignore)
        (pictl--instances nil)
        (pictl--sessions nil))
    (should-error (pictl-start nil) :type 'user-error)))

(ert-deftest pictl-test-start-requires-a-launcher ()
  (let ((pictl-start-function nil)
        (pictl--instances nil)
        (pictl--sessions nil))
    (should-error (pictl-start "main") :type 'user-error)))

(ert-deftest pictl-test-start-refuses-duplicate-socket ()
  (let* ((started 0)
         (pictl-start-function (lambda () (cl-incf started)))
         (pictl--instances nil)
         (pictl--sessions nil))
    (pictl-start "main")
    (should-error (pictl-start "main") :type 'user-error)
    (should (= started 1))
    (should (= 1 (length (pictl-instances))))))

(ert-deftest pictl-test-start-keeps-the-launcher-process ()
  (let* ((launcher (make-pipe-process :name "pictl-test-launcher"
                                      :buffer nil
                                      :noquery t
                                      :sentinel #'ignore))
         (pictl-start-function (lambda () launcher))
         (pictl--instances nil)
         (pictl--sessions nil))
    (unwind-protect
        (should (eq (pictl-instance-start-process (pictl-start "main"))
                    launcher))
      (delete-process launcher))))

(ert-deftest pictl-test-stop-kills-the-launcher-and-closes-the-socket ()
  (let* ((launcher (make-pipe-process :name "pictl-test-launcher"
                                      :buffer nil
                                      :noquery t
                                      :sentinel #'ignore))
         (pictl-start-function (lambda () launcher))
         (pictl--instances nil)
         (pictl--sessions nil))
    (unwind-protect
        (let* ((instance (pictl-start "main"))
               (transport (make-pipe-process :name "pictl-test-transport"
                                             :buffer nil
                                             :noquery t
                                             :sentinel #'pictl--sentinel)))
          (process-put transport 'pictl--instance instance)
          (setf (pictl-instance-process instance) transport
                (pictl-instance-connected instance) t)
          (pictl-stop instance)
          (should-not (process-live-p launcher))
          (should-not (process-live-p transport))
          (should-not (pictl-instances)))
      (delete-process launcher))))

(ert-deftest pictl-test-transport-reuses-the-live-process ()
  (pictl-test-with-instance
    (should (eq (pictl--transport instance) process))))

(ert-deftest pictl-test-transport-opens-on-demand ()
  (let* ((instance (pictl--make-instance :socket "test" :buffer "" :pending nil))
         (pictl--instances (list instance))
         (pictl--sessions nil)
         (opened (make-pipe-process :name "pictl-test-opened"
                                    :buffer nil
                                    :noquery t
                                    :sentinel #'ignore)))
    (unwind-protect
        (cl-letf (((symbol-function 'pictl--open) (lambda (_instance) opened)))
          (should (eq (pictl--transport instance) opened))
          (should (eq (pictl-instance-process instance) opened)))
      (delete-process opened))))

(ert-deftest pictl-test-reaped-instance-does-not-reconnect ()
  (pictl-test-with-instance
    (delete-process process)
    (let (opened)
      (cl-letf (((symbol-function 'pictl--open)
                 (lambda (_instance) (setq opened t) process)))
        (should-error (pictl--transport instance) :type 'pictl-error))
      (should-not opened))))

(ert-deftest pictl-test-request-requires-an-instance ()
  (should-error (pictl-request nil "state") :type 'user-error))

(ert-deftest pictl-test-read-instance-uses-the-lone-one ()
  (pictl-test-with-instance
    (cl-letf (((symbol-function 'completing-read)
               (lambda (&rest _) (signal 'pictl-test-prompt nil))))
      (should (eq (pictl--read-instance) instance)))))

(ert-deftest pictl-test-read-instance-prompts-among-instances ()
  (pictl-test-with-instance
    (let ((other (pictl-test-make-instance "other"))
          asked)
      (unwind-protect
          (progn
            (push other pictl--instances)
            (cl-letf (((symbol-function 'completing-read)
                       (lambda (_prompt collection &rest _)
                         (setq asked collection)
                         "other")))
              (should (eq (pictl--read-instance) other)))
            (should (equal (sort (copy-sequence asked) #'string<)
                           '("other" "test"))))
        (delete-process (pictl-instance-process other))))))

(ert-deftest pictl-test-read-instance-requires-one ()
  (let ((pictl--instances nil))
    (cl-letf (((symbol-function 'completing-read)
               (lambda (&rest _) (signal 'pictl-test-prompt nil))))
      (should-error (pictl--read-instance) :type 'user-error))))

(defun pictl-test-capture-request-id (instance)
  "Return the request id INSTANCE uses, with a fake transport."
  (let ((line nil))
    (cl-letf (((symbol-function 'pictl--transport)
               (lambda (_instance) (pictl-instance-process instance)))
              ((symbol-function 'process-send-string)
               (lambda (_process string) (setq line string)))
              ((symbol-function 'accept-process-output)
               (lambda (_process &rest _)
                 (let* ((request (json-parse-string (string-trim line)
                                                    :object-type 'alist))
                        (id (alist-get 'id request))
                        (cell (assoc id (pictl-instance-pending instance))))
                   (setcdr cell (list (cons 'id id)
                                      (cons 'type "response")
                                      (cons 'success t)))))))
      (pictl--request instance "state")
      (alist-get 'id (json-parse-string (string-trim line)
                                        :object-type 'alist)))))

(ert-deftest pictl-test-normalize-socket-rejects-at-path ()
  (should-error (pictl--normalize-socket "@/tmp/pictl.sock")
                :type 'user-error))

(ert-deftest pictl-test-request-line-rejects-reserved-fields ()
  (let ((instance (pictl--make-instance :socket "test"))
        (rpc (pictl--make-instance :socket "rpc:pi" :protocol 'rpc)))
    (should-error (pictl--request-line instance 1 "state" '((id . 2)))
                  :type 'user-error)
    (should-error (pictl--request-line instance 1 "state" '((op . "state")))
                  :type 'user-error)
    (should-error (pictl--request-line rpc 1 "state" '((type . "state")))
                  :type 'user-error)
    (should-error (pictl--request-line instance 1 "state" '(("id" . 2)))
                  :type 'user-error)))

(ert-deftest pictl-test-request-ids-are-per-instance ()
  (pictl-test-with-instance
    (should (= (pictl-test-capture-request-id instance) 1))
    (should (= (pictl-test-capture-request-id instance) 2))
    (let ((other (pictl-test-make-instance "other")))
      (unwind-protect
          (should (= (pictl-test-capture-request-id other) 1))
        (delete-process (pictl-instance-process other))))))

(ert-deftest pictl-test-answerable-dialogs-all-unfocused ()
  (let ((dialogs '(((id . 1) (focused . :json-false))
                   ((id . 2) (focused . :json-false)))))
    (should-not (pictl--answerable-dialogs dialogs))))

(ert-deftest pictl-test-read-dialog-fetches-once ()
  (let ((calls 0)
        (dialog '((id . 1) (kind . "confirm") (focused . t))))
    (cl-letf (((symbol-function 'pictl-list-dialogs)
               (lambda (_instance)
                 (cl-incf calls)
                 (list dialog))))
      (should (eq (pictl--read-dialog nil) dialog))
      (should (= calls 1)))))

(ert-deftest pictl-test-event-hook-error-does-not-stop-later-hooks ()
  (pictl-test-with-instance
    (let ((seen nil))
      (let ((pictl-event-functions
             (list (lambda (_event) (error "Boom"))
                   (lambda (event) (setq seen event)))))
        (pictl--run-event instance '((type . "dialog.open")))
        (should (equal (alist-get 'type seen) "dialog.open"))
        (should (eq (alist-get 'pictl-instance seen) instance))
        (should (eq (alist-get 'pictl-process seen) process))))))

(ert-deftest pictl-test-filter-ignores-stale-process ()
  (pictl-test-with-instance
    (let ((stale (make-pipe-process :name "pictl-test-stale"
                                    :buffer nil
                                    :noquery t
                                    :sentinel #'ignore)))
      (unwind-protect
          (progn
            (process-put stale 'pictl--instance instance)
            (pictl--filter stale "{\"id\":1")
            (should (equal (pictl-instance-buffer instance) "")))
        (delete-process stale)))))

(ert-deftest pictl-test-filter-survives-malformed-line ()
  (pictl-test-with-instance
    (pictl--filter process "not json\n")
    (should (equal (pictl-instance-buffer instance) ""))))

(ert-deftest pictl-test-handle-line-marks-connected ()
  (pictl-test-with-instance
    (setf (pictl-instance-connected instance) nil)
    (pictl--handle-line instance process "not json")
    (should-not (pictl-instance-connected instance))
    (pictl--handle-line instance process "{\"type\":\"snapshot\"}")
    (should (pictl-instance-connected instance))))

(ert-deftest pictl-test-sentinel-before-connect-keeps-instance ()
  (let* ((launcher (make-pipe-process :name "pictl-test-launcher"
                                      :buffer nil
                                      :noquery t
                                      :sentinel #'ignore))
         (instance (pictl--make-instance :socket "test"
                                         :start-process launcher
                                         :buffer ""
                                         :pending nil))
         (pictl--instances (list instance))
         (pictl--sessions nil)
         (transport (make-pipe-process :name "pictl-test-transport"
                                       :buffer nil
                                       :noquery t
                                       :sentinel #'pictl--sentinel))
         (stderr (generate-new-buffer " *pictl-test-stderr*")))
    (process-put transport 'pictl--instance instance)
    (setf (pictl-instance-process instance) transport
          (pictl-instance-stderr-buffer instance) stderr)
    (with-current-buffer stderr
      (insert "socat: Connection refused\n"))
    (unwind-protect
        (progn
          (delete-process transport)
          (should (equal (pictl-instances) (list instance)))
          (should-not (pictl-instance-process instance))
          (should-not (pictl-instance-connected instance))
          (should (process-live-p launcher))
          (should (eq (pictl-instance-start-process instance) launcher))
          (should-not (buffer-live-p stderr))
          (should (equal (pictl--stderr-text instance)
                         ": socat: Connection refused")))
      (when (process-live-p launcher)
        (delete-process launcher))
      (when (process-live-p transport)
        (delete-process transport))
      (when (buffer-live-p stderr)
        (kill-buffer stderr)))))

(ert-deftest pictl-test-stale-sentinel-does-not-clear-current-transport ()
  (let* ((launcher (make-pipe-process :name "pictl-test-launcher"
                                      :buffer nil
                                      :noquery t
                                      :sentinel #'ignore))
         (current (make-pipe-process :name "pictl-test-current"
                                     :buffer nil
                                     :noquery t
                                     :sentinel #'pictl--sentinel))
         (stale (make-pipe-process :name "pictl-test-stale"
                                   :buffer nil
                                   :noquery t
                                   :sentinel #'ignore))
         (instance (pictl--make-instance :socket "test"
                                         :start-process launcher
                                         :process current
                                         :connected t
                                         :buffer ""
                                         :pending nil))
         (pictl--instances (list instance))
         (pictl--sessions nil))
    (process-put current 'pictl--instance instance)
    (delete-process stale)
    (process-put stale 'pictl--instance instance)
    (unwind-protect
        (progn
          (pictl--sentinel stale "finished\n")
          (should (eq (pictl-instance-process instance) current))
          (should (pictl-instance-connected instance))
          (should (process-live-p launcher))
          (should (equal (pictl-instances) (list instance))))
      (when (process-live-p current)
        (delete-process current))
      (when (process-live-p launcher)
        (delete-process launcher)))))

(ert-deftest pictl-test-instances-returns-a-copy ()
  (pictl-test-with-instance
    (should (equal (pictl-instances) (list instance)))
    (should-not (eq (pictl-instances) (pictl-instances)))))

(ert-deftest pictl-test-transport-cleans-dead-current-before-reopen ()
  (let* ((instance (pictl--make-instance :socket "test"
                                         :buffer ""
                                         :pending nil))
         (pictl--instances (list instance))
         (pictl--sessions nil)
         (stderr (generate-new-buffer " *pictl-test-stderr*"))
         (dead (make-pipe-process :name "pictl-test-dead-current"
                                  :buffer nil
                                  :noquery t
                                  :sentinel #'ignore))
         (opened (make-pipe-process :name "pictl-test-opened"
                                    :buffer nil
                                    :noquery t
                                    :sentinel #'ignore)))
    (delete-process dead)
    (process-put dead 'pictl--instance instance)
    (setf (pictl-instance-process instance) dead
          (pictl-instance-stderr-buffer instance) stderr)
    (with-current-buffer stderr
      (insert "socat: old failure\n"))
    (unwind-protect
        (cl-letf (((symbol-function 'pictl--open)
                   (lambda (_instance) opened))
                  ((symbol-function 'accept-process-output) #'ignore))
          (should (eq (pictl--transport instance) opened))
          (should (eq (pictl-instance-process instance) opened))
          (should (equal (pictl-instances) (list instance)))
          (should-not (buffer-live-p stderr))
          (should (equal (pictl--stderr-text instance)
                         ": socat: old failure")))
      (when (process-live-p opened)
        (delete-process opened))
      (when (buffer-live-p stderr)
        (kill-buffer stderr)))))

(ert-deftest pictl-test-transport-dead-established-does-not-reopen ()
  (let* ((instance (pictl--make-instance :socket "test"
                                         :connected t
                                         :buffer ""
                                         :pending nil))
         (pictl--instances (list instance))
         (pictl--sessions nil)
         (dead (make-pipe-process :name "pictl-test-dead-established"
                                  :buffer nil
                                  :noquery t
                                  :sentinel #'ignore))
         (opened nil))
    (delete-process dead)
    (process-put dead 'pictl--instance instance)
    (setf (pictl-instance-process instance) dead)
    (cl-letf (((symbol-function 'pictl--open)
               (lambda (_instance) (setq opened t))))
      (should-error (pictl--transport instance) :type 'pictl-error))
    (should-not opened)
    (should-not (pictl-instances))
    (should-not (pictl-instance-process instance))))

(ert-deftest pictl-test-stop-kills-stderr-buffer ()
  (let* ((instance (pictl--make-instance :socket "test"))
         (pictl--instances (list instance))
         (pictl--sessions nil)
         (stderr (generate-new-buffer " *pictl-test-stderr*")))
    (setf (pictl-instance-stderr-buffer instance) stderr)
    (pictl-stop instance)
    (should-not (buffer-live-p stderr))
    (should-not (pictl-instances))))

;;; Sessions and events

(defun pictl-test-make-session (&rest kinds)
  "Return a session holding the events named by KINDS, oldest first."
  (let ((session (pictl--make-session :socket "test")))
    (dolist (kind kinds)
      (setf (pictl-session-events session)
            (nconc (pictl-session-events session)
                   (list (pictl--make-event
                          :kind kind
                          :time 1.0
                          :payload (list (cons 'event kind)))))))
    session))

(ert-deftest pictl-test-session-is-a-sequence ()
  (let ((session (pictl-test-make-session "snapshot" "dialog.open")))
    (should (seqp session))
    (should (= 2 (seq-length session)))
    (should (equal "snapshot" (pictl-event-kind (seq-elt session 0))))
    (should (equal '("snapshot" "dialog.open")
                   (seq-map #'pictl-event-kind session)))
    (should (equal '("snapshot")
                   (seq-map #'pictl-event-kind
                            (seq-filter (lambda (event)
                                          (equal "snapshot"
                                                 (pictl-event-kind event)))
                                        session))))
    (should (seq-empty-p (pictl-test-make-session)))
    (should-not (eq session (seq-copy session)))
    (should (equal '("dialog.open")
                   (seq-map #'pictl-event-kind (seq-subseq session 1))))
    (should (equal 2 (length (seq-into session 'list))))))

(ert-deftest pictl-test-event-is-a-map ()
  (let ((event (pictl--make-event :kind "snapshot"
                                  :time 3.5
                                  :payload '((dialogs)))))
    (should (mapp event))
    (should (equal "snapshot" (map-elt event 'kind)))
    (should (= 3.5 (map-elt event 'time)))
    (should (equal '((dialogs)) (map-elt event 'payload)))
    (should (eq 'fallback (map-elt event 'missing 'fallback)))
    (should (equal '(kind time payload) (map-keys event)))
    (should (= 3 (map-length event)))
    (should (map-contains-key event 'payload))
    (should-not (map-contains-key event 'nope))
    (should-not (map-empty-p event))))

(ert-deftest pictl-test-event-joins-the-session-log ()
  (pictl-test-with-instance
    (let ((session (pictl--make-session :socket "test")))
      (setf (pictl-instance-session instance) session)
      (pictl--run-event instance '((type . "dialog.open") (dialogs)))
      (should (equal '("dialog.open")
                     (seq-map #'pictl-event-kind session)))
      (should (equal '((type . "dialog.open") (dialogs))
                     (pictl-event-payload (seq-elt session 0))))
      (should (numberp (pictl-event-time (seq-elt session 0)))))))

(ert-deftest pictl-test-event-log-drops-the-oldest ()
  (pictl-test-with-instance
    (let ((session (pictl--make-session :socket "test"))
          (pictl-event-limit 2))
      (setf (pictl-instance-session instance) session)
      (dolist (kind '("one" "two" "three"))
        (pictl--run-event instance (list (cons 'type kind))))
      (should (equal '("two" "three")
                     (seq-map #'pictl-event-kind session))))))

(ert-deftest pictl-test-event-log-keeps-everything-without-a-limit ()
  (pictl-test-with-instance
    (let ((session (pictl--make-session :socket "test"))
          (pictl-event-limit nil))
      (setf (pictl-instance-session instance) session)
      (dolist (kind '("one" "two" "three"))
        (pictl--run-event instance (list (cons 'type kind))))
      (should (= 3 (seq-length session))))))

(ert-deftest pictl-test-sentinel-keeps-the-session ()
  (pictl-test-with-instance
    (let ((session (pictl--make-session :socket "test")))
      (setf (pictl-instance-session instance) session
            (pictl-session-instance session) instance)
      (setq pictl--sessions (list session))
      (delete-process process)
      (should (equal (list session) (pictl-sessions)))
      (should-not (pictl-session-instance session))
      (should-not (pictl-instances)))))

(ert-deftest pictl-test-start-revives-a-dead-session ()
  (let* ((session (pictl--make-session :socket "main"))
         (pictl--sessions (list session))
         (pictl--instances nil)
         (pictl-start-function #'ignore))
    (push (pictl--make-event :kind "snapshot" :time 1.0 :payload '((event . "snapshot")))
          (pictl-session-events session))
    (let ((instance (pictl-start "main")))
      (should (equal (list session) (pictl-sessions)))
      (should (eq instance (pictl-session-instance session)))
      (should (eq session (pictl-instance-session instance)))
      (should (= 1 (seq-length session))))))

(ert-deftest pictl-test-stop-removes-the-session ()
  (let* ((pictl-start-function #'ignore)
         (pictl--instances nil)
         (pictl--sessions nil)
         (instance (pictl-start "main")))
    (should (= 1 (length (pictl-sessions))))
    (pictl-stop instance)
    (should-not (pictl-sessions))
    (should-not (pictl-instance-session instance))))

(defconst pictl-test-jsonl
  (concat
   "{\"type\":\"session\",\"version\":3,\"id\":\"01a2\","
   "\"timestamp\":\"2026-11-28T14:15:53.297Z\","
   "\"cwd\":\"/home/user/p\"}\n"
   "{\"type\":\"model_change\",\"id\":\"m1\",\"parentId\":null,"
   "\"timestamp\":\"2026-11-28T14:15:54.618Z\",\"provider\":\"provider\","
   "\"modelId\":\"model\"}\n"
   "{\"type\":\"thinking_level_change\",\"id\":\"m2\",\"parentId\":\"m1\","
   "\"timestamp\":\"2026-11-28T14:15:54.619Z\",\"thinkingLevel\":\"high\"}\n"
   "{\"type\":\"message\",\"id\":\"m3\",\"parentId\":\"m2\","
   "\"timestamp\":\"2026-11-28T14:15:55.000Z\",\"message\":{\"role\":\"user\","
   "\"content\":[{\"type\":\"text\",\"text\":\"hi\"}]}}\n"
   "{\"type\":\"message\",\"id\":\"m4\",\"parentId\":\"m3\","
   "\"timestamp\":\"2026-11-28T14:15:56.000Z\",\"message\":{\"role\":\"assistant\","
   "\"content\":[{\"type\":\"text\",\"text\":\"hello\"},"
   "{\"type\":\"thinking\",\"thinking\":\"hmm\"},"
   "{\"type\":\"toolCall\",\"name\":\"bash\"},{\"type\":\"text\",\"text\":\"bye\"}]}}\n")
  "A session file of the shape Pi writes, one entry per line.")

(defun pictl-test-jsonl-file (contents)
  "Write CONTENTS to a temporary session file and return its name.
The caller deletes the file."
  (let ((file (make-temp-file "pictl-test" nil ".jsonl")))
    (with-temp-file file
      (insert contents))
    file))

(ert-deftest pictl-test-read-session-file ()
  (let ((pictl--sessions nil)
        (file (pictl-test-jsonl-file pictl-test-jsonl)))
    (unwind-protect
        (let ((session (pictl-session-read file)))
          (should (pictl-session-file-p session))
          (should-not (pictl-session-instance session))
          (should (equal (file-truename file) (pictl-session-key session)))
          (should-not (pictl-sessions))
          (should (equal '("session" "model_change" "thinking_level_change"
                           "message" "message")
                         (seq-map #'pictl-event-kind session)))
          (should (= 5 (seq-length session)))
          (should (= 1795875353.0 (pictl-event-time (seq-elt session 0))))
          (should (equal '((id . "01a2") (version . 3)
                           (cwd . "/home/user/p")
                           (model . "provider/model")
                           (thinking-level . "high"))
                         (pictl-session-info session)))
          (let ((copy (seq-copy session)))
            (should (equal (pictl-session-file copy) file))
            (should (equal (pictl-session-info copy)
                           (pictl-session-info session)))))
      (delete-file file))))

(ert-deftest pictl-test-read-session-file-ignores-the-event-limit ()
  (let ((pictl-event-limit 2)
        (file (pictl-test-jsonl-file pictl-test-jsonl)))
    (unwind-protect
        (should (= 5 (seq-length (pictl-session-read file))))
      (delete-file file))))

(ert-deftest pictl-test-read-session-file-rejects-a-bad-line ()
  (let ((file (pictl-test-jsonl-file
               (concat "{\"type\":\"session\"}\n" "{not json\n"))))
    (unwind-protect
        (let ((err (should-error (pictl-session-read file)
                                 :type 'pictl-error)))
          (should (string-match-p ":2:" (error-message-string err))))
      (delete-file file))))

(ert-deftest pictl-test-read-session-file-rejects-a-bad-timestamp ()
  (let ((file (pictl-test-jsonl-file
               (concat "{\"type\":\"session\"}\n"
                       "{\"type\":\"custom\",\"timestamp\":\"soon\"}\n"))))
    (unwind-protect
        (let ((err (should-error (pictl-session-read file)
                                 :type 'pictl-error)))
          (should (string-match-p ":2:" (error-message-string err))))
      (delete-file file))))

(ert-deftest pictl-test-read-session-file-rejects-a-missing-file ()
  (should-error (pictl-session-read "/nonexistent/pictl.jsonl")
                :type 'user-error))

(ert-deftest pictl-test-message-role-and-text ()
  (let ((file (pictl-test-jsonl-file pictl-test-jsonl)))
    (unwind-protect
        (let* ((session (pictl-session-read file))
               (messages (pictl-session-messages session)))
          (should (= 2 (length messages)))
          (should (equal '("user" "assistant")
                         (seq-map #'pictl-message-role messages)))
          (should (equal '("hi" "hello\nbye")
                         (seq-map #'pictl-message-text messages)))
          (should (equal "hi" (pictl-message-text (seq-elt messages 0))))
          (should (equal "" (pictl-message-text
                              '((role . "system") (content . "")))))
          (should (equal "plain" (pictl-message-text
                                   '((role . "system") (content . "plain")))))
         (delete-file file)))))

(ert-deftest pictl-test-read-session-file-rejects-a-directory ()
  (should-error (pictl-session-read temporary-file-directory)
                :type 'user-error))

(ert-deftest pictl-test-read-session-file-skips-blank-lines ()
  (let ((file (pictl-test-jsonl-file
               (concat "{\"type\":\"session\"}\n"
                       "\n"
                       "{\"type\":\"custom\",\"id\":\"c1\"}"))))
    (unwind-protect
        (should (equal '("session" "custom")
                       (seq-map #'pictl-event-kind
                                (pictl-session-read file))))
      (delete-file file))))

(ert-deftest pictl-test-read-session-file-numbers-past-blank-lines ()
  (let ((file (pictl-test-jsonl-file
               (concat "{\"type\":\"session\"}\n" "\n" "{not json\n"))))
    (unwind-protect
        (let ((err (should-error (pictl-session-read file)
                                 :type 'pictl-error)))
          (should (string-match-p ":3:" (error-message-string err))))
      (delete-file file))))

(ert-deftest pictl-test-read-session-file-keeps-the-name ()
  (let ((file (pictl-test-jsonl-file
               (concat "{\"type\":\"session\",\"id\":\"01a2\"}\n"
                       "{\"type\":\"session_info\",\"name\":\"first\"}\n"
                       "{\"type\":\"session_info\",\"name\":\"second\"}\n"))))
    (unwind-protect
        (should (equal "second" (alist-get 'name (pictl-session-info
                                                   (pictl-session-read file)))))
      (delete-file file))))

(ert-deftest pictl-test-bash-execution-has-text ()
  (let ((message '((type . "message")
                   (message (role . "bashExecution")
                            (command . "ls")
                            (output . "a\nb\n")
                            (exitCode . 0)))))
    (should (equal "bashExecution" (pictl-message-role message)))
    (should (equal "ls\na\nb\n" (pictl-message-text message)))))

;;; Collapsed view

(defun pictl-test-events (&rest payloads)
  "Return events for PAYLOADS, one second apart, oldest first."
  (let ((time 1.0))
    (mapcar (lambda (payload)
              (prog1 (pictl--make-event :kind (alist-get 'type payload)
                                        :time time
                                        :payload payload)
                (setq time (+ time 1.0))))
            payloads)))

(defconst pictl-test-run-events
  (pictl-test-events
   '((type . "agent_start"))
   '((type . "turn_start"))
   '((type . "message_start")
     (message (role . "assistant") (content . ())))
   '((type . "message_update")
     (assistantMessageEvent (type . "text_delta") (delta . "Hel")))
   '((type . "message_update")
     (assistantMessageEvent (type . "text_delta") (delta . "lo")))
   '((type . "message_end")
     (message (role . "assistant")
              (content . (((type . "text") (text . "Hello there"))))))
   '((type . "tool_execution_start")
     (toolCallId . "c1") (toolName . "bash") (args (command . "ls")))
   '((type . "tool_execution_end")
     (toolCallId . "c1") (toolName . "bash")
     (result (content)) (isError . :json-false))
   '((type . "turn_end")
     (message (role . "assistant") (content . "Hello"))
     (toolResults (one)))
   '((type . "agent_end")
     (messages ((role . "assistant")))
     (willRetry . :json-false))
   '((type . "agent_settled") (aborted . :json-false)))
  "One folded run: an agent, a turn, a streamed message and a tool call.")

(ert-deftest pictl-test-session-view-folds-a-lifecycle ()
  (let* ((session (pictl--make-session :socket "test"
                                       :events pictl-test-run-events))
         (rows (pictl-session-view session)))
    (should (equal '("agent" "turn_start" "message" "tool_execution"
                     "turn_end" "agent_settled")
                   (seq-map #'pictl-event-kind rows)))
    (should (equal "1 message" (pictl--event-detail (nth 0 rows))))
    ;; The end payload wins over the text streamed by the updates.
    (should (equal "assistant: Hello there"
                   (pictl--event-detail (nth 2 rows))))
    (should (equal "bash: done" (pictl--event-detail (nth 3 rows))))
    (should (equal "1 tool result" (pictl--event-detail (nth 4 rows))))
    ;; The row keeps the start's time and the start as its table key.
    (should (= 3.0 (pictl-event-time (nth 2 rows))))
    (should (eq (nth 2 pictl-test-run-events) (pictl-event-key (nth 2 rows))))
    (should (eq (nth 2 pictl-test-run-events)
                (list-row-key (nth 2 rows))))))

(ert-deftest pictl-test-session-view-streams-a-message ()
  (let* ((events (pictl-test-events
                  '((type . "message_start")
                    (message (role . "assistant") (content . ())))
                  '((type . "message_update")
                    (assistantMessageEvent (type . "text_delta")
                                           (delta . "Hel")))
                  '((type . "message_update")
                    (assistantMessageEvent (type . "text_delta")
                                           (delta . "lo")))))
         (rows (pictl-session-view (pictl--make-session :socket "test"
                                                        :events events))))
    (should (= 1 (length rows)))
    (should (equal "message" (pictl-event-kind (car rows))))
    (should (equal "assistant: Hello" (pictl--event-detail (car rows))))
    (should (= 1.0 (pictl-event-time (car rows))))))

(ert-deftest pictl-test-session-view-pairs-parallel-tools ()
  (let* ((events (pictl-test-events
                  '((type . "tool_execution_start")
                    (toolCallId . "c1") (toolName . "bash"))
                  '((type . "tool_execution_start")
                    (toolCallId . "c2") (toolName . "read"))
                  '((type . "tool_execution_end")
                    (toolCallId . "c2") (toolName . "read")
                    (result (content)) (isError . :json-false))
                  '((type . "tool_execution_end")
                    (toolCallId . "c1") (toolName . "bash")
                    (result (content)) (isError . :json-false))))
         (rows (pictl-session-view (pictl--make-session :socket "test"
                                                        :events events))))
    (should (equal '("tool_execution" "tool_execution")
                   (seq-map #'pictl-event-kind rows)))
    (should (equal "bash: done" (pictl--event-detail (nth 0 rows))))
    (should (equal "read: done" (pictl--event-detail (nth 1 rows))))
    (should (= 1.0 (pictl-event-time (nth 0 rows))))
    (should (= 2.0 (pictl-event-time (nth 1 rows))))))

(ert-deftest pictl-test-session-view-keeps-a-lone-event ()
  (let* ((events (pictl-test-events
                  '((type . "bash_execution_update") (id . 7) (output . "x"))))
         (rows (pictl-session-view (pictl--make-session :socket "test"
                                                        :events events))))
    (should (eq (car events) (car rows)))
    (should (equal "bash_execution_update"
                   (pictl-event-kind (car rows))))))

(ert-deftest pictl-test-session-view-keeps-an-open-group ()
  (let* ((events (pictl-test-events '((type . "agent_start"))))
         (rows (pictl-session-view (pictl--make-session :socket "test"
                                                        :events events))))
    (should (equal '("agent") (seq-map #'pictl-event-kind rows)))
    (should (equal "running" (pictl--event-detail (car rows))))))

(ert-deftest pictl-test-session-view-rebuilds-a-message-without-its-start ()
  (let* ((events (pictl-test-events
                  '((type . "message_update")
                    (assistantMessageEvent (type . "text_delta")
                                           (delta . "lo")))
                  '((type . "message_update")
                    (assistantMessageEvent (type . "text_delta")
                                           (delta . " there")))
                  '((type . "message_end")
                    (message (role . "assistant")
                             (content . (((type . "text")
                                          (text . "Hello there"))))))))
         (session (pictl--make-session :socket "test" :events events))
         (rows (pictl-session-view session)))
    ;; Without the fallback these are three rows: two updates and an end.
    (should (= 1 (length rows)))
    (should (equal "assistant: Hello there" (pictl--event-detail (car rows))))
    (should (= 1.0 (pictl-event-time (car rows))))))

(ert-deftest pictl-test-session-view-recovers-from-the-event-limit ()
  (pictl-test-with-instance
    (let ((session (pictl--make-session :socket "test"))
          (pictl-event-limit 3))
      (setf (pictl-instance-session instance) session)
      (pictl--run-event
       instance
       '((type . "message_start")
         (message (role . "assistant") (content . ()))))
      (dotimes (_ 3)
        (pictl--run-event
         instance
         '((type . "message_update")
           (assistantMessageEvent (type . "text_delta")
                                  (delta . "x")))))
      (pictl--run-event
       instance
       '((type . "message_end")
         (message (role . "assistant")
                  (content . (((type . "text") (text . "done")))))))
      (should (equal '("message_update" "message_update" "message_end")
                     (seq-map #'pictl-event-kind session)))
      (let ((rows (pictl-session-view session)))
        (should (= 1 (length rows)))
        (should (equal "assistant: done"
                       (pictl--event-detail (car rows))))))))

(ert-deftest pictl-test-session-view-keeps-an-unpaired-update ()
  (let* ((events (pictl-test-events
                  '((type . "bash_execution_update") (id . 7) (delta . "a"))
                  '((type . "bash_execution_update") (id . 7) (delta . "b"))))
         (rows (pictl-session-view (pictl--make-session :socket "test"
                                                        :events events))))
    (should (= 2 (length rows)))
    (should (equal '("bash_execution_update" "bash_execution_update")
                   (seq-map #'pictl-event-kind rows)))))

(ert-deftest pictl-test-session-view-keeps-a-retry-start ()
  (let* ((events (pictl-test-events
                  '((type . "summarization_retry_attempt_start")
                    (source . "compaction"))
                  '((type . "summarization_retry_finished"))))
         (rows (pictl-session-view (pictl--make-session :socket "test"
                                                        :events events))))
    (should (equal '("summarization_retry_attempt_start"
                     "summarization_retry_finished")
                   (seq-map #'pictl-event-kind rows)))))

(ert-deftest pictl-test-session-view-shows-thinking ()
  (let* ((thinking (pictl-test-events
                    '((type . "message_start")
                      (message (role . "assistant") (content . ())))
                    '((type . "message_update")
                      (assistantMessageEvent (type . "thinking_delta")
                                             (delta . "hmm")))))
         (text (pictl-test-events
                '((type . "message_start")
                  (message (role . "assistant") (content . ())))
                '((type . "message_update")
                  (assistantMessageEvent (type . "thinking_delta")
                                         (delta . "hmm")))
                '((type . "message_update")
                  (assistantMessageEvent (type . "text_delta")
                                         (delta . "Hi"))))))
    (should (equal "assistant: thinking…"
                   (pictl--event-detail
                    (car (pictl-session-view
                          (pictl--make-session :socket "test"
                                               :events thinking))))))
    (should (equal "assistant: Hi"
                   (pictl--event-detail
                    (car (pictl-session-view
                          (pictl--make-session :socket "test"
                                               :events text))))))))

(ert-deftest pictl-test-session-view-does-not-change-a-file ()
  (let ((file (pictl-test-jsonl-file pictl-test-jsonl)))
    (unwind-protect
        (let ((session (pictl-session-read file)))
          (should (equal (pictl-session-events session)
                         (pictl-session-view session))))
      (delete-file file))))

(ert-deftest pictl-test-session-key-names-a-socket ()
  (should (equal "main" (pictl-session-key
                          (pictl--make-session :socket "main"))))
  (should-not (pictl-session-file-p (pictl--make-session :socket "main"))))

;;; Session table

(defmacro pictl-test-with-table (session &rest body)
  "Show SESSION as a table and run BODY in its buffer.
`buffer' is the table buffer.  The buffer is killed and the current
buffer restored afterwards, whether BODY fails or not."
  (declare (indent 1) (debug t))
  `(let ((original (current-buffer))
         (buffer (pictl-session-show ,session)))
     (unwind-protect
         (with-current-buffer buffer ,@body)
       (kill-buffer buffer)
       (set-buffer original))))

(ert-deftest pictl-test-session-table-prints-the-log ()
  (let ((file (pictl-test-jsonl-file pictl-test-jsonl)))
    (unwind-protect
        (let ((session (pictl-session-read file)))
          (pictl-test-with-table session
            (should (derived-mode-p 'pictl-session-mode))
            (should (= 5 (length list-mode-rows)))
            ;; The rows are the events themselves: no adapter row.
            (should (equal (pictl-session-events session) list-mode-rows))))
      (delete-file file))))

(ert-deftest pictl-test-session-table-cells ()
  (let ((file (pictl-test-jsonl-file pictl-test-jsonl)))
    (unwind-protect
        (let* ((session (pictl-session-read file))
               (cells (lambda (n)
                        (list-row-cells (seq-elt session n)
                                        pictl-session--columns))))
          (should (string-match-p "\\`[0-9][0-9]:[0-9][0-9]:[0-9][0-9]\\'"
                                  (aref (funcall cells 0) 0)))
          (should (equal "session" (aref (funcall cells 0) 1)))
          (should (string-prefix-p "{\"type\":\"session\""
                                   (aref (funcall cells 0) 2)))
          (should (equal "message" (aref (funcall cells 4) 1)))
          (should (equal "assistant: hello bye" (aref (funcall cells 4) 2)))
          (should (string-match-p "\\`[0-9][0-9]:[0-9][0-9]:[0-9][0-9]\\'"
                                  (aref (funcall cells 4) 0))))
      (delete-file file))))

(ert-deftest pictl-test-session-detail-cuts-to-the-width ()
  (let* ((pictl-session-detail-width 5)
         (event (pictl--make-event
                 :kind "message"
                 :payload '((message (role . "user")
                                     (content . "hello there"))))))
    (should (equal "user…" (pictl--event-detail event)))))

(ert-deftest pictl-test-session-detail-without-a-payload ()
  (should (equal "" (pictl--event-detail (pictl--make-event :kind "snapshot")))))

(ert-deftest pictl-test-session-table-follows-a-live-session ()
  (let* ((session (pictl--make-session :socket "table"))
         (instance (pictl--make-instance :socket "table" :session session)))
    (pictl-test-with-table session
      (should-not list-mode-rows)
      (pictl--run-event
       instance
       '((type . "dialog.open")
         (dialog (id . 7) (kind . "select") (title . "pick"))))
      ;; The follow hook schedules the reprint so a streaming run cannot
      ;; stall the filter.
      (sleep-for 0.15)
      (should (= 1 (length list-mode-rows)))
      (should (equal "dialog.open"
                     (pictl-event-kind (car list-mode-rows))))
      (should (equal "#7 select — pick"
                     (pictl--event-detail (car list-mode-rows)))))))

(ert-deftest pictl-test-session-conversation-buffer ()
  (let* ((session (pictl--make-session :socket "folded"
                                       :events pictl-test-run-events))
         (raw (pictl-session-show session))
         (folded (pictl-session-show session 'conversation)))
    (unwind-protect
        (progn
          (should-not (eq raw folded))
          (should (equal "*pictl-session folded*" (buffer-name raw)))
          (should (equal "*pictl-conversation folded*"
                         (buffer-name folded)))
          (with-current-buffer raw
            (should-not pictl-session-mode--view)
            (should (equal pictl-test-run-events list-mode-rows)))
          (with-current-buffer folded
            (should (derived-mode-p 'pictl-session-mode))
            (should (eq 'conversation pictl-session-mode--view))
            (should (equal (seq-map #'pictl-event-kind
                                    (pictl-session-view session))
                           (seq-map #'pictl-event-kind list-mode-rows)))))
      (when (buffer-live-p raw)
        (kill-buffer raw))
      (when (buffer-live-p folded)
        (kill-buffer folded)))))

(ert-deftest pictl-test-conversation-follows-a-live-session ()
  (let* ((session (pictl--make-session :socket "conversation-follow"))
         (instance (pictl--make-instance :socket "conversation-follow"
                                         :session session))
         (raw (pictl-session-show session))
         (folded (pictl-session-show session 'conversation)))
    (unwind-protect
        (progn
          (pictl--run-event
           instance
           '((type . "message_start")
             (message (role . "user") (content . "hi"))))
          (sleep-for 0.15)
          (with-current-buffer raw
            (should (= 1 (length list-mode-rows)))
            (should (equal "message_start"
                           (pictl-event-kind (car list-mode-rows)))))
          (with-current-buffer folded
            (should (= 1 (length list-mode-rows)))
            (should (equal "message"
                           (pictl-event-kind (car list-mode-rows))))
            (should (equal "user: hi"
                           (pictl--event-detail (car list-mode-rows))))))
      (kill-buffer raw)
      (kill-buffer folded))))

(ert-deftest pictl-test-session-show-rejects-an-unknown-view ()
  (should-error (pictl-session-show (pictl--make-session :socket "test")
                                    'fancy)
                :type 'user-error))

(ert-deftest pictl-test-session-table-rereads-a-file ()
  (let ((file (pictl-test-jsonl-file pictl-test-jsonl)))
    (unwind-protect
        (let ((session (pictl-session-read file)))
          (pictl-test-with-table session
            (should (= 5 (length list-mode-rows)))
            (with-temp-file file
              (insert pictl-test-jsonl
                      "{\"type\":\"custom\",\"id\":\"c9\","
                      "\"timestamp\":\"2026-11-28T14:16:00.000Z\"}\n"))
            (list-mode-revert)
            (should (= 6 (length list-mode-rows)))
            (should (equal "custom"
                           (pictl-event-kind (car (last list-mode-rows)))))))
      (delete-file file))))

(ert-deftest pictl-test-session-table-bookmark-round-trip ()
  (let ((file (pictl-test-jsonl-file pictl-test-jsonl)))
    (unwind-protect
        (let* ((session (pictl-session-read file))
               (target (seq-elt session 3))
               (buffer (pictl-session-show session)))
          (with-current-buffer buffer
            (pictl-session-mode--goto-event
             (cons (pictl-event-time target) (pictl-event-kind target))))
          (let ((record (with-current-buffer buffer
                          (bookmark-make-record))))
            (should (equal file (alist-get 'file record)))
            (should (equal (file-truename file)
                           (alist-get 'session record)))
            (kill-buffer buffer)
            (let ((jumped (pictl-session-mode--bookmark-jump record)))
              (unwind-protect
                  (with-current-buffer jumped
                    (should (equal "message"
                                   (pictl-event-kind
                                    (list-mode-key-at-point))))
                    (should (equal (pictl-event-time target)
                                   (pictl-event-time
                                    (list-mode-key-at-point)))))
                (kill-buffer jumped)))))
      (delete-file file))))

(ert-deftest pictl-test-conversation-bookmark-keeps-the-view ()
  (let ((file (pictl-test-jsonl-file pictl-test-jsonl)))
    (unwind-protect
        (let* ((session (pictl-session-read file))
               (buffer (pictl-session-show session 'conversation))
               (record (with-current-buffer buffer
                         (bookmark-make-record))))
          (should (eq 'conversation (alist-get 'view record)))
          (kill-buffer buffer)
          (let ((jumped (pictl-session-mode--bookmark-jump record)))
            (unwind-protect
                (with-current-buffer jumped
                  (should (derived-mode-p 'pictl-session-mode))
                  (should (eq 'conversation pictl-session-mode--view))
                  (should (equal (pictl-session-mode--buffer-name
                                  session 'conversation)
                                 (buffer-name))))
              (kill-buffer jumped))))
      (delete-file file))))

(ert-deftest pictl-test-session-bookmark-requires-a-running-session ()
  (let ((record (list "pictl main"
                      (cons 'handler #'pictl-session-mode--bookmark-jump)
                      (cons 'session "main")))
        (pictl--sessions nil))
    (should-error (pictl-session-mode--bookmark-jump record)
                  :type 'user-error)))

(ert-deftest pictl-test-event-show-prints-the-payload ()
  (let* ((file (pictl-test-jsonl-file pictl-test-jsonl))
         (session (pictl-session-read file)))
    (unwind-protect
        (progn
          (pictl-event-show (seq-elt session 4))
          (with-current-buffer "*pictl-event*"
            (should (derived-mode-p 'special-mode))
            (should buffer-read-only)
            (should (string-match-p "message" header-line-format))
            (should (string-match-p "hello\nbye" (buffer-string)))
            (kill-buffer))
          (pictl-event-show (seq-elt session 0))
          (with-current-buffer "*pictl-event*"
            (should (eq major-mode 'json-ts-mode))
            (should buffer-read-only)
            (should (eq #'quit-window (keymap-lookup nil "q")))
            (should (string-match-p "session" header-line-format))
            (should (string-match-p "\"id\": \"01a2\"" (buffer-string)))
            (kill-buffer)))
      (delete-file file))))

(ert-deftest pictl-test-read-session-requires-one ()
  (let ((pictl--sessions nil))
    (should-error (pictl--read-session) :type 'user-error)))

(ert-deftest pictl-test-read-session-uses-the-lone-one ()
  (let* ((session (pictl--make-session :socket "main"))
         (pictl--sessions (list session)))
    (should (eq session (pictl--read-session)))))

(ert-deftest pictl-test-read-session-completes-from-the-collection ()
  (let* ((first (pictl--make-session
                 :socket "one"
                 :events (pictl-test-events '((type . "custom")))))
         (second (pictl--make-session :socket "two"))
         (pictl--sessions (list first second))
         (seen nil))
    (let* ((collection (pictl--session-collection))
           (entries (cdr (funcall (list-collection-completion-table
                                   collection)
                                  "" nil 'metadata))))
      (should (eq 'pictl-session (alist-get 'category entries)))
      (let ((annotate (alist-get 'annotation-function entries)))
        (should (equal "  1 event" (funcall annotate "one")))))
    (cl-letf (((symbol-function 'completing-read)
               (lambda (&rest arguments)
                 (let ((prompt (nth 0 arguments))
                       (table (nth 1 arguments)))
                   (setq seen (list prompt (funcall table "" nil t)
                                    (nth 2 arguments)
                                    (nth 3 arguments)
                                    (nth 4 arguments)
                                    (nth 5 arguments))))
                 "two")))
      (should (eq second (pictl--read-session))))
    (should (equal "Session: " (car seen)))
    (should (equal '("one" "two") (nth 1 seen)))
    (should (null (nth 2 seen)))
    (should (null (nth 3 seen)))
    (should (null (nth 4 seen)))
    (should (eq 'pictl-session-history (nth 5 seen)))))

(ert-deftest pictl-test-event-collection-labels-and-view ()
  (let ((session (pictl--make-session :socket "collection"
                                      :events pictl-test-run-events)))
    (let* ((collection (pictl--event-collection))
           (choices (list-collection-choices
                     collection (list :session session :view nil))))
      (should (= (length pictl-test-run-events) (length choices)))
      (should (equal (mapcar #'pictl-event-kind pictl-test-run-events)
                     (mapcar (lambda (choice)
                               (pictl-event-kind (cdr choice)))
                             choices)))
      (should (= (length choices)
                 (length (delete-dups (mapcar #'car choices)))))
      (should (string-prefix-p "1  " (car (car choices)))))
    (let* ((collection (pictl--event-collection))
           (choices (list-collection-choices
                     collection
                     (list :session session :view 'conversation))))
      (should (= (length (pictl-session-view session))
                 (length choices)))
      (should (string-prefix-p "1  " (car (car choices)))))
    (should-error (list-collection-choices
                   (pictl--event-collection) nil)
                  :type 'user-error)
    (should-error (list-collection-choices
                   (pictl--event-collection)
                   (list :session session :view 'fancy))
                  :type 'user-error))
  (let* ((payload '((type . "custom")))
         (session (pictl--make-session
                   :socket "duplicates"
                   :events (list (pictl--make-event
                                  :kind "custom" :time 1.0
                                  :payload payload)
                                 (pictl--make-event
                                  :kind "custom" :time 1.0
                                  :payload payload))))
         (choices (list-collection-choices
                   (pictl--event-collection)
                   (list :session session :view nil))))
    (should (= 2 (length choices)))
    (should (equal '("1  " "2  ")
                   (mapcar (lambda (choice)
                             (substring (car choice) 0 3))
                           choices)))))

(ert-deftest pictl-test-event-collection-opens-the-session-table ()
  (let* ((session (pictl--make-session :socket "collection-open"
                                       :events pictl-test-run-events))
         (buffer (list-collection-display-list
                  (pictl--event-collection)
                  (list :session session :view 'conversation))))
    (unwind-protect
        (with-current-buffer buffer
          (should (derived-mode-p 'pictl-session-mode))
          (should (eq session pictl-session-mode--session))
          (should (eq 'conversation pictl-session-mode--view))
          (should (equal (seq-map #'pictl-event-kind
                                  (pictl-session-view session))
                         (seq-map #'pictl-event-kind list-mode-rows))))
      (when (buffer-live-p buffer)
        (kill-buffer buffer)))))

(ert-deftest pictl-test-display-event-shows-the-chosen-event ()
  (let* ((session (pictl--make-session
                   :socket "display-event"
                   :events (pictl-test-events
                            '((type . "message")
                              (message (role . "user")
                                       (content . "hi"))))))
         (pictl--sessions (list session))
         (choices (list-collection-choices
                   (pictl--event-collection)
                   (list :session session :view nil)))
         (seen nil))
    (unwind-protect
        (progn
          (cl-letf (((symbol-function 'completing-read)
                     (lambda (prompt &rest _arguments)
                       (setq seen prompt)
                       (car (car choices)))))
            (pictl-display-event))
          (should (equal "Event: " seen))
          (with-current-buffer "*pictl-event*"
            (should (derived-mode-p 'special-mode))
            (should (equal "hi" (buffer-string)))
            (should (string-match-p "message" header-line-format))))
      (when (get-buffer "*pictl-event*")
        (kill-buffer "*pictl-event*")))))

(ert-deftest pictl-test-list-commands-open-through-the-collection ()
  (let* ((session (pictl--make-session :socket "list-commands"
                                       :events pictl-test-run-events))
         (pictl--sessions (list session))
         (raw nil)
         (folded nil))
    (unwind-protect
        (progn
          (setq raw (pictl-list-events))
          (with-current-buffer raw
            (should (derived-mode-p 'pictl-session-mode))
            (should-not pictl-session-mode--view)
            (should (equal pictl-test-run-events list-mode-rows)))
          (setq folded (pictl-list-conversation))
          (with-current-buffer folded
            (should (derived-mode-p 'pictl-session-mode))
            (should (eq 'conversation pictl-session-mode--view))
            (should (= (length (pictl-session-view session))
                       (length list-mode-rows)))))
      (when (buffer-live-p raw)
        (kill-buffer raw))
      (when (buffer-live-p folded)
        (kill-buffer folded)))))

(ert-deftest pictl-test-list-session-file-opens-the-table ()
  (let ((file (pictl-test-jsonl-file pictl-test-jsonl)))
    (unwind-protect
        (let ((buffer (pictl-list-session-file file)))
          (unwind-protect
              (with-current-buffer buffer
                (should (derived-mode-p 'pictl-session-mode))
                (should (= 5 (length list-mode-rows))))
            (when (buffer-live-p buffer)
              (kill-buffer buffer))))
      (delete-file file))))

;;; RPC mode

(defun pictl-test-make-rpc-instance (&optional label)
  "Return a live RPC test instance labelled LABEL."
  (let ((instance (pictl-test-make-instance (or label "rpc:test"))))
    (setf (pictl-instance-protocol instance) 'rpc
          (pictl-instance-command instance) '("pi" "--mode" "rpc"))
    instance))

(ert-deftest pictl-test-start-rpc-registers-an-instance ()
  (let ((pictl--instances nil)
        (pictl--sessions nil))
    (cl-letf (((symbol-function 'executable-find) (lambda (_) "/bin/pi")))
      (let ((instance (pictl-start-rpc '("pi" "--mode" "rpc"))))
        (should (eq 'rpc (pictl-instance-protocol instance)))
        (should (equal '("pi" "--mode" "rpc")
                       (pictl-instance-command instance)))
        (should (equal "rpc:pi" (pictl-instance-socket instance)))
        (should (equal (list instance) (pictl-instances)))
        (should (= 1 (length (pictl-sessions))))
        (should (eq instance
                    (pictl-session-instance (car (pictl-sessions)))))
        (should (equal "rpc:pi"
                       (pictl-session-key (car (pictl-sessions)))))))))

(ert-deftest pictl-test-start-rpc-takes-a-label ()
  (let ((pictl--instances nil)
        (pictl--sessions nil))
    (cl-letf (((symbol-function 'executable-find) (lambda (_) "/bin/pi")))
      (should (equal "work"
                     (pictl-instance-socket
                      (pictl-start-rpc '("pi") "work")))))))

(ert-deftest pictl-test-start-rpc-refuses-duplicate-label ()
  (let ((pictl--instances nil)
        (pictl--sessions nil))
    (cl-letf (((symbol-function 'executable-find) (lambda (_) "/bin/pi")))
      (should-error (pictl-start-rpc '("pi") "") :type 'user-error)
      (should-error (pictl-start-rpc '("pi") 'work) :type 'user-error)
      (pictl-start-rpc '("pi") "work")
      (should-error (pictl-start-rpc '("pi") "work") :type 'user-error))))

(ert-deftest pictl-test-start-rpc-checks-the-command ()
  (should-error (pictl-start-rpc nil) :type 'user-error)
  (should-error (pictl-start-rpc '("pi" 3)) :type 'user-error)
  (cl-letf (((symbol-function 'executable-find) #'ignore))
    (should-error (pictl-start-rpc '("no-such-pi")) :type 'user-error)))

(ert-deftest pictl-test-start-rpc-keeps-the-starting-directory ()
  (let ((pictl--instances nil)
        (pictl--sessions nil)
        (seen nil)
        (transport (make-pipe-process :name "pictl-test-rpc-directory"
                                      :buffer nil
                                      :noquery t
                                      :sentinel #'ignore)))
    (unwind-protect
        (cl-letf (((symbol-function 'executable-find) (lambda (_) "/bin/pi")))
          (let ((default-directory "/tmp/"))
            (let ((instance (pictl-start-rpc '("pi"))))
              (should (equal "/tmp/" (pictl-instance-directory instance)))
              (cl-letf (((symbol-function 'make-process)
                         (lambda (&rest _)
                           (setq seen default-directory)
                           transport)))
                (let ((default-directory "/")
                      (stderr nil))
                  (pictl--start-process instance)
                  (setq stderr (pictl-instance-stderr-buffer instance))
                  (when (buffer-live-p stderr) (kill-buffer stderr))))
              (should (equal "/tmp/" seen)))))
      (delete-process transport))))

(ert-deftest pictl-test-socat-missing-leaves-no-stderr-buffer ()
  (pictl-test-with-instance
    (let ((pictl-socat-program "pictl-no-such-socat"))
      (should-error (pictl--start-process instance) :type 'user-error))
    (should-not (seq-find (lambda (each)
                            (equal (buffer-name each) " *pictl-stderr*"))
                          (buffer-list)))))

(ert-deftest pictl-test-stop-closes-rpc-stdin-first ()
  (pictl-test-with-instance
    (setf (pictl-instance-protocol instance) 'rpc)
    (let ((pictl-stop-grace 0)
          eof
          killed)
      (cl-letf (((symbol-function 'process-send-eof)
                 (lambda (_process) (setq eof t)))
                ((symbol-function 'accept-process-output)
                 (lambda (&rest _) nil))
                ((symbol-function 'delete-process)
                 (lambda (each) (setq killed each))))
        (pictl-stop instance)
        (should eof)
        (should (eq killed process))))))

(ert-deftest pictl-test-transport-runs-the-rpc-command ()
  (pictl-test-with-instance
    (setf (pictl-instance-protocol instance) 'rpc
          (pictl-instance-command instance) '("pi" "--mode" "rpc"))
    (let ((args nil)
          (stderr nil))
      (cl-letf (((symbol-function 'make-process)
                 (lambda (&rest plist) (setq args plist) process)))
        (should (eq process (pictl--start-process instance)))
        (should (equal '("pi" "--mode" "rpc") (plist-get args :command)))
        (should (eq 'pipe (plist-get args :connection-type)))
        (setq stderr (pictl-instance-stderr-buffer instance))
        (should (buffer-live-p stderr)))
      (when (buffer-live-p stderr) (kill-buffer stderr)))))

(ert-deftest pictl-test-draft-commands-reject-a-non-instance ()
  (should-error (pictl-set-text "nope" "x") :type 'user-error)
  (should-error (pictl-abort "nope") :type 'user-error))

(ert-deftest pictl-test-draft-commands-need-a-socket ()
  (let ((instance (pictl-test-make-rpc-instance)))
    (unwind-protect
        (progn
          (should-error (pictl-set-text instance "x") :type 'user-error)
          (should-error (pictl-insert-text instance "x") :type 'user-error)
          (should-error (pictl-submit instance) :type 'user-error)
          (should-error (pictl-clear instance) :type 'user-error))
      (delete-process (pictl-instance-process instance)))))

(ert-deftest pictl-test-rpc-commands-need-an-rpc-instance ()
  (pictl-test-with-instance
    (should-error (pictl-abort instance) :type 'user-error)
    (should-error (pictl-set-model instance "p" "m") :type 'user-error)
    (should-error (pictl-set-thinking-level instance "low")
                  :type 'user-error)))

(ert-deftest pictl-test-rpc-prompt-uses-the-prompt-command ()
  (let ((instance (pictl-test-make-rpc-instance))
        (calls nil))
    (unwind-protect
        (cl-letf (((symbol-function 'pictl--request)
                   (lambda (_instance op &optional fields)
                     (push (cons op fields) calls)
                     '((success . t)))))
          (pictl-prompt instance "hi")
          (should (equal '(("prompt" (message . "hi"))) calls)))
      (delete-process (pictl-instance-process instance)))))

(ert-deftest pictl-test-prompt-uses-the-draft-over-socket ()
  (pictl-test-with-instance
    (let (calls)
      (cl-letf (((symbol-function 'pictl--request)
                 (lambda (_instance op &optional fields)
                   (push (cons op fields) calls)
                   '((success . t)))))
        (pictl-prompt instance "hi")
        (should (equal '(("editor.submit")
                         ("editor.set" (text . "hi")))
                       calls))))))

(ert-deftest pictl-test-rpc-dialog-opens ()
  (let ((instance (pictl-test-make-rpc-instance)))
    (unwind-protect
        (let ((session (pictl--make-session :socket "rpc:test")))
          (setf (pictl-instance-session instance) session)
          (pictl--handle-line
           instance (pictl-instance-process instance)
           "{\"type\":\"extension_ui_request\",\"id\":\"d1\",\"method\":\"select\",\"title\":\"Pick\",\"options\":[\"A\",\"B\"]}")
          (should (equal '("dialog.open")
                         (seq-map #'pictl-event-kind session)))
          (let ((dialogs (pictl-list-dialogs instance)))
            (should (= 1 (length dialogs)))
            (should (equal "select" (alist-get 'kind (car dialogs))))
            (should (eq t (alist-get 'focused (car dialogs))))
            (should (equal '("A" "B") (alist-get 'options (car dialogs))))))
      (delete-process (pictl-instance-process instance)))))

(ert-deftest pictl-test-rpc-dialog-answer-sends-the-response ()
  (let ((instance (pictl-test-make-rpc-instance))
        (sent nil))
    (unwind-protect
        (let ((session (pictl--make-session :socket "rpc:test")))
          (setf (pictl-instance-session instance) session)
          (pictl--handle-line
           instance (pictl-instance-process instance)
           "{\"type\":\"extension_ui_request\",\"id\":\"d1\",\"method\":\"select\",\"options\":[\"A\",\"B\"]}")
          (cl-letf (((symbol-function 'process-send-string)
                     (lambda (_process string) (setq sent string))))
            (pictl-answer-dialog instance "d1" "B"))
          (let ((reply (json-parse-string (string-trim sent)
                                         :object-type 'alist)))
            (should (equal (alist-get 'type reply) "extension_ui_response"))
            (should (equal (alist-get 'id reply) "d1"))
            (should (equal (alist-get 'value reply) "B")))
          (should-not (pictl-list-dialogs instance))
          (should (equal '("dialog.open" "dialog.close")
                         (seq-map #'pictl-event-kind session))))
      (delete-process (pictl-instance-process instance)))))

(ert-deftest pictl-test-rpc-confirm-answer-uses-confirmed ()
  (let ((instance (pictl-test-make-rpc-instance))
        (sent nil))
    (unwind-protect
        (progn
          (setf (pictl-instance-session instance)
                (pictl--make-session :socket "rpc:test"))
          (pictl--handle-line
           instance (pictl-instance-process instance)
           "{\"type\":\"extension_ui_request\",\"id\":\"d2\",\"method\":\"confirm\",\"title\":\"Sure?\"}")
          (cl-letf (((symbol-function 'process-send-string)
                     (lambda (_process string) (setq sent string))))
            (pictl-answer-dialog instance "d2" t))
          (let ((reply (json-parse-string (string-trim sent)
                                         :object-type 'alist)))
            (should (eq t (alist-get 'confirmed reply)))
            (should-not (alist-get 'value reply))))
      (delete-process (pictl-instance-process instance)))))

(ert-deftest pictl-test-rpc-cancel-dialog ()
  (let ((instance (pictl-test-make-rpc-instance))
        (sent nil))
    (unwind-protect
        (progn
          (setf (pictl-instance-session instance)
                (pictl--make-session :socket "rpc:test"))
          (pictl--handle-line
           instance (pictl-instance-process instance)
           "{\"type\":\"extension_ui_request\",\"id\":\"d3\",\"method\":\"input\",\"title\":\"Name\"}")
          (cl-letf (((symbol-function 'process-send-string)
                     (lambda (_process string) (setq sent string))))
            (pictl-cancel-dialog instance "d3"))
          (let ((reply (json-parse-string (string-trim sent)
                                         :object-type 'alist)))
            (should (eq t (alist-get 'cancelled reply)))
            (should-not (alist-get 'value reply)))
          (should-not (pictl-list-dialogs instance)))
      (delete-process (pictl-instance-process instance)))))

(ert-deftest pictl-test-rpc-fire-and-forget-keeps-its-type ()
  (let ((instance (pictl-test-make-rpc-instance)))
    (unwind-protect
        (let ((session (pictl--make-session :socket "rpc:test")))
          (setf (pictl-instance-session instance) session)
          (pictl--handle-line
           instance (pictl-instance-process instance)
           "{\"type\":\"extension_ui_request\",\"id\":\"n1\",\"method\":\"notify\",\"message\":\"hi\"}")
          (should (equal '("extension_ui_request")
                         (seq-map #'pictl-event-kind session)))
          (should-not (pictl-list-dialogs instance)))
      (delete-process (pictl-instance-process instance)))))

(ert-deftest pictl-test-rpc-confirm-false-uses-json-false ()
  (let ((instance (pictl-test-make-rpc-instance))
        (sent nil))
    (unwind-protect
        (progn
          (setf (pictl-instance-session instance)
                (pictl--make-session :socket "rpc:test"))
          (pictl--handle-line
           instance (pictl-instance-process instance)
           "{\"type\":\"extension_ui_request\",\"id\":\"d4\",\"method\":\"confirm\",\"title\":\"Sure?\"}")
          (cl-letf (((symbol-function 'process-send-string)
                     (lambda (_process string) (setq sent string))))
            (pictl-answer-dialog instance "d4" :json-false))
          (let ((reply (json-parse-string (string-trim sent)
                                          :object-type 'alist
                                          :false-object :json-false)))
            (should (eq :json-false (alist-get 'confirmed reply)))))
      (delete-process (pictl-instance-process instance)))))

(ert-deftest pictl-test-check-response-keeps-the-envelope ()
  (let ((checked (pictl--check-response
                  '((type . "response")
                    (success . t)
                    (data (id . 99) (type . "event") (success . :json-false))))))
    (should (equal "response" (alist-get 'type checked)))
    (should (eq t (alist-get 'success checked)))))

(provide 'pictl-test)
;;; pictl-test.el ends here
