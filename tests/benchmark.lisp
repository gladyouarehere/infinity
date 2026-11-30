(in-package #:cl-user)

(defun wait-for-benchmark-idle (manager &optional (timeout-seconds 20))
  (let ((deadline (+ (get-internal-real-time)
                     (round (* timeout-seconds internal-time-units-per-second)))))
    (loop
      (let ((active (sb-thread:with-mutex ((benchmark-manager-lock manager))
                      (benchmark-manager-active-id manager))))
        (unless active (return t)))
      (when (>= (get-internal-real-time) deadline)
        (return nil))
      (sleep 0.05))))

(defun http-response-json (response)
  (let ((sep (search (coerce '(#\Return #\Newline #\Return #\Newline) 'string) response)))
    (json-decode (subseq response (if sep (+ sep 4) 0)))))

(defun run-benchmark-persistence-tests ()
  (with-temp-dir (dir)
    (let* ((bench-dir (merge-pathnames "benchmarks/" dir))
           (fake-runner
             (lambda (mgr run-id run-dir)
               (declare (ignore mgr run-id))
               (let* ((path (merge-pathnames "run.json" run-dir))
                      (data (benchmark-read-json-file path)))
                 (setf (gethash "status" data) "completed"
                       (gethash "finished_at" data) (benchmark-unix-time)
                       (gethash "duration_ms" data) 420
                       (gethash "summary" data) (jobj "passed" 5 "total" 5 "headline" "5/5 passed (100%)")
                       (gethash "items" data) (vector (jobj "id" "billing" "name" "billing" "status" "passed" "passed" :true)))
                 (benchmark-write-json-file path data))))
           (mgr1 (make-benchmark-manager bench-dir :runner fake-runner))
           (agents (jobj "orchestrator" (jobj "provider" "openrouter" "model" "orch/model"
                                              "reasoning" "high" "routing" "price")
                         "subagents" (jobj "provider" "claude" "model" "sonnet"
                                           "reasoning" "low" "routing" :null))))
      (multiple-value-bind (started err)
          (benchmark-start-run mgr1 "synthetic" (jobj "trials" 1) agents)
        (check "Benchmark start succeeds and returns a run ID"
               (and (null err) (hash-table-p started) (benchmark-valid-id-p (gethash "id" started))))
        (check "Fake benchmark finishes promptly" (wait-for-benchmark-idle mgr1 5))
        ;; Simulate cold restart with a fresh benchmark-manager on the same disk directory.
        (let* ((run-id (gethash "id" started))
               (mgr2 (make-benchmark-manager bench-dir))
               (runs (benchmark-list-runs mgr2))
               (loaded (benchmark-get-run mgr2 run-id)))
          (check "Saved benchmark run survives a cold manager restart"
                 (and (= 1 (length runs))
                      (equal run-id (gethash "id" (aref runs 0)))
                      (equal "completed" (gethash "status" (aref runs 0)))
                      (equal "5/5 passed (100%)" (gethash "headline" (gethash "summary" (aref runs 0))))))
          (check "Saved run preserves both Orchestrator and Subagent configurations on disk"
                 (let* ((ag (gethash "agents" loaded))
                        (orch (and ag (gethash "orchestrator" ag)))
                        (sub (and ag (gethash "subagents" ag))))
                   (and (equal "openrouter" (gethash "provider" orch))
                        (equal "orch/model" (gethash "model" orch))
                        (equal "high" (gethash "reasoning" orch))
                        (equal "price" (gethash "routing" orch))
                        (equal "claude" (gethash "provider" sub))
                        (equal "sonnet" (gethash "model" sub))
                        (equal "low" (gethash "reasoning" sub)))))))))
  ;; Verify stale "running" run on disk is reconciled to "interrupted" on restart.
  (with-temp-dir (dir)
    (let* ((bench-dir (merge-pathnames "benchmarks/" dir))
           (stale-id "20261128-000001-swe-bench-dead")
           (stale-file (merge-pathnames (format nil "~A/run.json" stale-id) bench-dir)))
      (benchmark-write-json-file
       stale-file
       (jobj "id" stale-id "suite" "swe-bench" "suite_name" "SWE-bench Verified"
             "uses_agents" :true "status" "running" "created_at" 1700000000
             "items" (vector (jobj "id" "django__django-1" "status" "patched" "passed" :false))))
      (let* ((mgr (make-benchmark-manager bench-dir))
             (loaded (benchmark-get-run mgr stale-id)))
        (check "A run left in running state across a restart is reconciled to interrupted with partial items intact"
               (and (equal "interrupted" (gethash "status" loaded))
                    (= 1 (length (gethash "items" loaded)))
                    (stringp (gethash "error" loaded)))))))
  ;; Regression check: relative paths (like #P".infinity/") must rename atomically without duplicating segments.
  (with-temp-dir (dir)
    (uiop:with-current-directory (dir)
      (let* ((rel-prefs #P".infinity/model-prefs.json")
             (rel-bench #P".infinity/benchmarks/rel-run/run.json"))
        (web-write-model-prefs rel-prefs (jobj "models" (jobj) "recent" #("openrouter/test")))
        (benchmark-write-json-file rel-bench (jobj "id" "rel-run" "status" "completed"))
        (check "Relative-path writes for model-prefs and benchmark runs rename cleanly"
               (and (probe-file rel-prefs)
                    (probe-file rel-bench)
                    (equal "completed" (gethash "status" (benchmark-read-json-file rel-bench)))))))))

(defun run-benchmark-web-api-tests ()
  (with-temp-dir (dir)
    (let* ((session (open-session dir))
           (queue (make-prompt-queue))
           (release-gate nil)
           (hold-next nil)
           (bench-mgr
             (make-benchmark-manager
              (web-default-benchmarks-dir session)
              :runner (lambda (mgr run-id run-dir)
                        (declare (ignore run-id))
                        (let* ((path (merge-pathnames "run.json" run-dir))
                               (data (benchmark-read-json-file path)))
                          (when hold-next
                            (loop until (or release-gate (benchmark-manager-stop-requested mgr))
                                  do (sleep 0.02)))
                          (if (benchmark-manager-stop-requested mgr)
                              (setf (gethash "status" data) "stopped"
                                    (gethash "finished_at" data) (benchmark-unix-time)
                                    (gethash "summary" data) (jobj "headline" "Stopped"))
                              (setf (gethash "status" data) "completed"
                                    (gethash "finished_at" data) (benchmark-unix-time)
                                    (gethash "duration_ms" data) 150
                                    (gethash "summary" data) (jobj "passed" 3 "total" 5 "headline" "3/5 passed (60%)")))
                          (benchmark-write-json-file path data)))))
           (server (start-web-viewer
                    session queue "some/model" :port 0
                    :benchmark-manager bench-mgr
                    :provider "openrouter"
                    :providers '("openrouter" "claude")
                    :load-models (lambda ()
                                   (vector (jobj "provider" "openrouter" "id" "some/model" "efforts" #("low" "high"))
                                           (jobj "provider" "claude" "id" "sonnet" "efforts" #("low" "medium"))))))
           (port (http-server-port server)))
      (unwind-protect
           (progn
             ;; Populate model catalog first.
             (http-test-request port "/api/models")
             (let* ((resp (http-test-request port "/api/benchmarks"))
                    (body (http-response-json resp))
                    (suites (gethash "suites" body)))
               (check "GET /api/benchmarks returns suites including swe-bench and synthetic"
                      (and (search "HTTP/1.1 200 OK" resp)
                           (vectorp suites)
                           (find "swe-bench" suites :test #'equal :key (lambda (s) (gethash "id" s)))
                           (find "synthetic" suites :test #'equal :key (lambda (s) (gethash "id" s)))
                           (eq :null (gethash "active_run_id" body)))))
             (check "POST /api/benchmarks/runs rejects cross-origin requests"
                    (search "HTTP/1.1 403"
                            (http-test-request port "/api/benchmarks/runs" :method "POST"
                                               :data "{\"suite\":\"file-tools\"}"
                                               :content-type "application/json"
                                               :origin "http://evil.example")))
             (check "POST /api/benchmarks/runs rejects non-JSON content type"
                    (search "HTTP/1.1 415"
                            (http-test-request port "/api/benchmarks/runs" :method "POST"
                                               :data "{\"suite\":\"file-tools\"}"
                                               :content-type "text/plain")))
             (check "POST /api/benchmarks/runs rejects unknown suite and invalid options"
                    (and (search "HTTP/1.1 400"
                                 (http-test-request port "/api/benchmarks/runs" :method "POST"
                                                    :data "{\"suite\":\"nonexistent\"}"
                                                    :content-type "application/json"))
                         (search "HTTP/1.1 400"
                                 (http-test-request port "/api/benchmarks/runs" :method "POST"
                                                    :data "{\"suite\":\"swe-bench\",\"options\":{\"limit\":99}}"
                                                    :content-type "application/json"))
                         (search "HTTP/1.1 400"
                                 (http-test-request port "/api/benchmarks/runs" :method "POST"
                                                    :data "{\"suite\":\"synthetic\",\"subagent_model\":\"unknown\"}"
                                                    :content-type "application/json"))
                         (search "HTTP/1.1 400"
                                 (http-test-request port "/api/benchmarks/runs" :method "POST"
                                                    :data "{\"suite\":\"synthetic\",\"subagent_provider\":\"claude\",\"subagent_model\":\"sonnet\",\"subagent_reasoning\":\"max\"}"
                                                    :content-type "application/json"))))
             ;; Start a benchmark with mixed Orchestrator & Subagent providers.
             (let* ((start-resp
                      (http-test-request
                       port "/api/benchmarks/runs" :method "POST"
                       :data "{\"suite\":\"swe-bench\",\"options\":{\"limit\":3,\"token_budget\":50000},\"provider\":\"openrouter\",\"model\":\"some/model\",\"reasoning\":\"high\",\"routing\":\"price\",\"subagent_provider\":\"claude\",\"subagent_model\":\"sonnet\",\"subagent_reasoning\":\"medium\"}"
                       :content-type "application/json"))
                    (created (http-response-json start-resp))
                    (run-id (gethash "id" created)))
               (check "POST /api/benchmarks/runs accepts mixed Orchestrator and Subagent config"
                      (and (search "HTTP/1.1 202" start-resp)
                           (benchmark-valid-id-p run-id)
                           (wait-for-benchmark-idle bench-mgr 5)))
               (let* ((get-resp (http-test-request port (format nil "/api/benchmarks/runs/~A" run-id)))
                      (detail (http-response-json get-resp))
                      (agents (gethash "agents" detail)))
                 (check "GET /api/benchmarks/runs/<id> returns persisted results and both agent roles"
                        (and (search "HTTP/1.1 200 OK" get-resp)
                             (equal "completed" (gethash "status" detail))
                             (equal "3/5 passed (60%)" (gethash "headline" (gethash "summary" detail)))
                             (equal "openrouter" (gethash "provider" (gethash "orchestrator" agents)))
                             (equal "claude" (gethash "provider" (gethash "subagents" agents)))
                             (equal "sonnet" (gethash "model" (gethash "subagents" agents)))
                             (equal "medium" (gethash "reasoning" (gethash "subagents" agents))))))
               ;; Path traversal & missing ID checks.
               (check "Invalid and unknown run IDs return 400 and 404"
                      (and (search "HTTP/1.1 400" (http-test-request port "/api/benchmarks/runs/bad.id"))
                           (search "HTTP/1.1 400" (http-test-request port "/api/benchmarks/runs/..%2Fetc"))
                           (search "HTTP/1.1 404" (http-test-request port "/api/benchmarks/runs/does-not-exist"))))
               ;; Delete finished run.
               (check "DELETE /api/benchmarks/runs/<id> deletes a finished run from disk"
                      (and (search "HTTP/1.1 200 OK"
                                   (http-test-request port (format nil "/api/benchmarks/runs/~A" run-id)
                                                      :method "DELETE"))
                           (search "HTTP/1.1 404"
                                   (http-test-request port (format nil "/api/benchmarks/runs/~A" run-id))))))
             ;; Test busy conflict (409) and stop endpoint.
             (setf hold-next t release-gate nil)
             (let* ((resp1 (http-test-request port "/api/benchmarks/runs" :method "POST"
                                              :data "{\"suite\":\"file-tools\"}"
                                              :content-type "application/json"))
                    (run1 (http-response-json resp1))
                    (run1-id (gethash "id" run1)))
               (check "Starting a second benchmark while one is active returns 409 Conflict"
                      (and (search "HTTP/1.1 202" resp1)
                           (search "HTTP/1.1 409"
                                   (http-test-request port "/api/benchmarks/runs" :method "POST"
                                                      :data "{\"suite\":\"editor-probe\"}"
                                                      :content-type "application/json"))))
               (check "Deleting an active benchmark returns 409 Conflict"
                      (search "HTTP/1.1 409"
                              (http-test-request port (format nil "/api/benchmarks/runs/~A" run1-id)
                                                 :method "DELETE")))
               (let ((stop-resp (http-test-request port (format nil "/api/benchmarks/runs/~A/stop" run1-id)
                                                   :method "POST")))
                 (setf release-gate t)
                 (check "POST /api/benchmarks/runs/<id>/stop stops the active run cleanly"
                        (and (search "HTTP/1.1 200 OK" stop-resp)
                             (wait-for-benchmark-idle bench-mgr 5)
                             (equal "stopped"
                                    (gethash "status" (benchmark-get-run bench-mgr run1-id))))))))
        (stop-benchmark-manager bench-mgr)
        (stop-http-server server)
        (close-session session)))))

(defun run-benchmark-e2e-runner-tests ()
  (with-temp-dir (dir)
    (let* ((bench-dir (merge-pathnames "benchmarks/" dir))
           (mgr (make-benchmark-manager bench-dir)))
      (unwind-protect
           (multiple-value-bind (started err)
               (benchmark-start-run mgr "file-tools" (jobj) :null)
             (check "Real file-tools benchmark starts via evaluation/bench_runner.py"
                    (and (null err) (hash-table-p started)))
             (check "Real file-tools benchmark completes within timeout"
                    (wait-for-benchmark-idle mgr 30))
             (let* ((run-id (gethash "id" started))
                    (fresh-mgr (make-benchmark-manager bench-dir))
                    (detail (benchmark-get-run fresh-mgr run-id))
                    (items (and detail (gethash "items" detail))))
               (check "Real file-tools benchmark persists parsed latency metrics to disk"
                      (and detail
                           (equal "completed" (gethash "status" detail))
                           (vectorp items)
                           (= 10 (length items))
                           (numberp (gethash "median_ms" (aref items 0)))
                           (numberp (gethash "p95_ms" (aref items 0)))
                           (probe-file (merge-pathnames "output.log"
                                                        (benchmark-run-dir fresh-mgr run-id)))))))
        (stop-benchmark-manager mgr)))))

(defun run-benchmark-tests ()
  (run-benchmark-persistence-tests)
  (run-benchmark-web-api-tests)
  (run-benchmark-e2e-runner-tests))
