;;; Benchmark agent driver supporting all configured providers plus separate
;;; Orchestrator and Subagent settings (provider, model, reasoning, routing).
(in-package :cl-user)
;; No ASDF: the agent's live image must match boot.lisp, where UIOP is absent.
(load (let ((override (sb-ext:posix-getenv "INFINITY_SOURCE_ROOT")))
        (cond ((and (stringp override) (plusp (length override)))
               (truename (merge-pathnames
                          "src/load.lisp"
                          (sb-ext:parse-native-namestring
                           (concatenate 'string (string-right-trim "/" override) "/")))))
              ((probe-file #P"src/load.lisp") (truename #P"src/load.lisp"))
              (t (merge-pathnames "../src/load.lisp" *load-truename*)))))

;; Source comparisons can load a snapshot from before these observability fields existed.
(defvar *trace-provider-tool-arguments* nil)
(defvar *provider-response-metadata* nil)
(defvar *observed-provider-first-progress-ms* nil)

(defun bench-read-json-file (path)
  (json-decode (benchmark-read-file-string path)))

(defun bench-nonempty-string (value)
  (and (stringp value) (plusp (length value)) value))

(defun bench-optional-field (table key &optional (default :null))
  (let ((val (and (hash-table-p table) (gethash key table))))
    (cond ((and (stringp val) (plusp (length val))) val)
          ((or (null val) (eq val :null) (equal val "")) default)
          (t val))))

(let* ((root (make-pathname :name nil :type nil :version nil :defaults *load-truename*))
       (dotenv (merge-pathnames "../.env" root))
       (prompt (benchmark-read-file-string #P".infinity/prompt"))
       (config (bench-read-json-file #P".infinity/agent-config.json"))
       (follow-up (bench-nonempty-string (gethash "follow_up" config)))
       (follow-up-gate (bench-nonempty-string (gethash "follow_up_gate" config)))
       (pid (sb-posix:getpid))
       (session (open-session #P".infinity/"))
       (log-lock (sb-thread:make-mutex :name "bench-events"))
       (budget-lock (sb-thread:make-mutex :name "bench-budget"))
       (raw-budget (gethash "token_budget" config))
       (budget-enabled (and (integerp raw-budget) (plusp raw-budget)))
       (remaining-tokens (if budget-enabled raw-budget 0))
       (raw-max-usd (gethash "max_usd" config))
       (usd-budget-enabled (and (numberp raw-max-usd) (plusp raw-max-usd)))
       (max-usd (if usd-budget-enabled (float raw-max-usd 1d0) 0d0))
       (spent-usd 0d0)
       (start (get-internal-real-time)))
  (with-open-file (trace #P".infinity/events" :direction :output :if-exists :supersede
                                              :external-format :utf-8)
    (setf *evaluation-observer*
          (lambda (event)
            (sb-thread:with-mutex (log-lock)
              (setf (gethash "at_ms" event) (elapsed-ms start)
                    (gethash "worker" event) (sb-thread:thread-name sb-thread:*current-thread*))
              (write-line (json-encode event) trace)
              (finish-output trace))))
    (setf *trace-provider-tool-arguments* (eq :true (gethash "trace_tool_arguments" config)))
    (unwind-protect
         (multiple-value-bind (default-provider default-model active-providers base-transport load-models)
             (configure-providers dotenv (session-id session))
           (declare (ignore active-providers load-models))
           (evaluation-event "ready" "pid" pid "ms" (elapsed-ms start))
           (let* ((provider (or (bench-nonempty-string (gethash "provider" config)) default-provider))
                  (model (or (bench-nonempty-string (gethash "model" config)) default-model))
                  (effort (bench-optional-field config "reasoning" :null))
                  (routing (bench-optional-field config "routing" :null))
                  (sub-provider (or (bench-nonempty-string (gethash "subagent_provider" config)) provider))
                  (sub-model (or (bench-nonempty-string (gethash "subagent_model" config)) model))
                  (sub-effort (if (nth-value 1 (gethash "subagent_reasoning" config))
                                  (bench-optional-field config "subagent_reasoning" :null)
                                  effort))
                  (sub-routing (if (nth-value 1 (gethash "subagent_routing" config))
                                   (bench-optional-field config "subagent_routing" :null)
                                   routing))
                  (*active-provider* provider))
             (labels ((call-transport (request emit)
                        (let ((target (or *request-provider* provider)))
                          (when (equal target "openrouter")
                            (setf (gethash "stream_options" request)
                                  (jobj "include_usage" :true))
                            (when usd-budget-enabled
                              (sb-thread:with-mutex (budget-lock)
                                (when (>= spent-usd max-usd)
                                  (error "Observed USD budget reached")))))
                          (multiple-value-prog1
                              (if (and budget-enabled (equal target "openrouter"))
                                  (sb-thread:with-mutex (budget-lock)
                                    (let* ((input (+ 512 (length (sb-ext:string-to-octets
                                                                  (json-encode request)
                                                                  :external-format :utf-8))))
                                           (output (min 8192 (- remaining-tokens input))))
                                      (unless (plusp output)
                                        (error "Issue token budget exhausted"))
                                      (setf (gethash "max_tokens" request) output)
                                      (let ((before remaining-tokens))
                                        (setf remaining-tokens 0)
                                        (multiple-value-prog1
                                            (funcall base-transport request emit)
                                          (let ((used (and (hash-table-p *provider-usage*)
                                                           (gethash "total_tokens" *provider-usage*))))
                                            (setf remaining-tokens
                                                  (if (and (integerp used) (<= 0 used before))
                                                      (- before used)
                                                      (max 0 (- before input)))))))))
                                  (funcall base-transport request emit))
                            (when (and usd-budget-enabled (equal target "openrouter")
                                       (hash-table-p *provider-usage*))
                              (let ((cost (gethash "cost" *provider-usage*)))
                                (when (numberp cost)
                                  (sb-thread:with-mutex (budget-lock)
                                    (incf spent-usd (float cost 1d0)))))))))
                      (observed-transport (request emit)
                        (let ((*observed-provider-start* (get-internal-real-time))
                              (*observed-provider-first-progress-ms* nil)
                              (*provider-response-metadata* (jobj))
                              (*provider-usage* :null)
                              (target (or *request-provider* provider))
                              (reply (make-string-output-stream))
                              (failure :null))
                          (unwind-protect
                               (handler-case
                                   (call-transport request
                                     (lambda (kind value)
                                       (when (and (null *observed-provider-first-progress-ms*)
                                                  (member kind '(:text :progress :tool-calls
                                                                 :reasoning :reasoning-details)))
                                         (setf *observed-provider-first-progress-ms*
                                               (elapsed-ms *observed-provider-start*)))
                                       (when (eq kind :text) (write-string value reply))
                                       (funcall emit kind value)))
                                 (error (e)
                                   (setf failure (princ-to-string e))
                                   (error e)))
                            (evaluation-event "model"
                                              "provider" target
                                              "model" (gethash "model" request)
                                              "reasoning" (gethash "reasoning" request :null)
                                              "session_id" (gethash "session_id" request :null)
                                              "provider_routing" (gethash "provider" request :null)
                                              "ms" (elapsed-ms *observed-provider-start*)
                                              "first_progress_ms" (or *observed-provider-first-progress-ms* :null)
                                              "provider_generation_id" (gethash "id" *provider-response-metadata* :null)
                                              "upstream_provider" (gethash "provider" *provider-response-metadata* :null)
                                              "reply" (get-output-stream-string reply)
                                              "usage" *provider-usage*
                                              "error" failure)))))
               (loop for turns on (if follow-up (list prompt follow-up) (list prompt))
                     do (let* ((event (accept-prompt session model (first turns) effort
                                                     sub-model sub-effort
                                                     provider sub-provider
                                                     routing sub-routing))
                               (result (run-model-step session event #'observed-transport (constantly nil))))
                          (evaluation-event "outcome" "event" result "ms" (elapsed-ms start) "pid" pid))
                        (when (and (rest turns) follow-up-gate)
                          (loop until (probe-file follow-up-gate) do (sleep 0.02))
                          (unless (eq :true (gethash "run" (bench-read-json-file follow-up-gate)))
                            (return)))))))
      (ignore-errors (shutdown-cli-transports))
      (close-session session)
      (setf *evaluation-observer* nil
            *trace-provider-tool-arguments* nil))))
