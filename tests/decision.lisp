(in-package :cl-user)

(defun run-decision-timeout-test ()
  (with-temp-dir (dir)
    (uiop:with-current-directory (dir)
      (with-open-file (out "target.conf" :direction :output)
        (write-line "role=invoices" out))
      (let* ((messages (vector (jobj "role" "user" "content" "find invoices")))
             (request (jobj "messages" messages))
             (release (sb-thread:make-semaphore))
             (worker nil)
             (token nil)
             (events nil)
             (*evaluation-observer* (lambda (event) (push event events))))
        (flet ((decision (key payload)
                 (declare (ignore key payload))
                 (jobj "answers" (jobj "route" (jobj "choice" "grep")
                                       "term" (jobj "choice" "invoices")))))
          (unwind-protect
               (progn
                 (let ((*initial-lookup-seconds* 0.5))
                   (timed-initial-file-lookup nil request
                     (lambda (key payload)
                       (setf worker sb-thread:*current-thread* token *worker-cancellation*)
                       (sb-thread:wait-on-semaphore release :timeout 4)
                       (decision key payload))))
                 (check "A slow decision leaves the model request ready without its result"
                        (and (eq messages (gethash "messages" request))
                             (worker-cancelled-p token)
                             (sb-thread:thread-alive-p worker)
                             (search "timed out" (gethash "error" (first events)))))
                 (sb-thread:signal-semaphore release)
                 (sb-thread:join-thread worker :timeout 3)
                 (check "A late lookup cannot alter the model request or deliver events"
                        (and (eq messages (gethash "messages" request)) (= 1 (length events))))
                 (timed-initial-file-lookup nil request #'decision)
                 (check "A lookup that fits the budget supplies its result to the model"
                        (search "target.conf" (gethash "content" (aref (gethash "messages" request) 2)))))
            (sb-thread:signal-semaphore release)
            (when (and worker (sb-thread:thread-alive-p worker))
              (sb-thread:join-thread worker :timeout 5 :default nil))))))))

(defun run-decision-tests ()
  (run-decision-timeout-test)
  (with-temp-dir (dir)
    (uiop:with-current-directory (dir)
      (with-open-file (out "target.conf" :direction :output)
        (write-line "role=invoices" out))
      (flet ((simulate (route term)
               (let ((request (jobj "messages" (vector (jobj "role" "user" "content" "find invoices")))))
                 (initial-file-lookup
                  nil request
                  (lambda (key payload)
                    (declare (ignore key))
                    (check "decision candidates contain a term from the prompt"
                           (gethash "invoices" (gethash "criteria"
                                              (gethash "term" (gethash "questions" payload)))))
                    (jobj "answers" (jobj "route" (jobj "choice" route)
                                          "term" (jobj "choice" term)))))
                 (gethash "messages" request))))
        (let ((messages (simulate "grep" "invoices")))
          (check "decision-selected grep returns the matching file"
                 (search "target.conf" (gethash "content" (aref messages 2)))))
        (check "decision can defer without file access" (= 1 (length (simulate "defer" "find"))))
        (check "an invented term cannot trigger a lookup" (= 1 (length (simulate "grep" "absent"))))
        (check "decision cannot select a write" (= 1 (length (simulate "edit" "invoices"))))
        (let ((request (jobj "messages" (vector (jobj "role" "user" "content" "find invoices")))))
          (initial-file-lookup nil request (lambda (&rest ignored) (declare (ignore ignored)) (error "offline")))
          (check "unavailable decision provider leaves the agent request usable"
                 (= 1 (length (gethash "messages" request)))))
        (let ((events '())
              (request (jobj "messages" (vector (jobj "role" "user" "content" "find invoices")))))
          (let ((*evaluation-observer* (lambda (event) (push event events))))
            (initial-file-lookup
             nil request
             (lambda (key payload)
               (declare (ignore key payload))
               (jobj "answers" (jobj "route" (jobj "choice" "defer"))
                     "usage" (jobj "cost" 0.0001d0)))))
          (check "defer without term records usage cleanly without error"
                 (and (= 1 (length (gethash "messages" request)))
                      (= 1 (length events))
                      (null (gethash "error" (first events)))
                      (hash-table-p (gethash "usage" (first events))))))
        (let ((request (jobj "messages" #())))
          (initial-file-lookup nil request (lambda (&rest ignored) (declare (ignore ignored)) (error "should not run")))
          (check "empty messages array is ignored safely"
                 (zerop (length (gethash "messages" request)))))))))
