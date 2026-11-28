(require :asdf)
(load (merge-pathnames "../src/load.lisp" *load-truename*))
(load (merge-pathnames "support/measure.lisp" *load-truename*))

(defun bench-process-tools ()
  (let ((echo-call (concatenate 'string +process-tool-prefix+
                                (json-encode (jobj "op" "run" "program" "printf" "args" #("ok"))))))
    (measure "Process run (printf)"
             (lambda (i)
               (declare (ignore i))
               (let ((r (dispatch-process-call echo-call)))
                 (json-encode r)
                 r))
             (lambda (r)
               (assert (eql 0 (gethash "exit_code" r)))
               (assert (equal "ok" (gethash "stdout" r)))))))

(run-benchmark "Process operation" #'bench-process-tools)
