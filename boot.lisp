(in-package :cl-user)

(defvar *infinity-root-directory*
  (make-pathname :name nil :type nil :defaults *load-truename*))

(defvar *infinity-boot-revision*)
(declaim (special *body-revision* +web-directory+ +benchmark-repo-root+)
         (ftype (function (t t) *) infinity-main))

(defun %boot-valid-revision-p (rev)
  (and (stringp rev)
       (>= (length rev) 2)
       (char= #\r (char rev 0))
       (every #'digit-char-p (subseq rev 1))))

(defun %boot-parse-args (args)
  (let ((open-browser nil)
        (revision nil)
        (rest args))
    (loop while rest do
      (let ((arg (pop rest)))
        (cond
          ((string= arg "--open-browser")
           (when open-browser (return-from %boot-parse-args (values nil nil nil)))
           (setf open-browser t))
          ((string= arg "--revision")
           (when (or revision (null rest)) (return-from %boot-parse-args (values nil nil nil)))
           (setf revision (pop rest)))
          (t (return-from %boot-parse-args (values nil nil nil))))))
    (values t open-browser revision)))

(multiple-value-bind (ok open-browser revision)
    (%boot-parse-args (rest sb-ext:*posix-argv*))
  (unless ok
    (format *error-output* "Usage: sbcl --script boot.lisp [--open-browser] [--revision REV]~%")
    (sb-ext:exit :code 2))
  (handler-case
      (progn
        (if revision
            (progn
              (unless (%boot-valid-revision-p revision)
                (error "Invalid revision ID ~S; expected r<digits>." revision))
              (let* ((manifest (merge-pathnames (format nil ".infinity/revisions/~A/manifest.json" revision)
                                                *infinity-root-directory*))
                     (loader (merge-pathnames (format nil ".infinity/revisions/~A/files/src/load.lisp" revision)
                                              *infinity-root-directory*)))
                (unless (and (probe-file manifest) (probe-file loader))
                  (error "Saved revision ~A does not exist or is incomplete." revision))
                (setf *infinity-boot-revision* revision)
                (load loader :external-format :utf-8)
                ;; Belt-and-suspenders for revisions saved before root/boot-revision support.
                (setf *body-revision* revision)
                (when (boundp '+web-directory+)
                  (setf +web-directory+ (merge-pathnames "web/" *infinity-root-directory*)))
                (when (boundp '+benchmark-repo-root+)
                  (setf +benchmark-repo-root+ (truename *infinity-root-directory*)))
                (format t "Infinity | recovery mode: booting saved revision ~A (working edits and CURRENT preserved)~%"
                        revision)))
            (load (merge-pathnames "src/load.lisp" *infinity-root-directory*) :external-format :utf-8))
        (when (eq :reload (infinity-main (make-pathname :name ".env" :type nil :defaults *infinity-root-directory*)
                                         open-browser))
          (sb-ext:exit :code 75)))
    (error (condition)
      (format *error-output* "Infinity: ~A~%" condition)
      (sb-ext:exit :code 1))))
