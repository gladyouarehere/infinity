(in-package :cl-user)

(defun provider-test-wait (predicate &optional (seconds 5))
  (let ((deadline (+ (get-internal-real-time)
                     (round (* seconds internal-time-units-per-second)))))
    (loop until (funcall predicate)
          while (< (get-internal-real-time) deadline)
          do (sleep 0.01))
    (funcall predicate)))


(defun run-provider-tests ()
  (with-temp-dir (dir)
    (let ((dotenv (merge-pathnames #P".env" dir)))
      (with-open-file (output dotenv :direction :output)
        (format output "# Comment with = sign~%~% OPENROUTER_API_KEY = 'dummy=a'~C~%OPENROUTER_MODEL=~S~%"
                #\Return "some/model"))
      (let ((settings (dotenv-settings dotenv)))
        (check "Dotenv treats quoted values and equals signs as text"
               (and (equal "some/model" (cdr (assoc "OPENROUTER_MODEL" settings :test #'equal)))
                    (equal "dummy=a" (cdr (assoc "OPENROUTER_API_KEY" settings :test #'equal)))))))
    (let ((session (open-session dir)) (model "some/model"))
      (unwind-protect
           (let ((first (accept-prompt session model "first"))
                 (second (accept-prompt session model "second"))
                 (third (accept-prompt session model "third"))
                 (header (format nil "HTTP/2 200~%Content-Type: text/event-stream~%~%")))
             (flet ((run (prompt wire)
                      (run-model-step
                       session prompt
                       (lambda (request emit)
                         (declare (ignore request))
                         (with-input-from-string (input wire)
                           (read-openrouter-response input emit))
                         (funcall emit :done nil))
                       (constantly nil)))
                    (contents (prompt)
                      (map 'list (lambda (message) (gethash "content" message))
                           (subseq (gethash "messages" (build-request session prompt)) 1))))
               (check "Queued future prompts aren't sent ahead of the active turn"
                      (equal (contents first) '("first")))
               (check "OpenRouter stream joins Unicode chunks across SSE events"
                      (equal "λ雪"
                             (gethash
                              "text"
                              (run first
                                   (format nil "~A: heartbeat~%~%data: {~%data: \"choices\":[{\"delta\":{\"content\":\"λ\"}}]}~%~%data: {\"choices\":[{\"delta\":{\"content\":\"雪\"}}]}~%~%data: [DONE]~%~%"
                                           header)))))
               (check "The next queued request includes the first reply even when accepted before it"
                      (equal (contents second) '("first" "λ雪" "second")))
               (check "A truncated response is marked failed instead of completed"
                      (let ((event (run second
                                        (format nil "~Adata: {\"choices\":[{\"delta\":{\"content\":\"partial\"}}]}~%~%"
                                                header))))
                        (and (equal "failed" (gethash "status" event))
                             (search "[DONE]" (gethash "error" event)))))
               (check "Failed turns do not appear in later model context"
                      (equal (contents third) '("first" "λ雪" "third")))
               (check "HTTP authentication failures do not expose the provider body"
                      (let ((event (run third (format nil "HTTP/2 401~%~%secret-sentinel"))))
                        (and (equal "failed" (gethash "status" event))
                             (search "HTTP 401" (gethash "error" event))
                             (not (search "secret-sentinel" (gethash "error" event))))))))
        (close-session session)))
    (let ((session (open-session dir)))
      (unwind-protect
           (let ((prompt (accept-prompt session "some/model" "after restart")))
             (check "Cold boot restores completed turns but not failed context"
                    (equal '("first" "λ雪" "after restart")
                           (map 'list (lambda (message) (gethash "content" message))
                                (subseq (gethash "messages" (build-request session prompt)) 1)))))
        (close-session session)))
    ;; A real curl blocked on a local stream must stop on cancellation, not on --max-time.
    (let* ((lock (sb-thread:make-mutex :name "provider test server"))
           (request-ready (sb-thread:make-waitqueue :name "provider test request"))
           (release (sb-thread:make-waitqueue :name "provider test release"))
           (connected nil)
           (wire (format nil "data: {\"choices\":[{\"delta\":{\"content\":\"partial\"}}]}~%~%"))
           (complete-wire (format nil "data: {\"choices\":[{\"delta\":{\"content\":\"hello\"}}]}~%~%data: [DONE]~%~%"))
           (server (start-http-server
                    0
                    (lambda (method path headers body)
                      (declare (ignore method headers body))
                      (http-response
                       200 "text/event-stream"
                       (if (string= path "/direct")
                           (lambda (stream)
                             (write-sequence
                              (sb-ext:string-to-octets complete-wire :external-format :utf-8)
                              stream)
                             (finish-output stream))
                           (lambda (stream)
                             (write-sequence (sb-ext:string-to-octets wire :external-format :utf-8)
                                             stream)
                             (finish-output stream)
                             (sb-thread:with-mutex (lock)
                               (setf connected t)
                               (sb-thread:condition-broadcast request-ready)
                               (sb-thread:condition-wait release lock))))))))
           (url (format nil "http://127.0.0.1:~D/" (http-server-port server)))
           (direct-url (format nil "http://127.0.0.1:~D/direct" (http-server-port server)))
           (request (jobj "model" "local" "stream" :true
                          "messages" (vector (jobj "role" "user" "content" "test"))))
           (worker nil))
      (unwind-protect
           (progn
             (let ((direct-events '()) (direct-error nil))
               (handler-case
                   (provider-transport direct-url "test-key" request
                                       (lambda (kind value)
                                         (push (list kind value) direct-events))
                                       :protocol "=http" :connect-timeout 5 :max-time 60)
                 (error (condition) (setf direct-error condition)))
               (check "Direct transport completes a local stream without a token"
                      (and (null direct-error)
                           (equal '((:done nil) (:text "hello")) direct-events))))
             (let ((token (make-worker-cancellation))
                   (events '())
                   (worker-error nil)
                   (pid nil))
               (setf worker
                     (sb-thread:make-thread
                      (lambda ()
                        (handler-case
                            (let ((*worker-cancellation* token))
                              (provider-transport url "test-key" request
                                                  (lambda (kind value)
                                                    (declare (ignore value))
                                                    (push kind events))
                                                  :protocol "=http"
                                                  :connect-timeout 5 :max-time 60))
                          (error (condition) (setf worker-error condition))))
                      :name "infinity-provider-cancel-test"))
               (check "The local provider test server received the curl request"
                      (provider-test-wait (lambda () connected)))
               (check "The curl child is registered with its worker token"
                      (provider-test-wait
                       (lambda ()
                         (sb-thread:with-mutex ((worker-cancellation-mutex token))
                           (let ((process (first (worker-cancellation-processes token))))
                             (when process (setf pid (sb-ext:process-pid process)))
                             process)))))
               (sleep 0.05)             ; curl is now parked reading the unfinished stream
               (let ((started (get-internal-real-time)))
                 (cancel-worker token)
                 (sb-thread:join-thread worker :timeout 5)
                 (let ((elapsed (/ (- (get-internal-real-time) started)
                                   internal-time-units-per-second)))
                   (check "Cancellation interrupts a blocked curl before its timeout"
                          (and (< elapsed 5)
                               (typep worker-error 'worker-cancelled-error)
                               (not (member :done events))))))
               (check "Cancellation is idempotent and the token stays cancelled"
                      (progn (cancel-worker token) (worker-cancelled-p token)))
               (check "The cancelled curl child was reaped by its transport"
                      (and pid
                           (handler-case (progn (sb-posix:kill pid 0) nil)
                             (sb-posix:syscall-error () t)))))
             (let ((token (make-worker-cancellation))
                   (cancelled-error nil)
                   (started (get-internal-real-time)))
               (cancel-worker token)    ; cancellation beats process registration
               (let ((*worker-cancellation* token))
                 (handler-case
                     (provider-transport url "test-key" request
                                         (lambda (kind value)
                                           (declare (ignore kind value)))
                                         :protocol "=http" :connect-timeout 5 :max-time 60)
                   (worker-cancelled-error (condition) (setf cancelled-error condition))))
               (check "Cancellation before registration kills the curl child"
                      (and cancelled-error
                           (< (/ (- (get-internal-real-time) started)
                                 internal-time-units-per-second) 5)))))
        (sb-thread:with-mutex (lock) (sb-thread:condition-broadcast release))
        (stop-http-server server)
        (when (sb-thread:thread-alive-p worker)
          (sb-thread:terminate-thread worker))))))
