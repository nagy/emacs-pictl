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
;; request encoding, response and event dispatch, and connection state.
;; A pipe process stands in for a connection, so no Pi, socat or network is
;; involved.

;;; Code:

(require 'cl-lib)
(require 'ert)
(require 'json)
(require 'pictl)

(define-error 'pictl-test-prompt "An interactive prompt was reached")

(defun pictl-test-env-without-socket ()
  "Return `process-environment' without the PICTL_SOCKET entry."
  (seq-remove (lambda (entry) (string-prefix-p "PICTL_SOCKET=" entry))
              process-environment))

(defmacro pictl-test-with-process (&rest body)
  "Run BODY with `process' bound to a tracked pipe PROCESS."
  (declare (indent 0) (debug t))
  `(let ((process (make-pipe-process :name "pictl-test"
                                     :buffer nil
                                     :noquery t
                                     :sentinel #'ignore)))
     (unwind-protect
         (progn
           (process-put process 'pictl--socket "test")
           (process-put process 'pictl--buffer "")
           (process-put process 'pictl--pending nil)
           ,@body)
       (delete-process process))))

(ert-deftest pictl-test-socket-strips-at ()
  (let ((pictl-socket "@pictl"))
    (should (equal (pictl--socket-value) "pictl"))))

(ert-deftest pictl-test-socket-from-environment ()
  (let ((pictl-socket nil)
        (process-environment (cons "PICTL_SOCKET=from-env" process-environment)))
    (should (equal (pictl--socket-value) "from-env"))))

(ert-deftest pictl-test-socket-keeps-path ()
  (let ((pictl-socket "/tmp/pictl.sock"))
    (should (equal (pictl--socket-value) "/tmp/pictl.sock"))))

(ert-deftest pictl-test-socket-rejects-bad-name ()
  (let ((pictl-socket "a/b"))
    (should-error (pictl--socket-value) :type 'user-error)))

(ert-deftest pictl-test-socket-rejects-empty ()
  (let ((pictl-socket ""))
    (should-error (pictl--socket-value) :type 'user-error)))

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
  (pictl-test-with-process
    (process-put process 'pictl--pending (list (cons 1 nil)))
    (pictl--filter process "{\"id\":1,")
    (should-not (cdr (assoc 1 (process-get process 'pictl--pending))))
    (pictl--filter process "\"ok\":true}\n")
    (should (eq t (alist-get 'ok
                              (cdr (assoc 1
                                          (process-get process
                                                       'pictl--pending))))))))

(ert-deftest pictl-test-filter-keeps-partial-line ()
  (pictl-test-with-process
    (pictl--filter process "{\"id\":1")
    (should (equal (process-get process 'pictl--buffer) "{\"id\":1"))))

(ert-deftest pictl-test-handle-response ()
  (pictl-test-with-process
    (process-put process 'pictl--pending (list (cons 7 nil)))
    (pictl--handle-line process "{\"id\":7,\"ok\":true,\"text\":\"hi\"}")
    (should (equal (alist-get 'text
                              (cdr (assoc 7
                                          (process-get process
                                                       'pictl--pending))))
                   "hi"))))

(ert-deftest pictl-test-handle-event-names-process ()
  (pictl-test-with-process
    (let* ((seen nil)
           (pictl-event-functions (list (lambda (event) (push event seen)))))
      (pictl--handle-line process
                          "{\"event\":\"dialog.open\",\"dialog\":{\"id\":3}}")
      (should (equal (alist-get 'event (car seen)) "dialog.open"))
      (should (equal (alist-get 'id (alist-get 'dialog (car seen))) 3))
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
  (pictl-test-with-process
    (pictl--handle-line
     process
     "{\"ok\":false,\"error\":{\"code\":\"too_large\",\"message\":\"line exceeds 1 MiB\"}}")
    (should (equal (process-get process 'pictl--last-error)
                   "line exceeds 1 MiB (too_large)"))))

(ert-deftest pictl-test-stderr-drops-sentinel-noise ()
  (pictl-test-with-process
    (let ((stderr (generate-new-buffer " *pictl-test-stderr*")))
      (unwind-protect
          (progn
            (process-put process 'pictl--stderr-buffer stderr)
            (with-current-buffer stderr
              (insert "socat: Connection refused\n\nProcess pictl test stderr finished\n"))
            (should (equal (pictl--stderr-text process)
                           ": socat: Connection refused")))
        (kill-buffer stderr)))))

(ert-deftest pictl-test-stderr-text-without-buffer ()
  (pictl-test-with-process
    (should (equal (pictl--stderr-text process) ""))))

(ert-deftest pictl-test-sentinel-keeps-diagnostics ()
  (let* ((stderr (generate-new-buffer " *pictl-test-stderr*"))
         (process (make-pipe-process :name "pictl-test"
                                     :buffer nil
                                     :noquery t
                                     :sentinel #'pictl--sentinel)))
    (process-put process 'pictl--stderr-buffer stderr)
    (with-current-buffer stderr
      (insert "socat: Connection refused\n"))
    (delete-process process)
    (should-not (buffer-live-p stderr))
    (should-not (process-get process 'pictl--stderr-buffer))
    (should (equal (pictl--stderr-text process)
                   ": socat: Connection refused"))))

(ert-deftest pictl-test-instances-only-pictl-processes ()
  (pictl-test-with-process
    (let ((other (make-pipe-process :name "pictl-test-other"
                                    :buffer nil
                                    :noquery t
                                    :sentinel #'ignore)))
      (unwind-protect
          (progn
            (should (memq process (pictl-instances)))
            (should-not (memq other (pictl-instances))))
        (delete-process other)))))

(ert-deftest pictl-test-connect-reuses-live-instance ()
  (pictl-test-with-process
    (should (eq (pictl-connect "test") process))))

(ert-deftest pictl-test-connect-uses-default-socket ()
  (pictl-test-with-process
    (let ((pictl-socket "test"))
      (should (eq (pictl-connect) process)))))

(ert-deftest pictl-test-connect-uses-environment ()
  (pictl-test-with-process
    (let ((pictl-socket nil)
          (process-environment (cons "PICTL_SOCKET=test" process-environment)))
      (should (eq (pictl-connect) process)))))

(ert-deftest pictl-test-connection-socket-names-connection ()
  (pictl-test-with-process
    (should (equal (pictl-connection-socket process) "test"))))

(ert-deftest pictl-test-ensure-process-keeps-live-process ()
  (pictl-test-with-process
    (should (eq (pictl--ensure-process process) process))))

(ert-deftest pictl-test-ensure-process-rejects-foreign-process ()
  (let ((process (make-pipe-process :name "pictl-test-foreign"
                                    :buffer nil
                                    :noquery t
                                    :sentinel #'ignore)))
    (unwind-protect
        (should-error (pictl--ensure-process process) :type 'pictl-error)
      (delete-process process))))

(ert-deftest pictl-test-read-process-uses-only-live-instance ()
  (pictl-test-with-process
    (let ((pictl-socket "test"))
      (should (eq (pictl--read-process) process)))))

(ert-deftest pictl-test-read-process-uses-lone-instance-without-default ()
  (pictl-test-with-process
    (let ((pictl-socket nil)
          (process-environment (pictl-test-env-without-socket)))
      (should (eq (pictl--read-process) process)))))

(ert-deftest pictl-test-read-process-keeps-configured-socket ()
  (pictl-test-with-process
    (let ((pictl-socket "elsewhere"))
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (&rest _) (signal 'pictl-test-prompt nil))))
        (should-error (pictl--read-process) :type 'pictl-test-prompt)))))

(provide 'pictl-test)
;;; pictl-test.el ends here
