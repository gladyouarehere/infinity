(in-package :cl-user)
(require :asdf)

(defvar *tests-directory* (uiop:pathname-directory-pathname *load-truename*))
(defvar *checks* 0)

(defun check (label truth-value)
  (format t "~:[FAIL~;PASS~] ~A~%" (not (null truth-value)) label)
  (unless truth-value (error "Check failed: ~A" label))
  (incf *checks*))

(defmacro with-temp-dir ((dir) &body body)
  `(let ((,dir (uiop:ensure-directory-pathname
                (uiop:run-program '("mktemp" "-d" "/tmp/infinity-test.XXXXXXXX")
                                  :output '(:string :stripped t)))))
     (unwind-protect (progn ,@body)
       (uiop:delete-directory-tree ,dir :validate t))))

(handler-case
    (progn
      (load (merge-pathnames "../src/load.lisp" *tests-directory*))
      (load (merge-pathnames "../src/decision.lisp" *tests-directory*))
      (let ((suites '("file-pattern" "file-walk" "file-search" "file-edit" "file-ops" "file-tools"
                      "git-tools" "executable-tools" "process-tools" "lisp-runtime" "ecosystem"
                      "decision" "json" "journal" "provider" "cli-transports" "body" "http"
                      "benchmark" "web" "live-dev" "headless" "desktop-client")))
        (dolist (name suites)
          (load (merge-pathnames (concatenate 'string name ".lisp") *tests-directory*)))
        (dolist (name (or (uiop:command-line-arguments) suites))
          (unless (member name suites :test #'string=)
            (error "Unknown suite ~A" name))
          (funcall (intern (format nil "RUN-~A-TESTS" (string-upcase name)) :cl-user))))
      (format t "~D checks passed.~%" *checks*))
  (error (condition)
    (format *error-output* "Test failure: ~A~%" condition)
    (sb-ext:exit :code 1)))
