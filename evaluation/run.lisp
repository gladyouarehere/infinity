(require :asdf)
(load (merge-pathnames "../src/load.lisp" *load-truename*))

(let* ((root (uiop:pathname-directory-pathname *load-truename*))
       (prompt (uiop:read-file-string #P".infinity/prompt"))
       (session (open-session #P".infinity/"))
       (lock (sb-thread:make-mutex))
       (start (get-internal-real-time)))
  (with-open-file (trace #P".infinity/events" :direction :output)
    ;; The process owns a single synthetic run, including any worker threads.
    (setf *evaluation-observer*
          (lambda (event)
            (sb-thread:with-mutex (lock)
              (setf (gethash "at_ms" event) (elapsed-ms start)
                    (gethash "worker" event) (sb-thread:thread-name sb-thread:*current-thread*))
              (write-line (json-encode event) trace)
              (finish-output trace))))
    (unwind-protect
         (multiple-value-bind (key model) (openrouter-settings (merge-pathnames "../.env" root))
           (let* ((event (accept-prompt session model prompt))
                  (result (run-model-step
                           session event
                           (lambda (request emit)
                             (let ((begin (get-internal-real-time)) (*provider-usage* :null)
                                   (reply (make-string-output-stream)) (failure :null))
                               (setf (gethash "stream_options" request) (jobj "include_usage" :true))
                               (unwind-protect
                                    (handler-case
                                        (openrouter-transport key request
                                          (lambda (kind value)
                                            (when (eq kind :text) (write-string value reply))
                                            (funcall emit kind value)))
                                      (error (e) (setf failure (princ-to-string e)) (error e)))
                                 (evaluation-event "model" "model" (gethash "model" request)
                                   "reasoning" (gethash "reasoning" request :null)
                                   "ms" (elapsed-ms begin) "reply" (get-output-stream-string reply)
                                   "usage" *provider-usage* "error" failure))))
                           (constantly nil))))
             (evaluation-event "outcome" "event" result "ms" (elapsed-ms start))))
      (close-session session)
      (setf *evaluation-observer* nil))))
