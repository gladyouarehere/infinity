(in-package :cl-user)

(defvar *claude-cli-command* '("claude"))
(defvar *claude-worker-lock* (sb-thread:make-mutex :name "claude warm worker"))
(defvar *claude-foreground-worker* nil)
(defvar *claude-models-cache* nil)
(defvar *claude-local-bridge* nil)

(defparameter +claude-efforts+ #("low" "medium" "high" "xhigh" "max"))

(defstruct claude-worker
  process
  stderr-thread
  stderr-lines
  (stderr-lock (sb-thread:make-mutex :name "claude stderr"))
  model
  effort
  system-prompt
  sent-messages
  bridge
  (cost 0))  ; total_cost_usd reported so far; the CLI keeps a running total per process

(defun claude-usage (result worker rate-limit)
  "An OpenRouter-shaped usage object for one Claude CLI RESULT: this answer's tokens, the cost it
added and the latest subscription window state. On a subscription, cost is the API price equivalent."
  (let* ((usage (gethash "usage" result))
         (total (gethash "total_cost_usd" result))
         (cost (if (realp total)
                   (prog1 (max 0 (- total (claude-worker-cost worker)))
                     (setf (claude-worker-cost worker) total))
                   0)))
    (flet ((tokens (key)
             (let ((value (and (hash-table-p usage) (gethash key usage))))
               (if (realp value) value 0))))
      (jobj "prompt_tokens" (+ (tokens "input_tokens") (tokens "cache_read_input_tokens")
                               (tokens "cache_creation_input_tokens"))
            "prompt_tokens_details" (jobj "cached_tokens" (tokens "cache_read_input_tokens"))
            "completion_tokens" (tokens "output_tokens")
            "cost" cost
            "rate_limit" (or rate-limit :null)))))

(defun claude-available-p ()
  (cli-command-available-p *claude-cli-command*))

(defun claude-default-model ()
  (or (let ((env (sb-ext:posix-getenv "INFINITY_CLAUDE_MODEL")))
        (when (and (stringp env) (plusp (length env))) env))
      "sonnet"))

(defun claude-parse-init-models (models-vec)
  "Extract versioned model catalog entries from Claude stream-json initialize response."
  (let ((entries '())
        (seen (make-hash-table :test 'equal)))
    (when (and (vectorp models-vec) (not (stringp models-vec)))
      (loop for item across models-vec
            when (hash-table-p item) do
              (let* ((val (gethash "value" item))
                     (resolved (gethash "resolvedModel" item))
                     (display (gethash "displayName" item))
                     (desc (gethash "description" item))
                     (raw-efforts (gethash "supportedEffortLevels" item))
                     (thinking-off (eq (gethash "supportsThinkingOff" item) :true)))
                (when (and (stringp val) (plusp (length val))
                           (not (string= val "default"))
                           (not (gethash val seen)))
                  (setf (gethash val seen) t)
                  (let* ((effort-list '())
                         (efforts
                           (progn
                             (when thinking-off (push "none" effort-list))
                             (when (and (vectorp raw-efforts) (not (stringp raw-efforts)))
                               (loop for e across raw-efforts
                                     when (and (stringp e) (find e +openrouter-efforts+ :test #'equal))
                                       do (pushnew e effort-list :test #'equal)))
                             (coerce (remove-if-not (lambda (e) (member e effort-list :test #'equal))
                                                    (coerce +openrouter-efforts+ 'list))
                                     'vector)))
                         (entry (jobj "provider" "claude"
                                      "id" val
                                      "name" (if (and (stringp display) (plusp (length display))) display val)
                                      "efforts" efforts)))
                    (when (and (stringp resolved) (plusp (length resolved)))
                      (setf (gethash "resolved_model" entry) resolved))
                    (when (and (stringp desc) (plusp (length desc)))
                      (setf (gethash "description" entry) desc))
                    (push entry entries))))))
    (coerce (nreverse entries) 'vector)))

(defun claude-probe-models ()
  "Discover live versioned models from Claude CLI via stream-json control_request initialize."
  (let* ((parts (cli-command-parts *claude-cli-command*))
         (exe (and (consp parts) (find-in-path (first parts)))))
    (when exe
      (let* ((args (append (rest parts)
                           '("-p" "--tools" "" "--safe-mode" "--strict-mcp-config"
                             "--disable-slash-commands" "--no-session-persistence"
                             "--system-prompt-snapshot" "off"
                             "--input-format" "stream-json" "--output-format" "stream-json"
                             "--verbose")))
             (process (sb-ext:run-program
                       exe args
                       :search nil :wait nil
                       :directory (cli-cwd-pathname)
                       :input :stream :output :stream :error :stream
                       :external-format :utf-8
                       :environment (provider-child-environment))))
        (unwind-protect
             (let ((in (sb-ext:process-input process))
                   (out (sb-ext:process-output process)))
               (write-string (json-encode (jobj "type" "control_request"
                                                "request_id" "init-models"
                                                "request" (jobj "subtype" "initialize")))
                             in)
               (write-char #\Newline in)
               (finish-output in)
               (loop repeat 20
                     for raw = (ignore-errors (read-line out nil))
                     while raw
                     for line = (string-right-trim '(#\Return) raw)
                     for obj = (and (plusp (length line)) (ignore-errors (json-decode line)))
                     when (and (hash-table-p obj) (equal "control_response" (gethash "type" obj))) do
                       (let* ((outer (gethash "response" obj))
                              (inner (and (hash-table-p outer) (gethash "response" outer)))
                              (models (and (hash-table-p inner) (gethash "models" inner))))
                         (return (claude-parse-init-models models)))))
          (rpc-cleanup-process process nil nil))))))

(defun claude-fallback-models ()
  (let* ((custom (let ((env (sb-ext:posix-getenv "INFINITY_CLAUDE_MODEL")))
                   (when (and (stringp env) (plusp (length env))
                              (not (member env '("sonnet" "opus" "haiku") :test #'equal)))
                     env)))
         (base (list (jobj "provider" "claude" "id" "opus" "name" "Opus"
                           "efforts" +claude-efforts+)
                     (jobj "provider" "claude" "id" "sonnet" "name" "Sonnet"
                           "efforts" +claude-efforts+)
                     (jobj "provider" "claude" "id" "haiku" "name" "Haiku"
                           "efforts" #()))))
    (when custom
      (push (jobj "provider" "claude" "id" custom "name" custom "efforts" +claude-efforts+) base))
    (coerce base 'vector)))

(defun claude-models ()
  (let ((cached (sb-thread:with-mutex (*claude-worker-lock*) *claude-models-cache*)))
    (when (and (vectorp cached) (plusp (length cached)))
      (return-from claude-models cached)))
  (let* ((probed (ignore-errors (claude-probe-models)))
         (entries (if (and (vectorp probed) (plusp (length probed)))
                      probed
                      (claude-fallback-models))))
    (sb-thread:with-mutex (*claude-worker-lock*)
      (setf *claude-models-cache* entries))
    entries))

(defun claude-worker-stderr-summary (worker)
  (sb-thread:with-mutex ((claude-worker-stderr-lock worker))
    (let ((lines (reverse (claude-worker-stderr-lines worker))))
      (when lines
        (format nil "~{~A~^ | ~}" (last lines (min 3 (length lines))))))))

(defun claude-close-worker (worker)
  (when worker
    (let ((process (claude-worker-process worker))
          (stderr (claude-worker-stderr-thread worker)))
      (setf (claude-worker-process worker) nil
            (claude-worker-stderr-thread worker) nil)
      (rpc-cleanup-process process nil stderr))))

(defun shutdown-claude-worker ()
  (let ((worker (sb-thread:with-mutex (*claude-worker-lock*)
                  (setf *claude-models-cache* nil)
                  (prog1 *claude-foreground-worker*
                    (setf *claude-foreground-worker* nil)))))
    (claude-close-worker worker)))

(register-cli-shutdown-hook #'shutdown-claude-worker)

(defun claude-spawn-worker (model effort system-prompt &optional bridge)
  (let* ((parts (cli-command-parts *claude-cli-command*))
         (exe (and (consp parts) (find-in-path (first parts))))
         ;; safe-mode blocks every explicitly configured MCP server, so the
         ;; tool-enabled worker isolates settings instead and allows only ours.
         (mcp-config (and bridge (json-encode
                                  (jobj "mcpServers" (jobj "infinity" (cli-mcp-config bridge)))))))
    (unless exe
      (openrouter-fail "Claude CLI executable (~A) not found on PATH." (first parts)))
    (let* ((args (append (rest parts)
                         (list "-p"
                               "--tools" ""
                               "--strict-mcp-config"
                               "--disable-slash-commands"
                               "--no-session-persistence"
                               "--system-prompt-snapshot" "off"
                               "--input-format" "stream-json"
                               "--output-format" "stream-json"
                               "--include-partial-messages"
                               "--verbose"
                               "--model" model)
                         (if bridge
                             (list "--setting-sources" ""
                                   "--mcp-config" mcp-config
                                   "--permission-mode" "dontAsk"
                                   "--allowedTools" "mcp__infinity__*")
                             (list "--safe-mode"))
                         (when (and (stringp effort) (plusp (length effort))
                                    (not (string= effort "none")))
                           (list "--effort" effort))
                         (list "--system-prompt" system-prompt)))
           (process (sb-ext:run-program
                     exe args
                     :search nil :wait nil
                     :directory (cli-cwd-pathname)
                     :input :stream :output :stream :error :stream
                     :external-format :utf-8
                     :environment (provider-child-environment)))
           (worker (make-claude-worker :process process
                                       :model model
                                       :effort effort
                                       :system-prompt system-prompt
                                       :sent-messages nil
                                       :bridge bridge)))
      (setf (claude-worker-stderr-thread worker)
            (sb-thread:make-thread
             (lambda ()
               (let ((err (sb-ext:process-error process)))
                 (loop for line = (ignore-errors (read-line err nil))
                       while line do
                         (let ((trimmed (string-trim '(#\Space #\Tab #\Return #\Newline) line)))
                           (when (plusp (length trimmed))
                             (sb-thread:with-mutex ((claude-worker-stderr-lock worker))
                               (push trimmed (claude-worker-stderr-lines worker))
                               (when (> (length (claude-worker-stderr-lines worker)) 20)
                                 (setf (claude-worker-stderr-lines worker)
                                       (subseq (claude-worker-stderr-lines worker) 0 20)))))))))
             :name "claude stderr"))
      worker)))

(defun claude-extract-turns (messages)
  "Return (values system-prompt turns-list) where TURNS-LIST is ((role . content) ...)."
  (let (systems turns)
    (map nil (lambda (message)
               (let ((role (gethash "role" message))
                     (content (gethash "content" message)))
                 (check-type content string)
                 (cond ((equal role "system") (push content systems))
                       ((member role '("user" "assistant") :test #'equal)
                        (push (cons role content) turns))
                       (t (error "Unsupported CLI conversation role.")))))
         messages)
    (setf turns (nreverse turns))
    (unless (and turns (equal "user" (car (first (last turns)))))
      (error "CLI conversation must end with a user message."))
    (values (format nil "~{~A~^~%~%~}" (nreverse systems)) turns)))

(defun claude-prefix-match-p (prefix full)
  (and (<= (length prefix) (length full))
       (every (lambda (a b)
                (and (equal (car a) (car b))
                     (equal (cdr a) (cdr b))))
              prefix full)))

(defun claude-assistant-content-text (message)
  (let ((content (and (hash-table-p message) (gethash "content" message))))
    (when (and (vectorp content) (not (stringp content)))
      (with-output-to-string (out)
        (loop for block across content
              when (and (hash-table-p block)
                        (equal "text" (gethash "type" block))
                        (stringp (gethash "text" block)))
                do (write-string (gethash "text" block) out))))))

(defun claude-read-output (out bridge token)
  ;; Pump pending MCP calls on this owner thread while Claude waits for their reply.
  (loop
    (when (worker-cancelled-p token) (worker-cancelled-fail))
    (pump-cli-mcp bridge)
    (when (or (listen out)
              (sb-sys:wait-until-fd-usable (sb-sys:fd-stream-fd out) :input 0.05))
      (return (read-line out nil :eof)))))

(defun claude-run-turn (worker prompt-text emit token)
  (let* ((process (claude-worker-process worker))
         (in (sb-ext:process-input process))
         (out (sb-ext:process-output process))
         (saw-delta nil)
         (saw-text nil)
         (reply (make-string-output-stream))
         (rate-limit nil))
    (when (worker-cancelled-p token) (worker-cancelled-fail))
    (let ((payload (jobj "type" "user"
                         "message" (jobj "role" "user"
                                         "content" (vector (jobj "type" "text" "text" prompt-text))))))
      (handler-case
          (progn
            (write-string (json-encode payload) in)
            (write-char #\Newline in)
            (finish-output in))
        (error ()
          (when (worker-cancelled-p token) (worker-cancelled-fail))
          (openrouter-fail "Could not send prompt to Claude CLI."))))
    (loop for raw = (handler-case (claude-read-output out *claude-local-bridge* token)
                      (stream-error ()
                        (when (worker-cancelled-p token) (worker-cancelled-fail))
                        :eof))
          until (eq raw :eof)
          for line = (string-right-trim '(#\Return) raw)
          when (plusp (length line)) do
            (when (worker-cancelled-p token) (worker-cancelled-fail))
            (let ((obj (ignore-errors (json-decode line))))
              (when (hash-table-p obj)
                (let ((type (gethash "type" obj)))
                  (cond
                    ((equal type "stream_event")
                     (let* ((ev (gethash "event" obj))
                            (ev-type (and (hash-table-p ev) (gethash "type" ev)))
                            (delta (and (hash-table-p ev) (gethash "delta" ev)))
                            (delta-type (and (hash-table-p delta) (gethash "type" delta)))
                            (text (and (hash-table-p delta) (gethash "text" delta))))
                       (when (and (equal ev-type "content_block_delta")
                                  (equal delta-type "text_delta")
                                  (stringp text)
                                  (plusp (length text)))
                         (setf saw-delta t saw-text t)
                         (write-string text reply)
                         (unless (worker-cancelled-p token)
                           (funcall emit :text text)))))
                    ((equal type "rate_limit_event")
                     (setf rate-limit (gethash "rate_limit_info" obj)))
                    ((equal type "assistant")
                     (unless saw-delta
                       (let ((text (claude-assistant-content-text (gethash "message" obj))))
                         (when (and (stringp text) (plusp (length text)))
                           (setf saw-text t)
                           (write-string text reply)
                           (unless (worker-cancelled-p token)
                             (funcall emit :text text))))))
                    ((equal type "result")
                     ;; Before any error check: a refused answer still reports its window state.
                     (funcall emit :usage (jobj "usage" (claude-usage obj worker rate-limit)
                                                "id" (gethash "session_id" obj :null)
                                                "provider" "claude"))
                     (let ((is-err (eq (gethash "is_error" obj) :true))
                           (subtype (gethash "subtype" obj)))
                       (when (or is-err
                                 (and (stringp subtype)
                                      (>= (length subtype) 5)
                                      (string= "error" subtype :end2 5)))
                         (let ((detail (or (let ((r (gethash "result" obj)))
                                             (when (and (stringp r) (plusp (length r))) r))
                                           (claude-worker-stderr-summary worker)
                                           "Claude CLI returned an error. Run 'claude auth login' to check authentication.")))
                           (openrouter-fail "Claude: ~A" detail)))
                       (when (worker-cancelled-p token) (worker-cancelled-fail))
                       (unless saw-text
                         (let ((fallback (gethash "result" obj)))
                           (when (and (stringp fallback) (plusp (length fallback)))
                             (setf saw-text t)
                             (write-string fallback reply)
                             (funcall emit :text fallback))))
                       (unless saw-text
                         (openrouter-fail "Claude returned no reply text."))
                       (funcall emit :done nil)
                       (return-from claude-run-turn (get-output-stream-string reply)))))))))
    (when (worker-cancelled-p token) (worker-cancelled-fail))
    (let ((summary (claude-worker-stderr-summary worker)))
      (openrouter-fail "~A"
                       (if summary
                           (format nil "Claude CLI stream ended unexpectedly (~A)." summary)
                           "Claude CLI stream ended without a result.")))))

(defun claude-transport-with-bridge (request emit bridge)
  (let ((token *worker-cancellation*))
    (when (worker-cancelled-p token) (worker-cancelled-fail))
    (let* ((messages (gethash "messages" request))
           (model (gethash "model" request))
           (reasoning (gethash "reasoning" request))
           (effort (let ((e (and (hash-table-p reasoning) (gethash "effort" reasoning))))
                     (when (and (stringp e) (plusp (length e)) (not (string= e "none"))) e)))
           (*claude-local-bridge* bridge))
      (multiple-value-bind (system-prompt turns) (claude-extract-turns messages)
        (if *cli-subagent-p*
            ;; Subagent: isolated Claude child registered for instant cancellation.
            (multiple-value-bind (sys full-prompt) (format-cli-conversation messages)
              (let ((worker (claude-spawn-worker model effort sys bridge)))
                (unwind-protect
                     (progn
                       (register-worker-process (claude-worker-process worker))
                       (when (worker-cancelled-p token) (worker-cancelled-fail))
                       (call-with-cli-mcp-turn bridge
                                               (lambda () (claude-run-turn worker full-prompt emit token))))
                  (when (claude-worker-process worker)
                    (unregister-worker-process (claude-worker-process worker)))
                  (claude-close-worker worker))))
            ;; Foreground: reuse warm Claude worker when model/effort/system/prefix match,
            ;; while still registering the live process on TOKEN so Stop cancels immediately.
            (if bridge
                ;; The bridge socket lives for one transport call, so tool-enabled
                ;; turns use a fresh child and keep the warm text worker untouched.
                (let ((worker (claude-spawn-worker model effort system-prompt bridge)))
                  (unwind-protect
                       (progn
                         (register-worker-process (claude-worker-process worker))
                         (when (worker-cancelled-p token) (worker-cancelled-fail))
                         (call-with-cli-mcp-turn
                          bridge
                          (lambda ()
                            (claude-run-turn worker
                                             (nth-value 1 (format-cli-conversation messages))
                                             emit token))))
                    (when (claude-worker-process worker)
                      (unregister-worker-process (claude-worker-process worker)))
                    (claude-close-worker worker)))
                (sb-thread:with-mutex (*claude-worker-lock*)
              (let* ((existing *claude-foreground-worker*)
                     (reusable
                       (and existing
                            (claude-worker-process existing)
                            (sb-ext:process-alive-p (claude-worker-process existing))
                            (equal (claude-worker-model existing) model)
                            (equal (claude-worker-effort existing) effort)
                            (equal (claude-worker-system-prompt existing) system-prompt)
                            (eq (not (null (claude-worker-bridge existing))) (not (null bridge)))
                            (let ((sent (claude-worker-sent-messages existing)))
                              (and (plusp (length sent))
                                   (= (length turns) (1+ (length sent)))
                                   (claude-prefix-match-p sent turns))))))
                (unless reusable
                  (when existing
                    (setf *claude-foreground-worker* nil)
                    (claude-close-worker existing)))
                (let* ((worker (if reusable
                                   existing
                                   (setf *claude-foreground-worker*
                                         (claude-spawn-worker model effort system-prompt bridge))))
                       (prompt-to-send (if reusable
                                           (cdr (first (last turns)))
                                           (nth-value 1 (format-cli-conversation messages)))))
                  (handler-case
                      (unwind-protect
                           (progn
                             (when token
                               (register-worker-process (claude-worker-process worker))
                               (when (worker-cancelled-p token) (worker-cancelled-fail)))
                             (let ((reply-text (call-with-cli-mcp-turn
                                                bridge
                                                (lambda () (claude-run-turn worker prompt-to-send emit token)))))
                               (setf (claude-worker-sent-messages worker)
                                     (append turns (list (cons "assistant" reply-text))))))
                        (when (and token (claude-worker-process worker))
                          (unregister-worker-process (claude-worker-process worker))))
                    (error (condition)
                      (setf *claude-foreground-worker* nil)
                      (claude-close-worker worker)
                      (error condition))))))))))))

(defun claude-transport (request emit)
  ;; MCP registration and the reply loop share the worker's stdin/stdout stream.
  (let ((bridge (when *structured-tool-invoke* (start-cli-mcp))))
    (unwind-protect
         (claude-transport-with-bridge request emit bridge)
      (when bridge (stop-cli-mcp bridge)))))
