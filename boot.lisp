(in-package :cl-user)

(unless (member (rest sb-ext:*posix-argv*) '(nil ("--open-browser")) :test #'equal)
  (format *error-output* "Usage: sbcl --script boot.lisp~%")
  (sb-ext:exit :code 2))

(handler-case
    (progn
      (load (merge-pathnames "src/load.lisp" *load-truename*))
      (when (eq :reload (infinity-main (make-pathname :name ".env" :type nil :defaults *load-truename*)
                                       (not (null (rest sb-ext:*posix-argv*)))))
        (sb-ext:exit :code 75)))
  (error (condition)
    (format *error-output* "Infinity: ~A~%" condition)
    (sb-ext:exit :code 1)))
