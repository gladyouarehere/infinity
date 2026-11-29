(in-package #:cl-user)

(defmacro with-web-test-stream ((input port after &optional last-id) &body body)
  (let ((curl (gensym "SSE-CURL")))
    `(let ((,curl (sb-ext:run-program
                   "curl" (append '("--silent" "--no-buffer" "--include" "--max-time" "4")
                                  (when ,last-id (list "-H" (format nil "Last-Event-ID: ~D" ,last-id)))
                                  (list (format nil "http://127.0.0.1:~D/api/events?after=~D" ,port ,after)))
                   :search t :wait nil :output :stream :error nil :external-format :utf-8)))
       (unwind-protect
            (let ((,input (sb-ext:process-output ,curl)))
              (let* ((status (openrouter-line ,input))
                     (headers (loop for line = (openrouter-line ,input)
                                    while (and line (plusp (length line))) collect line)))
                (check "The connection is an SSE response"
                       (and (equal "HTTP/1.1 200 OK" status)
                            (member "Content-Type: text/event-stream; charset=utf-8"
                                    headers :test #'equal))))
              ,@body)
         (sb-ext:process-kill ,curl 15)
         (sb-ext:process-wait ,curl)
         (sb-ext:process-close ,curl)))))

(defun check-web-event (input id name text)
  (check (format nil "SSE delivers ~A with ID ~D and its exact text" name id)
         (and (equal (format nil "id: ~D" id)
                     (loop for line = (openrouter-line input)
                           while (and line (or (zerop (length line)) (char= #\: (char line 0))))
                           finally (return line)))
              (equal (concatenate 'string "event: " name) (openrouter-line input))
              (let ((data (openrouter-line input)))
                (and data (>= (length data) 6) (string= "data: " data :end2 6)
                     (equal text (gethash "text" (json-decode (subseq data 6))))))
              (equal "" (openrouter-line input)))))

(defun check-web-status-event (input id status text)
  (check (format nil "SSE delivers task.status ~A with ID ~D" status id)
         (and (equal (format nil "id: ~D" id)
                     (loop for line = (openrouter-line input)
                           while (and line (or (zerop (length line)) (char= #\: (char line 0))))
                           finally (return line)))
              (equal "event: task.status" (openrouter-line input))
              (let* ((data (openrouter-line input))
                     (event (and data (json-decode (subseq data 6)))))
                (and event
                     (equal status (gethash "status" event))
                     (or (null text) (equal text (gethash "text" event)))
                     (not (nth-value 1 (gethash "cancellation_token" event)))))
              (equal "" (openrouter-line input)))))

(defun web-test-snapshot (port)
  (let ((response (http-test-request port "/api/session")))
    (json-decode (subseq response (1+ (position #\Newline response :from-end t))))))

(defun run-web-stream-tests (session queue port)
  (let* ((prompt (submit-prompt queue session "some/model" "stream this"))
         (cursor (gethash "id" prompt))
         (first-chunk (format nil "one~%"))
         (reply (concatenate 'string first-chunk "two")))
    (next-prompt queue)
    (with-web-test-stream (input port cursor)
      (run-model-step
       session prompt
       (lambda (request emit)
         (declare (ignore request))
         (funcall emit :text first-chunk)
         (check-web-event input (+ cursor 1) "assistant.delta" first-chunk)
         (let* ((state (web-test-snapshot port))
                (partial (aref (gethash "events" state) (1- (length (gethash "events" state))))))
           (check "A reload can resume an in-progress reply from its snapshot cursor"
                  (and (= (+ cursor 1) (gethash "cursor" state))
                       (equal "assistant.delta" (gethash "event" partial))
                       (equal (concatenate 'string (gethash "turn_id" prompt) "-reply")
                              (gethash "message_id" partial))
                       (equal first-chunk (gethash "text" partial)))))
         (submit-prompt queue session "some/model" "follow-up")
         (check-web-event input (+ cursor 2) "prompt.accepted" "follow-up")
         (funcall emit :text "two")
         (check-web-event input (+ cursor 3) "assistant.delta" "two")
         (funcall emit :done nil))
       (constantly nil))
      (check-web-event input (+ cursor 4) "assistant.completed" reply))
    (with-web-test-stream (input port cursor (+ cursor 1))
      (check-web-event input (+ cursor 2) "prompt.accepted" "follow-up")
      (check-web-event input (+ cursor 3) "assistant.delta" "two")
      (check-web-event input (+ cursor 4) "assistant.completed" reply))
    (check "Finishing a reply keeps its timeline position ahead of the queued follow-up"
           (let ((events (gethash "events" (web-test-snapshot port))))
             (and (equal reply (gethash "text" (aref events (- (length events) 2))))
                  (equal "follow-up" (gethash "text" (aref events (1- (length events))))))))))

(defun web-test-row (events message-id)
  (loop for event across events
        when (equal message-id (gethash "message_id" event)) return event))

(defun web-test-row-count (events message-id)
  (loop for event across events
        count (equal message-id (gethash "message_id" event))))

(defun run-web-lifecycle-projection-tests ()
  (with-temp-dir (dir)
    (let ((session (open-session dir)))
      (unwind-protect
           (flet ((child-context (index)
                    (list "task_id" (format nil "subagent-~D" index)
                          "turn_id" (format nil "u4s~D" index)
                          "message_id" (format nil "u4s~D-reply" index)
                          "revision" *body-revision* "model" "sub/model" "reasoning" :null
                          "cancellation_token" "secret-token" "authorization" "Bearer secret")))
             (let ((running (apply #'record-event session "task.status" "status" "running"
                                   (child-context 1))))
               (check "A delegated running status projects one public row without private fields"
                      (let* ((events (web-visible-events session))
                             (row (web-test-row events "u4s1-reply"))
                             (public (web-public-event running)))
                        (and (web-public-event-p running)
                             (= 1 (web-test-row-count events "u4s1-reply"))
                             (equal "running" (gethash "status" row))
                             (equal "subagent-1" (gethash "task_id" row))
                             (not (nth-value 1 (gethash "cancellation_token" public)))
                             (not (nth-value 1 (gethash "authorization" public)))
                             (not (nth-value 1 (gethash "cancellation_token" row)))))))
             (apply #'record-event session "task.status" "status" "responding"
                    "text" "first chunk" (child-context 1))
             (check "A delegated responding status updates the same row with its first chunk"
                    (let* ((events (web-visible-events session))
                           (row (web-test-row events "u4s1-reply")))
                      (and (= 1 (web-test-row-count events "u4s1-reply"))
                           (equal "responding" (gethash "status" row))
                           (equal "first chunk" (gethash "text" row)))))
             (apply #'record-event session "assistant.completed" "text" "full reply"
                    (child-context 1))
             (check "A completed child replaces its row in place with no duplicate"
                    (let* ((events (web-visible-events session))
                           (row (web-test-row events "u4s1-reply")))
                      (and (= 1 (web-test-row-count events "u4s1-reply"))
                           (equal "assistant.completed" (gethash "event" row))
                           (equal "full reply" (gethash "text" row))
                           (not (nth-value 1 (gethash "status" row)))
                           (not (nth-value 1 (gethash "cancellation_token" row))))))
             (let ((failed (apply #'record-event session "task.status" "status" "failed"
                                  "error" "Subagent 2 failed: unsupported model" (child-context 2)))
                   (cancelled (apply #'record-event session "task.status" "status" "cancelled"
                                     (child-context 3))))
               (check "Failed and cancelled children surface one status row each"
                      (let ((events (web-visible-events session)))
                        (and (every #'web-public-event-p (list failed cancelled))
                             (= 1 (web-test-row-count events "u4s2-reply"))
                             (equal "failed" (gethash "status" (web-test-row events "u4s2-reply")))
                             (equal "Subagent 2 failed: unsupported model"
                                    (gethash "error" (web-test-row events "u4s2-reply")))
                             (= 1 (web-test-row-count events "u4s3-reply"))
                             (equal "cancelled" (gethash "status" (web-test-row events "u4s3-reply")))
                             (every (lambda (id)
                                      (not (nth-value 1 (gethash "cancellation_token"
                                                                 (web-test-row events id)))))
                                    '("u4s2-reply" "u4s3-reply")))))))
        (close-session session)))))

(defun run-web-lifecycle-stream-test (session port)
  (let* ((context (list "task_id" "subagent-7" "turn_id" "u9s7"
                        "message_id" "u9s7-reply" "revision" *body-revision*
                        "model" "sub/model" "reasoning" :null "cancellation_token" "secret-token"))
         (running (apply #'record-event session "task.status" "status" "running" context))
         (responding (apply #'record-event session "task.status" "status" "responding"
                            "text" "first chunk" context))
         (cancelled (apply #'record-event session "task.status" "status" "cancelled" context))
         (after (1- (gethash "id" running))))
    (with-web-test-stream (input port after)
      (check-web-status-event input (gethash "id" running) "running" nil)
      (check-web-status-event input (gethash "id" responding) "responding" "first chunk")
      (check-web-status-event input (gethash "id" cancelled) "cancelled" nil))))

(defun run-web-catalog-test ()
  (with-temp-dir (dir)
    (let* ((session (open-session dir))
           (queue (make-prompt-queue))
           (loading (sb-thread:make-semaphore))
           (release (sb-thread:make-semaphore))
           (finished (sb-thread:make-semaphore))
           (calls 0)
           (server (start-web-viewer session queue "some/model" :port 0
                     :load-models (lambda ()
                                    (incf calls)
                                    (sb-thread:signal-semaphore loading)
                                    (sb-thread:wait-on-semaphore release :timeout 4)
                                    (sb-thread:signal-semaphore finished)
                                    (vector (jobj "id" "other/model" "efforts" #("low"))))))
           (port (http-server-port server))
           (catalog (sb-thread:make-thread (lambda () (http-test-request port "/api/models")))))
      (unwind-protect
           (progn
             (check "Catalog load has started" (sb-thread:wait-on-semaphore loading :timeout 3))
             (check "A default prompt is accepted while catalog discovery is blocked"
                    (and (search "HTTP/1.1 202"
                                 (http-test-request port "/api/prompts" :method "POST"
                                                    :data "{\"text\":\"while loading\"}"
                                                    :content-type "application/json"))
                         (not (sb-thread:try-semaphore finished))
                         (equal "some/model" (gethash "model" (next-prompt queue)))))
             (sb-thread:signal-semaphore release)
             (check "Catalog discovery publishes one cached result"
                    (and (search "other/model" (sb-thread:join-thread catalog :timeout 3 :default ""))
                         (search "other/model" (http-test-request port "/api/models"))
                         (= 1 calls))))
        (sb-thread:signal-semaphore release)
        (when (sb-thread:thread-alive-p catalog)
          (sb-thread:join-thread catalog :timeout 5 :default nil))
        (stop-http-server server)
        (close-session session)))))

(defun run-web-observability-and-stop-tests ()
  (with-temp-dir (dir)
    (let* ((session (open-session dir))
           (queue (make-prompt-queue))
           (task-ctrl (make-task-controller))
           (server (start-web-viewer session queue "some/model" :port 0
                                     :task-controller task-ctrl))
           (port (http-server-port server)))
      (unwind-protect
           (progn
             ;; 1. Dynamic capabilities endpoint reflects built-in and live custom commands
             (let ((caps (http-test-request port "/api/capabilities")))
               (check "GET /api/capabilities returns built-in tools including file, process, and lisp"
                      (and (search "HTTP/1.1 200 OK" caps)
                           (search "\"name\":\"file\"" caps)
                           (search "\"name\":\"process\"" caps)
                           (search "\"name\":\"lisp\"" caps)
                           (search "\"pid\":" caps))))
             ;; 2. Tool call & revision events project cleanly into /api/session and stream over SSE
             (let* ((started (record-event session "command.started"
                                           "call_id" "c99" "command" "file" "op" "replace_text"
                                           "summary" "src/demo.lisp"
                                           "arguments" "{\"op\":\"replace_text\",\"path\":\"src/demo.lisp\"}"
                                           "status" "running" "revision" *body-revision*
                                           "task_id" "foreground" "turn_id" "u1"))
                    (finished (record-event session "command.finished"
                                            "call_id" "c99" "command" "file" "op" "replace_text"
                                            "summary" "src/demo.lisp" "status" "ok"
                                            "elapsed_ms" 12
                                            "result" "{\"applied\":true}"
                                            "diff" "--- a/src/demo.lisp\n+++ b/src/demo.lisp\n-old\n+new\n"
                                            "revision" *body-revision*
                                            "task_id" "foreground" "turn_id" "u1"))
                    (rev-ev (record-event session "revision.activated"
                                          "revision" "r2" "parent" "r1"
                                          "summary" "Improved demo"
                                          "paths" #("src/demo.lisp")
                                          "pid" (sb-posix:getpid) "rollback" :false))
                    (snap (web-test-snapshot port))
                    (events (gethash "events" snap))
                    (cmd-rows (remove-if-not (lambda (e) (equal "c99" (gethash "call_id" e))) events))
                    (rev-rows (remove-if-not (lambda (e) (equal "revision.activated" (gethash "event" e))) events)))
               (declare (ignore started finished rev-ev))
               (check "command.started and command.finished merge into one visible row preserving arguments, result, and diff"
                      (and (= 1 (length cmd-rows))
                           (equal "ok" (gethash "status" (aref cmd-rows 0)))
                           (search "replace_text" (gethash "arguments" (aref cmd-rows 0)))
                           (search "\"applied\":true" (gethash "result" (aref cmd-rows 0)))
                           (search "+new" (gethash "diff" (aref cmd-rows 0)))))
               (check "revision.activated appears in session snapshot alongside live PID"
                      (and (= 1 (length rev-rows))
                           (equal "r2" (gethash "revision" (aref rev-rows 0)))
                           (eql (sb-posix:getpid) (gethash "pid" snap)))))
             ;; 2c. Large results stay out of snapshots and load from /api/calls on demand.
             (let ((big (make-string 3000 :initial-element #\x)))
               (record-event session "command.started"
                             "call_id" "c98" "command" "file" "op" "read" "summary" "big"
                             "arguments" "{\"op\":\"read\"}" "status" "running"
                             "task_id" "foreground" "turn_id" "u1")
               (record-event session "command.finished"
                             "call_id" "c98" "command" "file" "op" "read" "summary" "big"
                             "status" "ok" "elapsed_ms" 1 "result" big
                             "task_id" "foreground" "turn_id" "u1")
               (let ((row (find "c98" (gethash "events" (web-test-snapshot port))
                                :key (lambda (e) (gethash "call_id" e)) :test #'equal))
                     (detail (http-test-request port "/api/calls/c98?turn_id=u1&task_id=foreground")))
                 (check "Snapshots omit large tool results and /api/calls serves the full call"
                        (and row
                             (not (nth-value 1 (gethash "result" row)))
                             (eq :true (gethash "details_omitted" row))
                             (search "HTTP/1.1 200" detail)
                             (search big detail)
                             (search "arguments" detail)
                             (search "HTTP/1.1 404" (http-test-request port "/api/calls/nope"))))))
             ;; 2a. Repeated call_id across different turns (e.g., legacy cross-restart journal) stays distinct
             (record-event session "command.started"
                           "call_id" "c1" "command" "file" "op" "list"
                           "summary" "turn-10" "arguments" "{\"turn\":10}"
                           "status" "running" "revision" "r1"
                           "task_id" "foreground" "turn_id" "u10")
             (record-event session "command.finished"
                           "call_id" "c1" "command" "file" "op" "list"
                           "summary" "turn-10" "status" "ok" "elapsed_ms" 4
                           "result" "{\"ok\":10}" "revision" "r1"
                           "task_id" "foreground" "turn_id" "u10")
             (record-event session "command.started"
                           "call_id" "c1" "command" "lisp" "op" "eval"
                           "summary" "turn-20" "arguments" "{\"turn\":20}"
                           "status" "running" "revision" "r2"
                           "task_id" "foreground" "turn_id" "u20")
             (record-event session "command.finished"
                           "call_id" "c1" "command" "lisp" "op" "eval"
                           "summary" "turn-20" "status" "ok" "elapsed_ms" 5
                           "result" "{\"ok\":20}" "revision" "r2"
                           "task_id" "foreground" "turn_id" "u20")
             (let* ((events (web-visible-events session))
                    (c1-rows (remove-if-not (lambda (e) (equal "c1" (gethash "call_id" e))) events)))
               (check "web-visible-events keeps repeated call_ids in separate turns as distinct merged rows"
                      (and (= 2 (length c1-rows))
                           (equal "u10" (gethash "turn_id" (aref c1-rows 0)))
                           (search "10" (gethash "arguments" (aref c1-rows 0)))
                           (search "10" (gethash "result" (aref c1-rows 0)))
                           (equal "u20" (gethash "turn_id" (aref c1-rows 1)))
                           (search "20" (gethash "arguments" (aref c1-rows 1)))
                           (search "20" (gethash "result" (aref c1-rows 1))))))
             ;; 2b. assistant.reset clears aborted narrated draft deltas in web-visible-events
             (let ((ctx (list "task_id" "foreground" "turn_id" "u-reset"
                              "message_id" "u-reset-reply" "revision" *body-revision*
                              "model" "some/model" "reasoning" :null)))
               (apply #'record-event session "assistant.delta" "text" "Narrated draft [[lisp]]{...}" ctx)
               (let ((reset-ev (apply #'record-event session "assistant.reset" ctx)))
                 (apply #'record-event session "assistant.delta" "text" "Clean streaming reply" ctx)
                 (let* ((events (web-visible-events session))
                        (row (web-test-row events "u-reset-reply")))
                   (check "assistant.reset is public and clears discarded draft deltas before later chunks"
                          (and (web-public-event-p reset-ev)
                               row
                               (equal "Clean streaming reply" (gethash "text" row)))))))
             ;; 2c. Live HTTP routes dispatch through named web-handle-request (hot-patchable without restart)
             (check "web-handle-request is a named live function for hot-patching HTTP routes"
                    (fboundp 'web-handle-request))
             ;; 3. POST /api/tasks/stop rejects cross-origin and cancels an active foreground turn
             (check "POST /api/tasks/stop rejects cross-origin requests"
                    (search "HTTP/1.1 403 Forbidden"
                            (http-test-request port "/api/tasks/stop" :method "POST"
                                               :origin "http://evil.example")))
             (let* ((entered (sb-thread:make-semaphore))
                    (prompt (accept-prompt session "some/model" "long running task"))
                    (worker
                      (sb-thread:make-thread
                       (lambda ()
                         (let ((*active-task-controller* task-ctrl))
                           (run-model-step
                            session prompt
                            (lambda (request emit)
                              (declare (ignore request emit))
                              (sb-thread:signal-semaphore entered)
                              (loop until (worker-cancelled-p *worker-cancellation*)
                                    do (sleep 0.01))
                              (worker-cancelled-fail))
                            (constantly nil))))
                       :name "test-stop-turn")))
               (check "Foreground turn starts and exposes active_task in /api/session"
                      (and (sb-thread:wait-on-semaphore entered :timeout 3)
                           (hash-table-p (gethash "active_task" (web-test-snapshot port)))))
               (let ((stop-res (http-test-request port "/api/tasks/stop" :method "POST"
                                                  :origin (format nil "http://127.0.0.1:~D" port))))
                 (sb-thread:join-thread worker :timeout 3)
                 (let ((cancelled (find-if (lambda (e)
                                             (and (equal "task.status" (gethash "event" e))
                                                  (equal "cancelled" (gethash "status" e))
                                                  (equal (gethash "turn_id" prompt) (gethash "turn_id" e))))
                                           (session-events session))))
                   (check "POST /api/tasks/stop cancels the running turn and records cancelled status"
                          (and (search "HTTP/1.1 200 OK" stop-res)
                               (search "\"stopped\":true" stop-res)
                               (not (null cancelled))
                               (eq :null (gethash "active_task" (web-test-snapshot port)))))))))
        (stop-http-server server)
        (close-session session)))))

(defun run-web-tests ()
  (run-web-catalog-test)
  (run-web-lifecycle-projection-tests)
  (run-web-observability-and-stop-tests)
  (with-temp-dir (dir)
    (let* ((session (open-session dir))
           (queue (make-prompt-queue))
           (server (start-web-viewer session queue "some/model" :port 0
                                     :load-models (lambda () (vector (jobj "id" "worker" "efforts" #("low"))))
                                     :load-routing (lambda (model-id)
                                                     (jobj "endpoint_count" 2
                                                           "balanced" (jobj "pricing_available" :true
                                                                            "prompt_min" 0.05d0 "prompt_max" 0.3d0
                                                                            "completion_min" 0.2d0 "completion_max" 1.2d0)
                                                           "price" (jobj "endpoint" (format nil "Cheap:~A" model-id)
                                                                         "prompt" 0.05d0 "completion" 0.2d0
                                                                         "throughput" :null "pricing_available" :true)
                                                           "throughput" (jobj "endpoint" "FastHost"
                                                                              "prompt" 0.3d0 "completion" 1.2d0
                                                                              "throughput" 180d0 "pricing_available" :true)))))
           (port (http-server-port server)))
      (unwind-protect
           (let ((response
                   (http-test-request port "/api/prompts" :method "POST"
                                      :data "{\"text\":\"from browser\"}"
                                      :content-type "application/json")))
             (check "POST /api/prompts accepts a prompt"
                    (and (search "HTTP/1.1 202" response)
                         (search "\"status\":\"queued\"" response)))
             (let ((prompt (next-prompt queue)))
               (check "The browser prompt is queued for the model loop"
                      (and (string= "from browser" (gethash "text" prompt))
                           (string= "some/model" (gethash "model" prompt))))
               (run-model-step session prompt
                               (lambda (request emit)
                                 (declare (ignore request emit))
                                 (openrouter-fail "OpenRouter HTTP 401."))
                               (constantly nil)))
             (check "The Markdown browser asset is available as JavaScript"
                    (let ((script (http-test-request port "/markdown-it.umd.min.js")))
                      (and (search "HTTP/1.1 200 OK" script)
                           (search "Content-Type: text/javascript; charset=utf-8" script))))
             (check "Session snapshot shows the prompt, model and provider error"
                    (let ((snapshot (http-test-request port "/api/session")))
                      (and (search "from browser" snapshot)
                           (search "some/model" snapshot)
                           (search "OpenRouter HTTP 401" snapshot))))
             (http-test-request port "/api/models")
             (dolist (settings '("\"subagent_model\":\"unknown\""
                                 "\"subagent_model\":\"worker\",\"subagent_reasoning\":\"high\""))
               (check "Invalid worker settings are rejected before queueing"
                      (search "HTTP/1.1 400"
                              (http-test-request port "/api/prompts" :method "POST"
                                                 :data (format nil "{\"text\":\"bad\",~A}" settings)
                                                 :content-type "application/json"))))
             (check "A worker can use a different catalog model and effort"
                    (and (search "HTTP/1.1 202"
                                 (http-test-request port "/api/prompts" :method "POST"
                                                    :data "{\"text\":\"split\",\"routing\":\"price\",\"subagent_model\":\"worker\",\"subagent_reasoning\":\"low\",\"subagent_routing\":\"throughput\"}"
                                                    :content-type "application/json"))
                         (let ((queued (next-prompt queue)))
                           (and (equal "worker" (gethash "subagent_model" queued))
                                (equal "low" (gethash "subagent_reasoning" queued))
                                (equal "some/model" (gethash "model" queued))
                                (equal "price" (gethash "routing" queued))
                                (equal "throughput" (gethash "subagent_routing" queued))))))
             (check "POST rejects an invalid OpenRouter routing option"
                    (search "HTTP/1.1 400"
                            (http-test-request port "/api/prompts" :method "POST"
                                               :data "{\"text\":\"bad\",\"routing\":\"fastest\"}"
                                               :content-type "application/json")))
             (check "GET /api/models/routing returns routing options for a valid OpenRouter model ID"
                    (let ((res (http-test-request port "/api/models/routing?model=deepseek%2Fdeepseek-v4")))
                      (and (search "HTTP/1.1 200 OK" res)
                           (search "Cheap:deepseek/deepseek-v4" res)
                           (search "FastHost" res))))
             (check "GET /api/models/routing rejects invalid model IDs"
                    (search "HTTP/1.1 400"
                            (http-test-request port "/api/models/routing?model=..%2Fetc%2Fpasswd")))
             (check "Model preferences persist per-model routing, reasoning and recent order to disk"
                    (let* ((post-res (http-test-request
                                      port "/api/model-prefs" :method "POST"
                                      :data "{\"models\":{\"openrouter/deepseek/v4\":{\"routing\":\"price\",\"reasoning\":\"max\"}},\"recent\":[\"openrouter/deepseek/v4\"]}"
                                      :content-type "application/json"))
                           (get-res (http-test-request port "/api/model-prefs")))
                      (and (search "HTTP/1.1 200 OK" post-res)
                           (search "HTTP/1.1 200 OK" get-res)
                           (search "\"routing\":\"price\"" get-res)
                           (search "\"reasoning\":\"max\"" get-res)
                           (search "openrouter/deepseek/v4" get-res)
                           (probe-file (merge-pathnames "model-prefs.json" dir)))))
             (check "POST rejects a text/plain request that mentions application/json"
                    (search "HTTP/1.1 415"
                            (http-test-request port "/api/prompts" :method "POST"
                                               :data "{\"text\":\"not queued\"}"
                                               :content-type "text/plain; x=application/json")))
             (check "POST rejects whitespace-only prompts"
                    (search "HTTP/1.1 400 Bad Request"
                            (http-test-request port "/api/prompts" :method "POST"
                                               :data "{\"text\":\"\\n\\t \"}"
                                               :content-type "application/json")))
             (check "POST rejects cross-origin browser requests"
                    (search "HTTP/1.1 403 Forbidden"
                            (http-test-request port "/api/prompts" :method "POST"
                                               :data "{\"text\":\"csrf\"}"
                                               :content-type "application/json"
                                               :origin "http://evil.example")))
             (check "POST accepts same-origin loopback browser requests"
                    (and (search "HTTP/1.1 202 Accepted"
                                 (http-test-request port "/api/prompts" :method "POST"
                                                    :data "{\"text\":\"same origin\"}"
                                                    :content-type "application/json"
                                                    :origin (format nil "http://127.0.0.1:~D" port)))
                         (equal "same origin" (gethash "text" (next-prompt queue)))))
             (check "The local UI rejects requests for a non-loopback host"
                    (search "HTTP/1.1 400"
                            (http-test-request port "/api/session" :host "example.test")))
             (run-web-stream-tests session queue port)
             (run-web-lifecycle-stream-test session port))
        (stop-http-server server)
        (close-session session)))))
