(require :asdf)
(load (merge-pathnames "../src/load.lisp" *load-truename*))
(load (merge-pathnames "support/measure.lisp" *load-truename*))

(defun bench-lisp-runtime ()
  (let ((status-call (concatenate 'string +lisp-tool-prefix+ (json-encode (jobj "op" "status"))))
        (history-call (concatenate 'string +lisp-tool-prefix+ (json-encode (jobj "op" "history" "limit" 10))))
        (eco-call (concatenate 'string +lisp-tool-prefix+ (json-encode (jobj "op" "ecosystem"))))
        (inspect-call (concatenate 'string +lisp-tool-prefix+
                                   (json-encode (jobj "op" "inspect" "symbol" "file-read-tool"))))
        (eval-call (concatenate 'string +lisp-tool-prefix+
                                (json-encode (jobj "op" "eval" "code" "(+ 20 22)")))))
    (measure "Lisp status"
             (lambda (i) (declare (ignore i))
               (let ((r (dispatch-lisp-call status-call))) (json-encode r) r))
             (lambda (r) (assert (integerp (gethash "pid" r)))))
    (measure "Lisp history"
             (lambda (i) (declare (ignore i))
               (let ((r (dispatch-lisp-call history-call))) (json-encode r) r))
             (lambda (r) (assert (vectorp (gethash "calls" r)))))
    (measure "Lisp ecosystem"
             (lambda (i) (declare (ignore i))
               (let ((r (dispatch-lisp-call eco-call))) (json-encode r) r))
             (lambda (r) (assert (vectorp (gethash "entries" r)))))
    (measure "Lisp inspect symbol"
             (lambda (i) (declare (ignore i))
               (let ((r (dispatch-lisp-call inspect-call))) (json-encode r) r))
             (lambda (r) (assert (eq :true (gethash "found" r)))))
    (measure "Lisp eval expression"
             (lambda (i) (declare (ignore i))
               (let ((r (dispatch-lisp-call eval-call))) (json-encode r) r))
             (lambda (r) (assert (eq :true (gethash "ok" r)))
                         (assert (equalp #("42") (gethash "values" r)))))))

(run-benchmark "Lisp runtime operation" #'bench-lisp-runtime)
