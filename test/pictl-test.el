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
;; request encoding, response and event dispatch, instance state, and the
;; start and stop lifecycle.  A pipe process stands in for a transport, so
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
          (pictl--instances (list instance)))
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
  (let* ((line (pictl--request-line 7 "editor.set" '((text . "hi"))))
         (parsed (json-parse-string (string-trim line)
                                    :object-type 'alist
                                    :array-type 'list)))
    (should (equal (alist-get 'id parsed) 7))
    (should (equal (alist-get 'op parsed) "editor.set"))
    (should (equal (alist-get 'text parsed) "hi"))))

(ert-deftest pictl-test-request-line-keeps-json-false ()
  (let* ((line (pictl--request-line 1 "dialog.answer"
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
    (pictl--filter process "\"ok\":true}\n")
    (should (eq t (alist-get 'ok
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
    (pictl--handle-line instance "{\"id\":7,\"ok\":true,\"text\":\"hi\"}")
    (should (equal (alist-get 'text
                              (cdr (assoc 7
                                          (pictl-instance-pending
                                           instance))))
                   "hi"))))

(ert-deftest pictl-test-handle-event-names-instance ()
  (pictl-test-with-instance
    (let* ((seen nil)
           (pictl-event-functions (list (lambda (event) (push event seen)))))
      (pictl--handle-line instance
                          "{\"event\":\"dialog.open\",\"dialog\":{\"id\":3}}")
      (should (equal (alist-get 'event (car seen)) "dialog.open"))
      (should (equal (alist-get 'id (alist-get 'dialog (car seen))) 3))
      (should (eq (alist-get 'pictl-instance (car seen)) instance))
      (should (eq (alist-get 'pictl-process (car seen)) process)))))

(ert-deftest pictl-test-check-response-ok ()
  (let ((response '((ok . t) (text . "x"))))
    (should (eq (pictl--check-response response) response))))

(ert-deftest pictl-test-check-response-error ()
  (should-error
   (pictl--check-response
    '((ok . :json-false)
      (error . ((code . "not_open") (message . "no")))))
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
     instance
     "{\"ok\":false,\"error\":{\"code\":\"too_large\",\"message\":\"line exceeds 1 MiB\"}}")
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
                                         :buffer ""
                                         :pending nil))
         (pictl--instances (list instance))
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
         (dead (make-pipe-process :name "pictl-test-dead"
                                  :buffer nil
                                  :noquery t
                                  :sentinel #'pictl--sentinel)))
    (delete-process dead)
    (cl-letf (((symbol-function 'pictl--open) (lambda (_instance) dead)))
      (should-error (pictl--transport instance) :type 'pictl-error))
    (should (equal (pictl-instances) (list instance)))
    (should-not (pictl-instance-process instance))))

(ert-deftest pictl-test-stop-requires-an-instance ()
  (should-error (pictl-stop nil) :type 'user-error))

(ert-deftest pictl-test-start-binds-socket-for-the-launcher ()
  (let* (seen
         (pictl-start-function (lambda () (setq seen (getenv "PICTL_SOCKET"))))
         (pictl--instances nil))
    (let ((instance (pictl-start "main")))
      (should (equal seen "main"))
      (should (equal (pictl-instance-socket instance) "main"))
      (should (equal (pictl-instances) (list instance))))))

(ert-deftest pictl-test-start-normalizes-socket ()
  (let ((pictl-start-function #'ignore)
        (pictl--instances nil))
    (should (equal (pictl-instance-socket (pictl-start "@main")) "main"))))

(ert-deftest pictl-test-start-requires-a-socket ()
  (let ((pictl-start-function #'ignore)
        (pictl--instances nil))
    (should-error (pictl-start nil) :type 'user-error)))

(ert-deftest pictl-test-start-requires-a-launcher ()
  (let ((pictl-start-function nil)
        (pictl--instances nil))
    (should-error (pictl-start "main") :type 'user-error)))

(ert-deftest pictl-test-start-refuses-duplicate-socket ()
  (let* ((started 0)
         (pictl-start-function (lambda () (cl-incf started)))
         (pictl--instances nil))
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
         (pictl--instances nil))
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
         (pictl--instances nil))
    (unwind-protect
        (let* ((instance (pictl-start "main"))
               (transport (make-pipe-process :name "pictl-test-transport"
                                             :buffer nil
                                             :noquery t
                                             :sentinel #'pictl--sentinel)))
          (process-put transport 'pictl--instance instance)
          (setf (pictl-instance-process instance) transport)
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

(provide 'pictl-test)
;;; pictl-test.el ends here
