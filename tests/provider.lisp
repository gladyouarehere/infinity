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
                  (p-pin (accept-prompt session "some/model" "c" "low" "some/model" "low" "openrouter" "openrouter"
                                        (jobj "only" #("nebius")) (jobj "only" #("river") "allow_fallbacks" :false)))
                  (req-bal (build-request session p-bal))
                  (req-price (build-request session p-price))
                  (req-pin (build-request session p-pin))
                  (sub-req (delegation-request p-price "subtask"))
                  (sub-pin (delegation-request p-pin "subtask"))
                  (pin-prov (gethash "provider" req-pin))
                  (sub-pin-prov (gethash "provider" sub-pin)))
             (check "Balanced omits provider.sort while price and throughput set provider.sort"
                    (and (not (nth-value 1 (gethash "provider" req-bal)))
                         (equal "price" (gethash "sort" (gethash "provider" req-price)))
                         (equal "throughput" (gethash "sort" (gethash "provider" sub-req)))))
             (check "OpenRouter requests attach session_id for sticky prompt caching on orchestrator and subagents"
                    (and (equal (session-id session) (gethash "session_id" req-bal))
                         (equal (session-id session) (gethash "session_id" req-price))
                         (equal (session-id session) (gethash "session_id" sub-req))))
             (check "OpenRouter provider.only allowlist pins upstreams and defaults allow_fallbacks to false"
                    (and (hash-table-p pin-prov)
                         (equalp #("nebius") (gethash "only" pin-prov))
                         (eq :false (gethash "allow_fallbacks" pin-prov))
                         (hash-table-p sub-pin-prov)
                         (equalp #("river") (gethash "only" sub-pin-prov))
                         (eq :false (gethash "allow_fallbacks" sub-pin-prov))
                         (null (openrouter-provider-object (jobj "only" #())))
                         (null (openrouter-provider-object (jobj "only" "nebius"))))))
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
                      (let ((sent (contents first)))
                        (and (equal (last sent) '("first"))
                             (not (member "second" sent :test #'equal))
                             (not (member "third" sent :test #'equal)))))
               (check "OpenRouter stream joins Unicode chunks across SSE events"
                      (equal "λ雪"
                             (gethash
                              "text"
                              (run first
                                   (format nil "~A: heartbeat~%~%data: {~%data: \"choices\":[{\"delta\":{\"content\":\"λ\"}}]}~%~%data: {\"choices\":[{\"delta\":{\"content\":\"雪\"}}]}~%~%data: [DONE]~%~%"
                                           header)))))
               (check "The next queued request includes the first reply even when accepted before it"
                      (equal (last (contents second) 3) '("first" "λ雪" "second")))
               (check "A truncated response is marked failed instead of completed"
                      (let ((event (run second
                                        (format nil "~Adata: {\"choices\":[{\"delta\":{\"content\":\"partial\"}}]}~%~%"
                                                header))))
                        (and (equal "failed" (gethash "status" event))
                             (search "[DONE]" (gethash "error" event)))))
               (check "A failed turn stays in later model context as a note, never as a reply"
                      (let ((tail (last (contents third) 5)))
                        (and (equal (subseq tail 0 3) '("first" "λ雪" "second"))
                             (search "[This turn ended without an answer: failed" (fourth tail))
                             (equal "third" (fifth tail)))))
               (check "HTTP authentication failures do not expose the provider body"
                      (let ((event (run third (format nil "HTTP/2 401~%~%secret-sentinel"))))
                        (and (equal "failed" (gethash "status" event))
                             (search "HTTP 401" (gethash "error" event))
                             (not (search "secret-sentinel" (gethash "error" event))))))
               (check "Other HTTP failures name the provider's JSON error message"
                      (let ((event (run third (format nil "HTTP/2 400~%~%{\"error\":{\"code\":400,\"message\":\"context too long\"}}"))))
                        (and (equal "failed" (gethash "status" event))
                             (search "HTTP 400 (context too long)" (gethash "error" event)))))
               (check "Mid-stream provider errors name the provider's message"
                      (let ((event (run third (format nil "~Adata: {\"error\":{\"message\":\"upstream overloaded\"}}~%~%" header))))
                        (and (equal "failed" (gethash "status" event))
                             (search "(upstream overloaded)" (gethash "error" event)))))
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
             (check "Cold boot restores completed turns and keeps failed ones as notes"
                    (let ((tail (last (map 'list (lambda (message) (gethash "content" message))
                                           (subseq (gethash "messages" (build-request session prompt)) 1))
                                      7)))
                      (and (equal (subseq tail 0 3) '("first" "λ雪" "second"))
                           (search "without an answer: failed" (fourth tail))
                           (equal "third" (fifth tail))
                           (search "without an answer: failed" (sixth tail))
                           (equal "after restart" (seventh tail))))))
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
          (sb-thread:terminate-thread worker))))
    ;; Native OpenRouter streaming tool_calls, reasoning_details, failure handling, and round-trip tests.
    (let ((header (format nil "HTTP/2 200~%Content-Type: text/event-stream~%~%")))
      (flet ((decode-sse (wire)
               (let ((events '()))
                 (with-input-from-string (input (concatenate 'string header wire))
                   (read-openrouter-response input (lambda (k v) (push (list k v) events))))
                 (nreverse events))))
        ;; 1. Fragmented delta.tool_calls: split name/args, parallel calls, reused index with new id,
        ;;    omitted index/type, trailing usage-only chunk.
        (let* ((wire
                 (concatenate
                  'string
                  (format nil "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_a\",\"type\":\"function\",\"function\":{\"name\":\"infinity_\",\"arguments\":\"\"}}]}}]}~%~%")
                  (format nil "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"name\":\"file\",\"arguments\":\"{\\\"op\\\":\\\"list\\\"\"}}]}}]}~%~%")
                  (format nil "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"}\"}},{\"index\":1,\"id\":\"call_b\",\"function\":{\"name\":\"infinity_lisp\",\"arguments\":\"{\\\"op\\\":\\\"status\\\"}\"}}]}}]}~%~%")
                  (format nil "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_c\",\"function\":{\"name\":\"infinity_lisp\",\"arguments\":\"{\\\"op\\\":\\\"status\\\"}\"}}]}}]}~%~%")
                  (format nil "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"id\":\"call_d\",\"function\":{\"name\":\"infinity_gui\",\"arguments\":\"{\\\"op\\\":\\\"status\\\"}\"}}]}}]}~%~%")
                  (format nil "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"tool_calls\"}]}~%~%")
                  (format nil "data: {\"choices\":[],\"usage\":{\"total_tokens\":42}}~%~%")
                  (format nil "data: [DONE]~%~%")))
               (events (decode-sse wire))
               (tc-event (find :tool-calls events :key #'first))
               (calls (second tc-event)))
          (check "OpenRouter SSE aggregates split, parallel, reused-index, and index-less tool_calls"
                 (and tc-event (= 4 (length calls))
                      (equal "call_a" (gethash "id" (aref calls 0)))
                      (equal "infinity_file" (gethash "name" (gethash "function" (aref calls 0))))
                      (equal "{\"op\":\"list\"}" (gethash "arguments" (gethash "function" (aref calls 0))))
                      (equal "call_c" (gethash "id" (aref calls 1)))
                      (equal "infinity_lisp" (gethash "name" (gethash "function" (aref calls 1))))
                      (equal "call_b" (gethash "id" (aref calls 2)))
                      (equal "function" (gethash "type" (aref calls 2)))
                      (equal "call_d" (gethash "id" (aref calls 3)))
                      (find :progress events :key #'first)))
          (check "OpenRouter usage chunks are emitted as :usage for per-call accounting"
                 (eql 42 (gethash "total_tokens"
                                  (gethash "usage" (second (find :usage events :key #'first)))))))
        (let* ((write-start "{\"path\":\"out.txt\",\"content\":\"a\\")
               (write-end "\"b\\nnext\"}")
               (eval-start "{\"code\":\"(print ")
               (eval-end "\\\"hello\\\")\\n\"}")
               (observed '())
               (*evaluation-observer* (lambda (event) (push event observed)))
               (*trace-provider-tool-arguments* t)
               (*provider-response-metadata* (jobj))
               (calls nil))
          (flet ((chunk (index args &optional id name)
                   (let* ((fn (jobj "arguments" args))
                          (tc (jobj "index" index "function" fn)))
                     (when id (setf (gethash "id" tc) id))
                     (when name (setf (gethash "name" fn) name))
                     (format nil "data: ~A~%~%"
                             (json-encode
                              (jobj "choices" (vector (jobj "delta" (jobj "tool_calls" (vector tc))))))))))
            (setf calls
                  (second
                   (find :tool-calls
                         (decode-sse
                          (concatenate 'string
                                       (format nil "data: {\"id\":\"gen-test\",\"provider\":\"TestHost\",\"choices\":[{\"delta\":{\"reasoning\":\"private\"}}]}~%~%")
                                       (chunk 0 write-start "c-write" "infinity_file_write")
                                       (chunk 1 eval-start "c-eval" "infinity_lisp_eval")
                                       (chunk 0 write-end)
                                       (chunk 1 eval-end)
                                       (format nil "data: [DONE]~%~%")))
                         :key #'first))))
          (let* ((write-fn (gethash "function" (aref calls 0)))
                 (eval-fn (gethash "function" (aref calls 1)))
                 (write-args (gethash "arguments" write-fn))
                 (eval-args (gethash "arguments" eval-fn))
                 (trace (nreverse observed)))
            (check "Interleaved native write/eval replay restores raw arguments and decoded escapes"
                   (and (equal "infinity_file_write" (gethash "name" write-fn))
                        (equal "infinity_lisp_eval" (gethash "name" eval-fn))
                        (equal "out.txt" (gethash "path" (json-decode write-args)))
                        (equal (format nil "a\"b~%next") (gethash "content" (json-decode write-args)))
                        (equal (format nil "(print \"hello\")~%") (gethash "code" (json-decode eval-args)))))
            (check "Benchmark trace records tool fragments and finalized raw strings, but not reasoning"
                   (and (equal '("tool_call_delta" "tool_call_delta" "tool_call_delta" "tool_call_delta"
                                 "tool_call_arguments" "tool_call_arguments")
                               (mapcar (lambda (event) (gethash "kind" event)) trace))
                        (equal (list write-start eval-start write-end eval-end write-args eval-args)
                               (mapcar (lambda (event) (gethash "arguments" event)) trace))
                        (equal "gen-test" (gethash "id" *provider-response-metadata*))
                        (equal "TestHost" (gethash "provider" *provider-response-metadata*))))))
        ;; 2. Reasoning details merging: Anthropic text+signature, Gemini text+encrypted sharing index 0,
        ;;    OpenAI summary+encrypted, and fallback reasoning_content.
        (let* ((wire
                 (concatenate
                  'string
                  (format nil "data: {\"choices\":[{\"delta\":{\"reasoning_details\":[{\"type\":\"reasoning.text\",\"format\":\"anthropic-claude-v1\",\"index\":0,\"text\":\"Step 1. \"}]}}]}~%~%")
                  (format nil "data: {\"choices\":[{\"delta\":{\"reasoning_details\":[{\"type\":\"reasoning.text\",\"format\":\"anthropic-claude-v1\",\"index\":0,\"text\":\"Step 2.\"}]}}]}~%~%")
                  (format nil "data: {\"choices\":[{\"delta\":{\"reasoning_details\":[{\"type\":\"reasoning.text\",\"format\":\"anthropic-claude-v1\",\"index\":0,\"signature\":\"SIG123\"}]}}]}~%~%")
                  (format nil "data: {\"choices\":[{\"delta\":{\"reasoning_details\":[{\"type\":\"reasoning.encrypted\",\"format\":\"google-gemini-v1\",\"index\":0,\"id\":\"call_1\",\"data\":\"ENC_A\"}]}}]}~%~%")
                  (format nil "data: {\"choices\":[{\"delta\":{\"reasoning_details\":[{\"type\":\"reasoning.encrypted\",\"format\":\"google-gemini-v1\",\"index\":1,\"id\":\"call_2\",\"data\":\"ENC_B\"}]}}]}~%~%")
                  (format nil "data: {\"choices\":[{\"delta\":{\"reasoning_details\":[{\"type\":\"reasoning.summary\",\"format\":\"openai-responses-v1\",\"index\":2,\"summary\":\"Sum \"}]}}]}~%~%")
                  (format nil "data: {\"choices\":[{\"delta\":{\"reasoning_details\":[{\"type\":\"reasoning.summary\",\"format\":\"openai-responses-v1\",\"index\":2,\"summary\":\"done.\"}]}}]}~%~%")
                  (format nil "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_1\",\"type\":\"function\",\"function\":{\"name\":\"infinity_file\",\"arguments\":\"{\\\"op\\\":\\\"list\\\"}\"}}]}}]}~%~%")
                  (format nil "data: [DONE]~%~%")))
               (events (decode-sse wire))
               (rd (second (find :reasoning-details events :key #'first))))
          (check "OpenRouter merges reasoning.text+signature and summary while keeping encrypted blocks distinct"
                 (and (vectorp rd) (= 4 (length rd))
                      (equal "reasoning.text" (gethash "type" (aref rd 0)))
                      (equal "Step 1. Step 2." (gethash "text" (aref rd 0)))
                      (equal "SIG123" (gethash "signature" (aref rd 0)))
                      (equal "reasoning.encrypted" (gethash "type" (aref rd 1)))
                      (equal "ENC_A" (gethash "data" (aref rd 1)))
                      (equal "reasoning.encrypted" (gethash "type" (aref rd 2)))
                      (equal "ENC_B" (gethash "data" (aref rd 2)))
                      (equal "reasoning.summary" (gethash "type" (aref rd 3)))
                      (equal "Sum done." (gethash "summary" (aref rd 3))))))
        (let* ((wire
                 (concatenate
                  'string
                  (format nil "data: {\"choices\":[{\"delta\":{\"reasoning_content\":\"Think \"}}]}~%~%")
                  (format nil "data: {\"choices\":[{\"delta\":{\"reasoning_content\":\"deep.\"}}]}~%~%")
                  (format nil "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"c1\",\"function\":{\"name\":\"infinity_file\",\"arguments\":\"{\\\"op\\\":\\\"list\\\"}\"}}]}}]}~%~%")
                  (format nil "data: [DONE]~%~%")))
               (events (decode-sse wire))
               (rf (second (find :reasoning events :key #'first))))
          (check "OpenRouter preserves fallback reasoning_content when reasoning_details is absent"
                 (and (consp rf) (equal "reasoning_content" (car rf)) (equal "Think deep." (cdr rf)))))
        ;; 3. Failure modes: length finish, truncated stream, missing id/name, empty tool_calls finish.
        (let ((emitted-calls nil) (failed nil))
          (handler-case
              (with-input-from-string
                  (input (concatenate 'string header
                                      (format nil "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"c1\",\"function\":{\"name\":\"infinity_file\",\"arguments\":\"{\\\"op\\\":\\\"write\\\"\"}}]}}]}~%~%")
                                      (format nil "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"length\"}]}~%~%")
                                      (format nil "data: [DONE]~%~%")))
                (read-openrouter-response input (lambda (k v) (declare (ignore v)) (when (eq k :tool-calls) (setf emitted-calls t)))))
            (openrouter-error () (setf failed t)))
          (check "finish_reason length mid-tool-call fails and executes zero calls"
                 (and failed (not emitted-calls))))
        (let ((emitted-calls nil) (failed nil))
          (handler-case
              (with-input-from-string
                  (input (concatenate 'string header
                                      (format nil "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"c1\",\"function\":{\"name\":\"infinity_file\",\"arguments\":\"{\\\"op\\\":\\\"list\\\"}\"}}]}}]}~%~%")))
                (read-openrouter-response input (lambda (k v) (declare (ignore v)) (when (eq k :tool-calls) (setf emitted-calls t)))))
            (openrouter-error () (setf failed t)))
          (check "Truncated SSE stream without [DONE] emits zero tool calls"
                 (and failed (not emitted-calls))))
        (dolist (bad-wire
                 (list (format nil "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"name\":\"infinity_file\",\"arguments\":\"{}\"}}]}}]}~%~%data: [DONE]~%~%")
                       (format nil "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"c1\",\"function\":{\"arguments\":\"{}\"}}]}}]}~%~%data: [DONE]~%~%")))
          (let ((failed nil))
            (handler-case (decode-sse bad-wire)
              (openrouter-error () (setf failed t)))
            (check "Tool call missing id or function name fails cleanly" failed)))
        (let ((empty-err nil))
          (handler-case
              (decode-sse (format nil "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"tool_calls\"}]}~%~%data: [DONE]~%~%"))
            (openrouter-empty-reply () (setf empty-err t)))
          (check "finish_reason tool_calls with zero calls signals openrouter-empty-reply for retry" empty-err))))
    ;; 4. openrouter-model-options caches supported_parameters for tools vs text-only models.
    (progn
      (openrouter-model-options
       "{\"data\":[{\"id\":\"test/with-tools\",\"supported_parameters\":[\"temperature\",\"tools\",\"tool_choice\"]},{\"id\":\"test/no-tools\",\"supported_parameters\":[\"temperature\"]}]}")
      (check "Catalog caches native tool support per OpenRouter model"
             (and (openrouter-model-supports-tools-p "test/with-tools")
                  (not (openrouter-model-supports-tools-p "test/no-tools"))
                  (openrouter-model-supports-tools-p "test/unknown-model")))
      (let ((*request-provider* "openrouter")
            (seen-tools :unset))
        (call-with-file-tools
         (lambda (req emit)
           (setf seen-tools (nth-value 1 (gethash "tools" req)))
           (funcall emit :text "plain")
           (funcall emit :done nil))
         (jobj "model" "test/no-tools" "messages" #())
         #'identity)
        (check "OpenRouter omits tools for models whose catalog lacks tools support"
               (not seen-tools))))
    ;; 5. End-to-end run-model-step + read-openrouter-response batched native tool loop & scoping.
    (with-temp-dir (workspace)
      (uiop:with-current-directory (workspace)
        (with-open-file (out "hello.txt" :direction :output :if-does-not-exist :create)
          (write-line "world" out))
        (let ((session (open-session workspace))
              (header (format nil "HTTP/2 200~%Content-Type: text/event-stream~%~%"))
              (requests '())
              (round 0))
          (unwind-protect
               (let* ((prompt (accept-prompt session "test/with-tools" "Read hello.txt and write out.txt"))
                      (res
                        (run-model-step
                         session prompt
                         (lambda (req emit)
                           (push (json-decode (json-encode req)) requests)
                           (let ((wire
                                   (case (incf round)
                                     (1 (concatenate
                                         'string header
                                         (format nil "data: {\"choices\":[{\"delta\":{\"content\":\"Working on it.\",\"reasoning_details\":[{\"type\":\"reasoning.text\",\"index\":0,\"text\":\"Plan\"}]}}]}~%~%")
                                         (format nil "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"tc_1\",\"type\":\"function\",\"function\":{\"name\":\"infinity_file\",\"arguments\":\"{\\\"op\\\":\\\"read\\\",\\\"path\\\":\\\"hello.txt\\\"}\"}},{\"index\":1,\"id\":\"tc_2\",\"type\":\"function\",\"function\":{\"name\":\"infinity_file_write\",\"arguments\":\"{\\\"path\\\":\\\"out.txt\\\",\\\"content\\\":\\\"copied\\\"}\"}}]}}]}~%~%")
                                         (format nil "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"tool_calls\"}]}~%~%")
                                         (format nil "data: [DONE]~%~%")))
                                     (t (concatenate
                                         'string header
                                         (format nil "data: {\"choices\":[{\"delta\":{\"content\":\"All done.\"},\"finish_reason\":\"stop\"}]}~%~%")
                                         (format nil "data: [DONE]~%~%"))))))
                             (with-input-from-string (input wire)
                               (read-openrouter-response input emit))
                             (funcall emit :done nil)))
                         (constantly nil)))
                      (ordered (nreverse requests))
                      (req1 (first ordered))
                      (req2 (second ordered))
                      (tools1 (gethash "tools" req1))
                      (tool-names1 (map 'list (lambda (tdef) (gethash "name" (gethash "function" tdef))) tools1))
                      (msgs2 (gethash "messages" req2))
                      (asst (aref msgs2 (- (length msgs2) 3)))
                      (t1 (aref msgs2 (- (length msgs2) 2)))
                      (t2 (aref msgs2 (- (length msgs2) 1)))
                      (events (session-events session)))
                 (check "OpenRouter native tool turn sends scoped tools, executes batch, preserves reasoning_details, resets narration, and completes"
                        (and (= round 2)
                             (equal "assistant.completed" (gethash "event" res))
                             (equal "All done." (gethash "text" res))
                             (equal "auto" (gethash "tool_choice" req1))
                             (member "infinity_file" tool-names1 :test #'equal)
                             (member "infinity_file_write" tool-names1 :test #'equal)
                             (member "infinity_lisp" tool-names1 :test #'equal)
                             (member "infinity_lisp_eval" tool-names1 :test #'equal)
                             (member "infinity_gui" tool-names1 :test #'equal)
                             (equal "assistant" (gethash "role" asst))
                             (equal "Working on it." (gethash "content" asst))
                             (= 2 (length (gethash "tool_calls" asst)))
                             (= 1 (length (gethash "reasoning_details" asst)))
                             (equal "tool" (gethash "role" t1))
                             (equal "tc_1" (gethash "tool_call_id" t1))
                             (search "world" (gethash "content" t1))
                             (equal "tool" (gethash "role" t2))
                             (equal "tc_2" (gethash "tool_call_id" t2))
                             (equal "copied" (uiop:read-file-string "out.txt"))
                             (find "assistant.reset" events :key (lambda (e) (gethash "event" e)) :test #'equal)
                             (= 2 (count-if (lambda (e) (equal "command.finished" (gethash "event" e))) events)))))
            (close-session session)))
        ;; Verify subagent scope excludes orchestrator-only tools (infinity_lisp, infinity_gui).
        (let ((*tool-execution-scope* :all))
          (let* ((sub-tools (openrouter-tool-definitions))
                 (names (map 'list (lambda (tdef) (gethash "name" (gethash "function" tdef))) sub-tools)))
            (check "Subagent OpenRouter tool definitions exclude orchestrator-only tools"
                   (and (member "infinity_file" names :test #'equal)
                        (member "infinity_file_write" names :test #'equal)
                        (not (member "infinity_lisp" names :test #'equal))
                        (not (member "infinity_lisp_eval" names :test #'equal))
                        (not (member "infinity_gui" names :test #'equal))))))
        ;; 6. Local HTTP server round-trip through provider-transport inside call-with-file-tools.
        (let* ((http-round 0)
               (captured-bodies '())
               (server
                 (start-http-server
                  0
                  (lambda (method path headers body)
                    (declare (ignore method path headers))
                    (push (json-decode (sb-ext:octets-to-string body :external-format :utf-8))
                          captured-bodies)
                    (http-response
                     200 "text/event-stream"
                     (lambda (stream)
                       (let ((payload
                               (if (= 1 (incf http-round))
                                   (concatenate
                                    'string
                                    (format nil "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"http_tc_1\",\"type\":\"function\",\"function\":{\"name\":\"infinity_file\",\"arguments\":\"{\\\"op\\\":\\\"read\\\",\\\"path\\\":\\\"hello.txt\\\"}\"}}]}}]}~%~%")
                                    (format nil "data: [DONE]~%~%"))
                                   (concatenate
                                    'string
                                    (format nil "data: {\"choices\":[{\"delta\":{\"content\":\"Read world.\"},\"finish_reason\":\"stop\"}]}~%~%")
                                    (format nil "data: [DONE]~%~%")))))
                         (write-sequence (sb-ext:string-to-octets payload :external-format :utf-8) stream)
                         (finish-output stream)))))))
               (url (format nil "http://127.0.0.1:~D/" (http-server-port server))))
          (unwind-protect
               (let* ((*request-provider* "openrouter")
                      (reply
                        (with-output-to-string (out)
                          (call-with-file-tools
                           (lambda (req emit)
                             (provider-transport url "test-key" req emit
                                                 :protocol "=http" :connect-timeout 5 :max-time 30))
                           (jobj "model" "test/with-tools" "stream" :true
                                 "session_id" "sess-sticky-1"
                                 "messages" (vector (jobj "role" "user" "content" "Read hello.txt")))
                           (lambda (text) (write-string text out)))))
                      (bodies (nreverse captured-bodies))
                      (b1 (first bodies))
                      (b2 (second bodies))
                      (b2-msgs (gethash "messages" b2)))
                 (check "provider-transport sends tools/tool_choice and session_id over HTTP and completes native tool round-trip"
                        (and (= http-round 2)
                             (equal "Read world." reply)
                             (vectorp (gethash "tools" b1))
                             (equal "auto" (gethash "tool_choice" b1))
                             (equal "sess-sticky-1" (gethash "session_id" b1))
                             (equal "tool" (gethash "role" (aref b2-msgs (1- (length b2-msgs)))))
                             (equal "http_tc_1" (gethash "tool_call_id" (aref b2-msgs (1- (length b2-msgs))))))))
            (stop-http-server server)))))))
