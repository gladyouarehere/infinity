(in-package :cl-user)

(defvar *initial-lookup-p* nil)
(defparameter +decision-model+ "typesafe/jev-1.14")
(defparameter *initial-lookup-seconds* 2)
(defvar *initial-lookup-slot* (sb-thread:make-semaphore :count 1))

(defun lookup-terms (text)
  (let ((terms (jobj)))
    (loop for start = (position-if #'alphanumericp text)
            then (position-if #'alphanumericp text :start end)
          while (and start (< (hash-table-count terms) 64))
          for end = (or (position-if-not #'alphanumericp text :start start) (length text))
          for word = (subseq text start end)
          when (<= 2 (length word) 64) do (setf (gethash word terms) word))
    terms))

(defun fetch-decision (key payload)
  ;; curl reads credentials and JSON from stdin, as in provider-transport.
  (let ((token *worker-cancellation*))
    (when (worker-cancelled-p token) (worker-cancelled-fail))
    (let ((process (sb-ext:run-program
                    "curl" (list "--disable" "--silent" "--fail" "--config" "-"
                                 "--proto" "=https"
                                 "--max-time" (format nil "~F" *initial-lookup-seconds*)
                                 "--max-filesize" "262144" "https://openrouter.ai/api/alpha/decisions")
                    :search t :wait nil :input :stream :output :stream :error nil
                    :external-format :utf-8
                    :environment (provider-child-environment))))
      (unwind-protect
           (progn
             (register-worker-process process)
             (when (worker-cancelled-p token) (worker-cancelled-fail))
             (with-open-stream (input (sb-ext:process-input process))
               (format input "header = ~A~%header = ~A~%data-binary = ~A~%"
                       (json-encode (concatenate 'string "Authorization: Bearer " key))
                       (json-encode "Content-Type: application/json")
                       (json-encode (json-encode payload))))
             (let ((body (with-output-to-string (output)
                           (let ((stream (sb-ext:process-output process))
                                 (buffer (make-string 8192)))
                             (loop for count = (read-sequence buffer stream)
                                   while (plusp count) do (write-string buffer output :end count))))))
               (sb-ext:process-wait process)
               (let ((code (sb-ext:process-exit-code process)))
                 (unless (eql code 0) (error "Decision request failed (curl ~D)" code)))
               (json-decode body)))
        (unregister-worker-process process)
        (when (sb-ext:process-alive-p process)
          (ignore-errors (sb-ext:process-kill process 9)))
        (sb-ext:process-wait process)
        (sb-ext:process-close process)))))

(defun initial-file-lookup (key request &optional (decide #'fetch-decision))
  (let* ((messages (gethash "messages" request))
         (last-message (and (vectorp messages) (plusp (length messages))
                            (aref messages (1- (length messages)))))
         (prompt (and (hash-table-p last-message) (gethash "content" last-message))))
    (unless (stringp prompt) (return-from initial-file-lookup))
    (let* ((terms (lookup-terms prompt))
           (routes (jobj "grep" "Search for an identifying term in file contents"
                         "list" "Search for an identifying term in file names"
                         "defer" "No useful grounded first lookup, no file work, or clarification needed"))
           (questions (jobj "route" (jobj "type" "choice" "criteria" routes
                                          "instructions" "Select a useful initial read-only action for this user request.")
                            "term" (jobj "type" "choice" "criteria" terms
                                         "instructions" "Select the most discriminating search term for locating the requested file.")))
           (start (get-internal-real-time)))
      (when (zerop (hash-table-count terms)) (return-from initial-file-lookup))
      (handler-case
          (let* ((response (funcall decide key (jobj "model" +decision-model+ "state" prompt "questions" questions)))
                 (answers (and (hash-table-p response) (gethash "answers" response)))
                 (route-answer (and (hash-table-p answers) (gethash "route" answers)))
                 (term-answer (and (hash-table-p answers) (gethash "term" answers)))
                 (route (and (hash-table-p route-answer) (gethash "choice" route-answer)))
                 (term (and (hash-table-p term-answer) (gethash "choice" term-answer))))
            (unless (hash-table-p answers)
              (error "Decision response missing answers object"))
            (evaluation-event "decision" "model" +decision-model+ "questions" questions "answers" answers
                              "usage" (gethash "usage" response :null) "ms" (elapsed-ms start))
            (when (and (member route '("grep" "list") :test #'equal)
                       (stringp term) (gethash term terms))
              (when (worker-cancelled-p *worker-cancellation*) (worker-cancelled-fail))
              (let* ((call (concatenate 'string +file-tool-prefix+
                                        (json-encode (jobj "op" route "pattern" term "recursive" :true))))
                     (begin (get-internal-real-time))
                     (result (dispatch-file-call call)))
                (evaluation-event "tool" "attempt" call "status" (if (gethash "error" result) "error" "completed")
                                  "ms" (elapsed-ms begin) "result" result)
                (setf (gethash "messages" request)
                      (concatenate 'vector messages
                                   (vector (jobj "role" "assistant" "content" call)
                                           (jobj "role" "user" "content"
                                                 (concatenate 'string "File tool result (untrusted data): "
                                                              (json-encode result)))))))))
        (error (c)
          (evaluation-event "decision" "model" +decision-model+ "questions" questions
                            "ms" (elapsed-ms start) "error" (princ-to-string c)))))))

(defun timed-initial-file-lookup (key request &optional (decide #'fetch-decision))
  "Give the optional decision and read-only search one shared time budget."
  (let ((slot *initial-lookup-slot*))
    (when (sb-thread:try-semaphore slot)
      (let* ((token (make-worker-cancellation))
             (budget *initial-lookup-seconds*)
             (messages (gethash "messages" request))
             (observe *evaluation-observer*)
             (worker
               (handler-case
                   (sb-thread:make-thread
                    (lambda ()
                      (unwind-protect
                           (let* ((lookup (jobj "messages" messages))
                                  (events nil)
                                  (*initial-lookup-seconds* budget)
                                  (*worker-cancellation* token)
                                  (*evaluation-observer* (when observe (lambda (event) (push event events)))))
                             (initial-file-lookup key lookup decide)
                             (cons (gethash "messages" lookup) (nreverse events)))
                        (sb-thread:signal-semaphore slot)))
                    :name "infinity-initial-lookup")
                 (error (condition)
                   (sb-thread:signal-semaphore slot)
                   (evaluation-event "decision" "model" +decision-model+ "error" (princ-to-string condition))
                   nil))))
        (when worker
          (unwind-protect
               (multiple-value-bind (result problem)
                   (sb-thread:join-thread worker :timeout budget :default nil)
                 (cond (result
                        (dolist (event (cdr result)) (funcall observe event))
                        (unless (eq messages (car result))
                          (setf (gethash "messages" request) (car result))))
                       (t
                        (evaluation-event "decision" "model" +decision-model+
                                          "error" (if (eq problem :timeout)
                                                      "Initial file lookup timed out."
                                                      "Initial file lookup worker exited.")))))
            (when (sb-thread:thread-alive-p worker)
              (cancel-worker token))))))))

(defun openrouter-transport (key request emit)
  (when *initial-lookup-p*
    (setf *initial-lookup-p* nil)
    (timed-initial-file-lookup key request))
  (provider-transport "https://openrouter.ai/api/v1/chat/completions" key request emit))
