(in-package :cl-user)

(defvar *codex-cli-command* '("codex" "app-server" "--stdio"))
(defvar *codex-daemon* nil)
(defvar *codex-daemon-lock* (sb-thread:make-mutex :name "codex daemon"))

(defparameter +codex-base-instructions+
  "You are a backend for Infinity. Answer directly in text or follow the developer instructions. Never call built-in shell, file, patch, or web tools. The read-only sandbox restricts vendor tools, not Infinity's scoped tools. When a native infinity_* tool is available, use it instead of writing a textual tool call. Keep the standalone [[delegate]] protocol and the text protocol for commands with no native tool.")

(defun codex-available-p ()
  (cli-command-available-p *codex-cli-command*))

(defun codex-default-model ()
  (or (let ((env (sb-ext:posix-getenv "INFINITY_CODEX_MODEL")))
        (when (and (stringp env) (plusp (length env))) env))
      "gpt-6.2-sol"))

(defun codex-on-init (daemon)
  (rpc-call daemon "initialize"
            (jobj "clientInfo" (jobj "name" "infinity" "version" "0.1.0")
                  "capabilities" (jobj "experimentalApi" :true))
            :timeout 20)
  (rpc-notify daemon "initialized" (jobj)))

(defun codex-reply-tool-call (daemon id result error-p)
  (rpc-reply daemon id
             :result (jobj "success" (if error-p :false :true)
                           "contentItems" (vector (jobj "type" "inputText"
                                                        "text" (json-encode result))))))

(defun codex-reject-tool-call (daemon id message)
  (codex-reply-tool-call daemon id (jobj "error" message) t))

(defun codex-on-server-request (daemon id method params)
  (cond
    ((equal method "item/tool/call")
     (let ((thread-id (and (hash-table-p params) (gethash "threadId" params))))
       (unless (and (stringp thread-id)
                    (rpc-dispatch-listener daemon thread-id (list :tool-call id params)))
         (codex-reject-tool-call daemon id "No active Infinity tool turn."))))
    (t
     (rpc-reply daemon id
                :error (jobj "code" -32000
                             "message" "Vendor tools and approvals are disabled in Infinity.")))))

(defun codex-handle-tool-call (daemon id params turn-id rpc-ids call-ids specs token)
  (unless (gethash id rpc-ids)
    (setf (gethash id rpc-ids) t)
    (let ((call-id (gethash "callId" params))
          (namespace (gethash "namespace" params))
          (name (gethash "tool" params))
          (args (gethash "arguments" params)))
      (cond
        ((or (not turn-id) (not (equal turn-id (gethash "turnId" params)))
             (worker-cancelled-p token))
         (codex-reject-tool-call daemon id "No matching active Infinity tool turn."))
        ((not (and (stringp call-id) (plusp (length call-id))))
         (codex-reject-tool-call daemon id "Missing Infinity tool call ID."))
        ((gethash call-id call-ids)
         (codex-reject-tool-call daemon id "Duplicate Infinity tool call."))
        (t
         (setf (gethash call-id call-ids) t)
         (if (and (member namespace '(nil :null))
                  specs (find name specs :test #'equal :key (lambda (spec) (gethash "name" spec)))
                  (hash-table-p args))
             (handler-bind ((worker-cancelled-error
                              (lambda (condition)
                                (declare (ignore condition))
                                (ignore-errors
                                  (codex-reject-tool-call daemon id "Infinity tool turn cancelled.")))))
               (multiple-value-bind (result error-p) (funcall *structured-tool-invoke* name args)
                 (codex-reply-tool-call daemon id result error-p)))
             (codex-reject-tool-call daemon id "Unknown Infinity tool or invalid arguments.")))))))

(defun codex-on-notification (daemon method params)
  (when (hash-table-p params)
    (let ((thread-id (or (gethash "threadId" params)
                         (let ((turn (gethash "turn" params)))
                           (and (hash-table-p turn) (gethash "threadId" turn))))))
      (when (stringp thread-id)
        (rpc-dispatch-listener daemon thread-id (cons method params))))))

(defun ensure-codex-daemon ()
  (let ((daemon
          (sb-thread:with-mutex (*codex-daemon-lock*)
            (or *codex-daemon*
                (setf *codex-daemon*
                      (register-cli-daemon
                       (make-cli-rpc-daemon
                        :name "Codex"
                        :command (lambda () *codex-cli-command*)
                        :on-init #'codex-on-init
                        :on-server-request #'codex-on-server-request
                        :on-notification #'codex-on-notification)))))))
    (ensure-rpc-daemon daemon)))

(defun reset-codex-daemon ()
  (let ((daemon (sb-thread:with-mutex (*codex-daemon-lock*) *codex-daemon*)))
    (when daemon (stop-rpc-daemon daemon))))

(defun codex-parse-efforts (raw)
  (let ((efforts '()))
    (when (and (vectorp raw) (not (stringp raw)))
      (loop for item across raw do
        (let ((val (cond ((stringp item) item)
                         ((hash-table-p item) (gethash "reasoningEffort" item)))))
          (when (and (stringp val) (find val +openrouter-efforts+ :test #'equal))
            (pushnew val efforts :test #'equal)))))
    (coerce (remove-if-not (lambda (e) (member e efforts :test #'equal))
                           (coerce +openrouter-efforts+ 'list))
            'vector)))

(defun codex-models ()
  (let* ((daemon (ensure-codex-daemon))
         (result (rpc-call daemon "model/list" (jobj) :timeout 20))
         (data (and (hash-table-p result) (gethash "data" result)))
         (entries '()))
    (unless (and (vectorp data) (not (stringp data)))
      (openrouter-fail "Codex returned an empty model catalog. Run 'codex login' to sign in."))
    (loop for item across data
          when (and (hash-table-p item) (not (eq (gethash "hidden" item) :true))) do
            (let ((id (gethash "id" item))
                  (name (gethash "displayName" item)))
              (when (and (stringp id) (plusp (length id)))
                (push (jobj "provider" "codex"
                            "id" id
                            "name" (if (and (stringp name) (plusp (length name))) name id)
                            "efforts" (codex-parse-efforts (gethash "supportedReasoningEfforts" item)))
                      entries))))
    (unless entries
      (openrouter-fail "Codex returned no visible models. Run 'codex login' to sign in."))
    (coerce (nreverse entries) 'vector)))

(defun codex-error-summary (err)
  (cond
    ((hash-table-p err)
     (or (let ((m (gethash "message" err)))
           (when (and (stringp m) (plusp (length m))) m))
         "Codex turn failed."))
    ((and (stringp err) (plusp (length err))) err)
    (t "Codex turn failed.")))

(defun codex-transport (request emit)
  (let ((token *worker-cancellation*))
    (when (worker-cancelled-p token) (worker-cancelled-fail))
    (multiple-value-bind (system-prompt user-prompt)
        (format-cli-conversation (gethash "messages" request))
      (let* ((daemon (ensure-codex-daemon))
             (model (gethash "model" request))
             (reasoning (gethash "reasoning" request))
             (effort (and (hash-table-p reasoning) (gethash "effort" reasoning)))
             (specs (when *structured-tool-invoke* (structured-tool-specs)))
             (thread-params (jobj "cwd" (ensure-cli-cwd)
                                  "ephemeral" :true
                                  "sandbox" "read-only"
                                  "approvalPolicy" "never"
                                  "model" model
                                  "baseInstructions" +codex-base-instructions+
                                  "developerInstructions" system-prompt))
             (thread-result (progn
                              (when specs
                                (setf (gethash "dynamicTools" thread-params) specs))
                              (rpc-call daemon "thread/start" thread-params :timeout 30)))
             (thread-obj (and (hash-table-p thread-result) (gethash "thread" thread-result)))
             (thread-id (and (hash-table-p thread-obj) (gethash "id" thread-obj))))
        (unless (and (stringp thread-id) (plusp (length thread-id)))
          (openrouter-fail "Codex did not return a thread ID."))
        (let ((lock (sb-thread:make-mutex :name "codex turn"))
              (ready (sb-thread:make-waitqueue :name "codex turn"))
              (events nil)
              (active t)
              (rpc-ids (make-hash-table :test 'equal))
              (call-ids (make-hash-table :test 'equal))
              (turn-id nil)
              (saw-text nil)
              (last-error nil))
          (rpc-register-listener
           daemon thread-id
           (lambda (event)
             (sb-thread:with-mutex (lock)
               (when active
                 (setf events (nconc events (list event)))
                 (sb-thread:condition-notify ready)
                 t))))
          (unwind-protect
               (progn
                 (let ((turn-params (jobj "threadId" thread-id
                                          "model" model
                                          "input" (vector (jobj "type" "text" "text" user-prompt)))))
                   (when (and (stringp effort) (plusp (length effort)) (not (string= effort "none")))
                     (setf (gethash "effort" turn-params) effort))
                   (let* ((turn-res (rpc-call daemon "turn/start" turn-params :timeout 30))
                          (turn-obj (and (hash-table-p turn-res) (gethash "turn" turn-res))))
                     (setf turn-id (and (hash-table-p turn-obj) (gethash "id" turn-obj)))))
                 (unless (and (stringp turn-id) (plusp (length turn-id)))
                   (openrouter-fail "Codex did not return a turn ID."))
                 (loop
                   (when (worker-cancelled-p token)
                     (worker-cancelled-fail))
                   (let ((event
                           (sb-thread:with-mutex (lock)
                             (or (pop events)
                                 (when (sb-thread:condition-wait ready lock :timeout 0.05)
                                   (pop events))))))
                     (when event
                       (let ((method (car event))
                             (params (cdr event)))
                         (cond
                           ((eq method :eof)
                            (openrouter-fail "~A" (or params "Codex CLI daemon exited unexpectedly.")))
                           ((eq method :tool-call)
                            (codex-handle-tool-call daemon (first params) (second params)
                                                    turn-id rpc-ids call-ids specs token))
                           ((equal method "item/agentMessage/delta")
                            (let ((delta (and (hash-table-p params) (gethash "delta" params))))
                              (when (and (stringp delta) (plusp (length delta)))
                                (setf saw-text t)
                                (unless (worker-cancelled-p token)
                                  (funcall emit :text delta)))))
                           ((equal method "error")
                            (when (and (hash-table-p params)
                                       (not (eq (gethash "willRetry" params) :true)))
                              (setf last-error (codex-error-summary (gethash "error" params)))))
                           ((and (equal method "turn/completed")
                                 (let ((turn (gethash "turn" params)))
                                   (and (hash-table-p turn)
                                        (equal turn-id (gethash "id" turn turn-id)))))
                            (let* ((turn (and (hash-table-p params) (gethash "turn" params)))
                                   (status (and (hash-table-p turn) (gethash "status" turn))))
                              (cond
                                ((equal status "completed")
                                 (when (worker-cancelled-p token) (worker-cancelled-fail))
                                 (unless saw-text
                                   (openrouter-fail "~A" (or last-error "Codex returned no reply text.")))
                                 (funcall emit :done nil)
                                 (return))
                                ((equal status "interrupted")
                                 (if (worker-cancelled-p token)
                                     (worker-cancelled-fail)
                                     (openrouter-fail "Codex turn was interrupted.")))
                                (t
                                 (openrouter-fail "~A"
                                                  (codex-error-summary
                                                   (or (and (hash-table-p turn) (gethash "error" turn))
                                                       last-error)))))))))))))
            (let ((pending (sb-thread:with-mutex (lock)
                             (setf active nil)
                             (shiftf events nil))))
              (rpc-unregister-listener daemon thread-id)
              (when (and turn-id (worker-cancelled-p token))
                (ignore-errors
                  (rpc-send daemon
                            (jobj "jsonrpc" "2.0"
                                  "id" (sb-thread:with-mutex ((cli-rpc-daemon-lock daemon))
                                         (incf (cli-rpc-daemon-next-id daemon)))
                                  "method" "turn/interrupt"
                                  "params" (jobj "threadId" thread-id "turnId" turn-id)))))
              (dolist (event pending)
                (when (and (eq (first event) :tool-call)
                           (not (gethash (second event) rpc-ids)))
                  (setf (gethash (second event) rpc-ids) t)
                  (ignore-errors
                    (codex-reject-tool-call daemon (second event) "Infinity tool turn ended.")))))
            (ignore-errors
              (rpc-send daemon
                        (jobj "jsonrpc" "2.0"
                              "id" (sb-thread:with-mutex ((cli-rpc-daemon-lock daemon))
                                     (incf (cli-rpc-daemon-next-id daemon)))
                              "method" "thread/unsubscribe"
                              "params" (jobj "threadId" thread-id))))))))))
