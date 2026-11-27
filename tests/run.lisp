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
      (dolist (name '("json.lisp" "journal.lisp" "provider.lisp" "body.lisp" "http.lisp" "web.lisp"))
        (load (merge-pathnames name *tests-directory*)))
      (dolist (name '("file-pattern" "file-walk" "file-search" "file-edit" "file-tools"))
        (load (merge-pathnames (concatenate 'string name ".lisp") *tests-directory*))
        (funcall (intern (format nil "RUN-~A-TESTS" (string-upcase name)) :cl-user)))
      (run-json-tests)
      (run-journal-tests)
      (run-provider-tests)
      (run-body-tests)
      (run-http-tests)
      (run-web-tests)
      (format t "~D checks passed.~%" *checks*))
  (error (condition)
    (format *error-output* "Test failure: ~A~%" condition)
    (sb-ext:exit :code 1)))
