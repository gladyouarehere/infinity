(in-package :cl-user)

(defvar *agy-cli-command* '("agy" "acp" "--stdio" "--include-default-customizations=false"))
(defvar *agy-daemon* nil)
(defvar *agy-daemon-lock* (sb-thread:make-mutex :name "agy daemon"))
(defvar *agy-models-cache* nil)
(defvar *agy-variant-map* (make-hash-table :test 'equal))

(defparameter +agy-tool-guard+
  "Do not use Antigravity built-in tools, even for read-only work. Use only Infinity's tools as described in the system prompt.")

(defun agy-available-p ()
  (cli-command-available-p *agy-cli-command*))

(defun agy-default-model ()
  (or (let ((env (sb-ext:posix-getenv "INFINITY_AGY_MODEL")))
        (when (and (stringp env) (plusp (length env))) env))
      "gemini-4-neon"))

(defun agy-on-init (daemon)
  (rpc-call daemon "initialize"
            (jobj "protocolVersion" 1
                  "clientCapabilities" (jobj)
                  "clientInfo" (jobj "name" "infinity" "version" "0.1.0"))
            :timeout 20))

(defun agy-on-server-request (daemon id method params)
  (declare (ignore params))
  (if (equal method "session/request_permission")
      (rpc-reply daemon id :result (jobj "outcome" (jobj "outcome" "cancelled")))
      (rpc-reply daemon id
                 :error (jobj "code" -32000
                              "Antigravity built-in tools and permissions are disabled."))))

(defun agy-on-notification (daemon method params)
  (when (hash-table-p params)
    (let ((session-id (gethash "sessionId" params)))
      (when (stringp session-id)
        (rpc-dispatch-listener daemon session-id (cons method params))))))

(defun ensure-agy-daemon ()
  (let ((daemon
          (sb-thread:with-mutex (*agy-daemon-lock*)
            (or *agy-daemon*
                (setf *agy-daemon*
                      (register-cli-daemon
                       (make-cli-rpc-daemon
                        :name "Antigravity"
                        :command (lambda () *agy-cli-command*)
                        :on-init #'agy-on-init
                        :on-server-request #'agy-on-server-request
                        :on-notification #'agy-on-notification)))))))
    (ensure-rpc-daemon daemon)))

(defun reset-agy-daemon ()
  (let ((daemon (sb-thread:with-mutex (*agy-daemon-lock*)
                  (setf *agy-models-cache* nil)
                  (clrhash *agy-variant-map*)
                  *agy-daemon*)))
    (when daemon (stop-rpc-daemon daemon))))

(defun agy-close-session (daemon session-id)
  (let ((*worker-cancellation* nil))
    (ignore-errors
      (rpc-call daemon "session/close" (jobj "sessionId" session-id) :timeout 5))))

(defun agy-strip-effort-label (name)
  "Remove trailing effort parenthetical such as ' (High)' or ' (Extra High)' from NAME."
  (let ((open (position #\( name :from-end t)))
    (if (and open (> open 1)
             (char= #\Space (char name (1- open)))
             (char= #\) (char name (1- (length name)))))
        (let ((inner (string-downcase (subseq name (1+ open) (1- (length name))))))
          (if (member inner '("off" "none" "minimal" "low" "medium" "high" "xhigh"
                              "extra high" "max" "ultra")
                      :test #'string=)
              (subseq name 0 (1- open))
              name))
        name)))

(defun agy-split-effort-variant (model-id name)
  "If MODEL-ID ends with -<effort>, return (values base-id base-name effort)."
  (let ((dash (position #\- model-id :from-end t)))
    (when (and dash (plusp dash) (< (1+ dash) (length model-id)))
      (let ((suffix (string-downcase (subseq model-id (1+ dash)))))
        (when (find suffix +openrouter-efforts+ :test #'equal)
          (values (subseq model-id 0 dash)
                  (agy-strip-effort-label name)
                  suffix))))))

(defun agy-extract-models (session-result)
  "Parse Antigravity availableModels, collapsing multi-effort variants into one entry each
while preserving Antigravity's native newest-first catalog order."
  (let* ((models-obj (and (hash-table-p session-result) (gethash "models" session-result)))
         (available (and (hash-table-p models-obj) (gethash "availableModels" models-obj)))
         (order '())
         (groups (make-hash-table :test 'equal))
         (variant-map (make-hash-table :test 'equal)))
    (when (and (vectorp available) (not (stringp available)))
      (loop for item across available
            when (hash-table-p item) do
              (let* ((id (gethash "modelId" item))
                     (raw-name (gethash "name" item))
                     (name (if (and (stringp raw-name) (plusp (length raw-name))) raw-name id)))
                (when (and (stringp id) (plusp (length id)))
                  (multiple-value-bind (base-id base-name effort)
                      (agy-split-effort-variant id name)
                    (let* ((key (or base-id id))
                           (group (gethash key groups)))
                      (unless group
                        (setf group (list :base-id key
                                          :base-name (or base-name name)
                                          :items nil)
                              (gethash key groups) group)
                        (push key order))
                      (push (list :id id :name name :effort effort)
                            (getf group :items))))))))
    (let ((entries '()))
      (dolist (key (nreverse order))
        (let* ((group (gethash key groups))
               (items (nreverse (getf group :items)))
               (efforts-present (remove nil (mapcar (lambda (it) (getf it :effort)) items))))
          (if (and (>= (length items) 2) (= (length efforts-present) (length items)))
              (let* ((ordered-efforts
                       (coerce (remove-if-not (lambda (e) (member e efforts-present :test #'equal))
                                              (coerce +openrouter-efforts+ 'list))
                               'vector))
                     (pairs (mapcar (lambda (it) (cons (getf it :effort) (getf it :id))) items)))
                (setf (gethash key variant-map) pairs)
                (push (jobj "provider" "agy"
                            "id" key
                            "name" (getf group :base-name)
                            "efforts" ordered-efforts)
                      entries))
              (dolist (it items)
                (push (jobj "provider" "agy"
                            "id" (getf it :id)
                            "name" (getf it :name)
                            "efforts" #())
                      entries)))))
      (sb-thread:with-mutex (*agy-daemon-lock*)
        (when (plusp (hash-table-count variant-map))
          (clrhash *agy-variant-map*)
          (maphash (lambda (k v) (setf (gethash k *agy-variant-map*) v)) variant-map)))
      (coerce (nreverse entries) 'vector))))

(defun agy-resolve-model-id (model effort)
  "Map a collapsed base model ID + EFFORT to its concrete Antigravity modelId."
  (let ((pairs (sb-thread:with-mutex (*agy-daemon-lock*)
                 (gethash model *agy-variant-map*))))
    (if pairs
        (or (and (stringp effort) (cdr (assoc effort pairs :test #'equal)))
            (cdr (assoc "high" pairs :test #'equal))
            (cdr (assoc "medium" pairs :test #'equal))
            (cdr (first pairs)))
        model)))

(defun agy-models ()
  (let ((cached (sb-thread:with-mutex (*agy-daemon-lock*) *agy-models-cache*)))
    (when (and (vectorp cached) (plusp (length cached)))
      (return-from agy-models cached)))
  (let* ((daemon (ensure-agy-daemon))
         (result (rpc-call daemon "session/new"
                           (jobj "cwd" (ensure-cli-cwd) "mcpServers" #())
                           :timeout 25))
         (session-id (and (hash-table-p result) (gethash "sessionId" result))))
    (unwind-protect
         (let ((entries (agy-extract-models result)))
           (unless (plusp (length entries))
             (openrouter-fail "Antigravity returned no models. Run 'agy' to sign in."))
           (sb-thread:with-mutex (*agy-daemon-lock*)
             (setf *agy-models-cache* entries))
           entries)
      (when (stringp session-id)
        (agy-close-session daemon session-id)))))

(defun agy-transport (request emit)
  (let ((token *worker-cancellation*))
    (when (worker-cancelled-p token) (worker-cancelled-fail))
    (multiple-value-bind (system-prompt user-prompt)
        (format-cli-conversation (gethash "messages" request))
      (let* ((daemon (ensure-agy-daemon))
             (bridge (when *structured-tool-invoke* (start-cli-mcp)))
             (session-id nil))
        (unwind-protect
             (let* ((requested-model (gethash "model" request))
                    (reasoning (gethash "reasoning" request))
                    (effort (and (hash-table-p reasoning) (gethash "effort" reasoning)))
                    (append-text (if (plusp (length system-prompt))
                                     (format nil "~A~%~%~A" system-prompt +agy-tool-guard+)
                                     +agy-tool-guard+))
                    (mcp-servers
                      (if bridge
                          (let ((config (cli-mcp-config bridge)))
                            (vector (jobj "name" "infinity"
                                          "command" (gethash "command" config)
                                          "args" (gethash "args" config)
                                          "env" #())))
                          #()))
                    (new-params (jobj "cwd" (ensure-cli-cwd)
                                      "mcpServers" mcp-servers
                                      "_meta" (jobj "antigravity"
                                                    (jobj "systemPrompt"
                                                          (jobj "append" append-text)))))
                    (session-res (rpc-call daemon "session/new" new-params :timeout 30))
                    (models-obj (and (hash-table-p session-res) (gethash "models" session-res)))
                    (current-model (and (hash-table-p models-obj) (gethash "currentModelId" models-obj)))
                    (saw-text nil))
               (setf session-id (and (hash-table-p session-res) (gethash "sessionId" session-res)))
               (unless (and (stringp session-id) (plusp (length session-id)))
                 (openrouter-fail "Antigravity did not return a session ID."))
               (agy-extract-models session-res)
               (let ((target-model (agy-resolve-model-id requested-model effort)))
                 (when (and (stringp target-model) (plusp (length target-model))
                            (not (equal target-model current-model)))
                   (rpc-call daemon "session/set_model"
                             (jobj "sessionId" session-id "modelId" target-model)
                             :timeout 20)))
               (rpc-register-listener
                daemon session-id
                (lambda (event)
                  (let ((method (car event))
                        (params (cdr event)))
                    (when (and (equal method "session/update") (hash-table-p params))
                      (let* ((update (gethash "update" params))
                             (kind (and (hash-table-p update) (gethash "sessionUpdate" update)))
                             (content (and (hash-table-p update) (gethash "content" update)))
                             (ctype (and (hash-table-p content) (gethash "type" content)))
                             (text (and (hash-table-p content) (gethash "text" content))))
                        (when (and (equal kind "agent_message_chunk")
                                   (equal ctype "text")
                                   (stringp text)
                                   (plusp (length text))
                                   (not (worker-cancelled-p token)))
                          (setf saw-text t)
                          (funcall emit :text text)))))))
               (let* ((prompt-res
                        (call-with-cli-mcp-turn
                         bridge
                         (lambda ()
                           (rpc-call daemon "session/prompt"
                                     (jobj "sessionId" session-id
                                           "prompt" (vector (jobj "type" "text" "text" user-prompt)))
                                     :timeout 180
                                     :on-wait (when bridge (lambda () (pump-cli-mcp bridge)))
                                     :on-cancel (lambda ()
                                                  (rpc-notify daemon "session/cancel"
                                                              (jobj "sessionId" session-id)))))))
                      (stop-reason (and (hash-table-p prompt-res) (gethash "stopReason" prompt-res))))
                 (when (or (worker-cancelled-p token) (equal stop-reason "cancelled"))
                   (worker-cancelled-fail))
                 (unless saw-text
                   (openrouter-fail "Antigravity returned no reply text."))
                 (funcall emit :done nil)))
          (unwind-protect
               (when (and (stringp session-id) (plusp (length session-id)))
                 (rpc-unregister-listener daemon session-id)
                 (agy-close-session daemon session-id))
            (when bridge (stop-cli-mcp bridge))))))))
