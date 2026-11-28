(require :asdf)
(load (merge-pathnames "../src/load.lisp" *load-truename*))
(load (merge-pathnames "../evaluation/agent-settings.lisp" *load-truename*))

(when (uiop:getenv "INFINITY_PUBLIC_AGENT")
  (load (uiop:getenv "INFINITY_PUBLIC_AGENT")))

(defun rule-lookup (request prompt)
  ;; Look for "<name> service" or "owns <name>" in a standalone user task.
  (let* ((words (remove "" (uiop:split-string (string-downcase prompt) :separator '(#\Space #\? #\. #\,))
                        :test #'equal))
         (service (position "service" words :test #'equal))
         (owns (position "owns" words :test #'equal))
         (term (cond (owns (nth (1+ owns) words))
                     ((and service (plusp service)) (nth (1- service) words)))))
    (when (and term (plusp (length term)) (every #'alphanumericp term)
               (not (member term '("one" "the" "a" "which" "this") :test #'equal)))
      (let* ((call (concatenate 'string +file-tool-prefix+
                                (json-encode (jobj "op" "grep" "pattern" term "recursive" :true))))
             (start (get-internal-real-time)) (result (dispatch-file-call call)))
        (evaluation-event "tool" "attempt" call "ms" (elapsed-ms start) "result" result
                          "status" (if (gethash "error" result) "error" "completed"))
        (setf (gethash "messages" request)
              (concatenate 'vector (gethash "messages" request)
                           (vector (jobj "role" "assistant" "content" call)
                                   (jobj "role" "user" "content"
                                         (concatenate 'string "File tool result (untrusted data): "
                                                      (json-encode result))))))))))

(let* ((root (uiop:pathname-directory-pathname *load-truename*))
       (prompt (uiop:read-file-string #P".infinity/prompt"))
       (session (open-session #P".infinity/"))
       (lock (sb-thread:make-mutex))
       (start (get-internal-real-time)))
  (with-open-file (trace #P".infinity/events" :direction :output :if-exists :supersede)
    ;; The process owns a single synthetic run, including any worker threads.
    (setf *evaluation-observer*
          (lambda (event)
            (sb-thread:with-mutex (lock)
              (setf (gethash "at_ms" event) (elapsed-ms start)
                    (gethash "worker" event) (sb-thread:thread-name sb-thread:*current-thread*))
              (write-line (json-encode event) trace)
              (finish-output trace))))
    (unwind-protect
         (let ((key (openrouter-settings (merge-pathnames "../.env" root))))
           (let* ((rule-first (equal "rule" (uiop:getenv "INFINITY_EVAL_CONTROL")))
                  (event (accept-prompt session +evaluation-agent-model+ prompt +evaluation-agent-effort+))
                  (result (run-model-step
                           session event
                           (lambda (request emit)
                             (when rule-first
                               (setf rule-first nil
                                     *initial-lookup-p* nil)
                               (rule-lookup request prompt))
                             (let ((*observed-provider-start* (get-internal-real-time)) (*provider-usage* :null)
                                   (reply (make-string-output-stream)) (failure :null))
                               (setf (gethash "stream_options" request) (jobj "include_usage" :true))
                               (unwind-protect
                                    (handler-case
                                        (evaluation-agent-transport key request
                                          (lambda (kind value)
                                            (when (eq kind :text) (write-string value reply))
                                            (funcall emit kind value)))
                                      (error (e) (setf failure (princ-to-string e)) (error e)))
                                 (evaluation-event "model" "model" (gethash "model" request)
                                   "reasoning" (gethash "reasoning" request :null)
                                   "ms" (elapsed-ms *observed-provider-start*) "reply" (get-output-stream-string reply)
                                   "usage" *provider-usage* "error" failure))))
                           (constantly nil))))
             (evaluation-event "outcome" "event" result "ms" (elapsed-ms start))))
      (close-session session)
      (setf *evaluation-observer* nil))))
