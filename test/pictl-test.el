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
;; request encoding, response and event dispatch.

;;; Code:

(require 'ert)
(require 'json)
(require 'pictl)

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
  (let ((pictl--buffer "")
        (pictl--pending (list (cons 1 nil))))
    (pictl--filter nil "{\"id\":1,")
    (should-not (cdr (assoc 1 pictl--pending)))
    (pictl--filter nil "\"ok\":true}\n")
    (should (eq t (alist-get 'ok (cdr (assoc 1 pictl--pending)))))))

(ert-deftest pictl-test-handle-response ()
  (let ((pictl--pending (list (cons 7 nil))))
    (pictl--handle-line "{\"id\":7,\"ok\":true,\"text\":\"hi\"}")
    (should (equal (alist-get 'text (cdr (assoc 7 pictl--pending))) "hi"))))

(ert-deftest pictl-test-handle-event ()
  (let* ((seen nil)
         (pictl-event-functions
          (list (lambda (event) (push event seen)))))
    (pictl--handle-line "{\"event\":\"dialog.open\",\"dialog\":{\"id\":3}}")
    (should (equal (alist-get 'event (car seen)) "dialog.open"))
    (should (equal (alist-get 'id (alist-get 'dialog (car seen))) 3))))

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
  (let ((pictl--last-error nil)
        (pictl--pending nil))
    (pictl--handle-line
     "{\"ok\":false,\"error\":{\"code\":\"too_large\",\"message\":\"line exceeds 1 MiB\"}}")
    (should (equal pictl--last-error "line exceeds 1 MiB (too_large)"))))

(ert-deftest pictl-test-stderr-drops-sentinel-noise ()
  (let ((pictl--stderr-buffer (generate-new-buffer " *pictl-test-stderr*")))
    (unwind-protect
        (progn
          (with-current-buffer pictl--stderr-buffer
            (insert "socat: Connection refused\n\nProcess pictl stderr finished\n"))
          (should (equal (pictl--stderr-text) ": socat: Connection refused")))
      (kill-buffer pictl--stderr-buffer))))

(provide 'pictl-test)
;;; pictl-test.el ends here
