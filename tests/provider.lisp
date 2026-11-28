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
    (let ((parsed (openrouter-model-options
                   "{\"data\":[{\"id\":\"deepseek/v4\",\"name\":\"DeepSeek: V4\",\"created\":1792225624,\"context_length\":1048576,\"pricing\":{\"prompt\":\"0.00000015\",\"completion\":\"0.0000006\"},\"reasoning\":{\"mandatory\":false,\"supported_efforts\":[\"low\",\"high\"]}},{\"id\":\"plain/model\"}]}")))
      (check "OpenRouter catalog preserves pricing, created timestamp, context length and optional fields"
             (let* ((first (aref parsed 0))
                    (second (aref parsed 1))
                    (pricing (gethash "pricing" first)))
               (and (= 2 (length parsed))
                    (equal "0.00000015" (gethash "prompt" pricing))
                    (equal "0.0000006" (gethash "completion" pricing))
                    (= 1792225624 (gethash "created" first))
                    (= 1048576 (gethash "context_length" first))
                    (not (nth-value 1 (gethash "pricing" second)))))))
    (let* ((summary (openrouter-routing-summary
                     "{\"data\":{\"endpoints\":[{\"provider_name\":\"DownFast\",\"status\":-5,\"pricing\":{\"prompt\":\"0.00000001\",\"completion\":\"0.00000001\"},\"throughput_last_30m\":{\"p50\":999}},{\"provider_name\":\"CheapHost\",\"status\":0,\"pricing\":{\"prompt\":\"0.00000005\",\"completion\":\"0.0000002\"},\"throughput_last_30m\":{\"p50\":40}},{\"provider_name\":\"FastHost\",\"status\":0,\"pricing\":{\"prompt\":\"0.0000003\",\"completion\":\"0.0000012\"},\"throughput_last_30m\":{\"p50\":180}},{\"provider_name\":\"UnpricedFast\",\"status\":0,\"throughput_last_30m\":{\"p50\":250}}]}}"))
           (balanced (gethash "balanced" summary))
           (cheapest (gethash "price" summary))
           (fastest (gethash "throughput" summary)))
      (check "Routing summary ignores unhealthy endpoints, names cheapest/fastest and preserves unavailable pricing"
             (and (= 3 (gethash "endpoint_count" summary))
                  (eq :true (gethash "pricing_available" balanced))
                  (< (abs (- 0.05d0 (gethash "prompt_min" balanced))) 1d-6)
                  (< (abs (- 0.3d0 (gethash "prompt_max" balanced))) 1d-6)
                  (< (abs (- 0.2d0 (gethash "completion_min" balanced))) 1d-6)
                  (< (abs (- 1.2d0 (gethash "completion_max" balanced))) 1d-6)
                  (equal "CheapHost" (gethash "endpoint" cheapest))
                  (eq :true (gethash "pricing_available" cheapest))
                  (< (abs (- 0.05d0 (gethash "prompt" cheapest))) 1d-6)
                  (< (abs (- 0.2d0 (gethash "completion" cheapest))) 1d-6)
                  (equal "UnpricedFast" (gethash "endpoint" fastest))
                  (= 250d0 (gethash "throughput" fastest))
                  (eq :false (gethash "pricing_available" fastest)))))
    (let* ((priced-fast (openrouter-routing-summary
                         "{\"data\":{\"endpoints\":[{\"provider_name\":\"CheapHost\",\"status\":0,\"pricing\":{\"prompt\":\"0.00000005\",\"completion\":\"0.0000002\"},\"throughput_last_30m\":{\"p50\":40}},{\"provider_name\":\"FastHost\",\"status\":0,\"pricing\":{\"prompt\":\"0.0000003\",\"completion\":\"0.0000012\"},\"throughput_last_30m\":{\"p50\":180}}]}}"))
           (fastest (gethash "throughput" priced-fast)))
      (check "Fastest routing reports rates from the fastest candidate endpoint and names it"
             (and (equal "FastHost" (gethash "endpoint" fastest))
                  (eq :true (gethash "pricing_available" fastest))
                  (< (abs (- 0.3d0 (gethash "prompt" fastest))) 1d-6)
                  (< (abs (- 1.2d0 (gethash "completion" fastest))) 1d-6)
                  (= 180d0 (gethash "throughput" fastest)))))
    (let ((session (open-session dir)))
      (unwind-protect
           (let* ((p-bal (accept-prompt session "some/model" "a" "low" "some/model" "low" "openrouter" "openrouter" :null :null))
                  (p-price (accept-prompt session "some/model" "b" "low" "some/model" "low" "openrouter" "openrouter" "price" "throughput"))
                  (req-bal (build-request session p-bal))
                  (req-price (build-request session p-price))
                  (sub-req (delegation-request p-price "subtask")))
             (check "Balanced omits provider.sort while price and throughput set provider.sort"
                    (and (not (nth-value 1 (gethash "provider" req-bal)))
                         (equal "price" (gethash "sort" (gethash "provider" req-price)))
                         (equal "throughput" (gethash "sort" (gethash "provider" sub-req))))))
        (close-session session)))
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
                             (not (search "secret-sentinel" (gethash "error" event))))))
               (check "Explicit null error field in SSE chunk does not fail the stream"
                      (let ((chunks '()))
                        (with-input-from-string
                            (input (format nil "~Adata: {\"error\":null,\"choices\":[{\"delta\":{\"content\":\"ok\"}}]}~%~%data: [DONE]~%~%"
                                           header))
                          (read-openrouter-response input (lambda (kind val) (when (eq kind :text) (push val chunks)))))
                        (equal '("ok") chunks)))))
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
           (direct-count 0)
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
                              (sb-ext:string-to-octets
                               (if (= 1 (incf direct-count)) (format nil "data: [DONE]~%~%") complete-wire)
                               :external-format :utf-8)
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
               (check "An empty completion is retried once and only the successful reply is emitted"
                      (and (null direct-error) (= direct-count 2)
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
