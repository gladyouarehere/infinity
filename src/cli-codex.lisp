(in-package :cl-user)

(defvar *codex-cli-command* '("codex" "app-server" "--stdio"))
(defvar *codex-daemon* nil)
(defvar *codex-daemon-lock* (sb-thread:make-mutex :name "codex daemon"))

(defparameter +codex-base-instructions+
  "You are a text completion backend for Infinity. Answer directly in text or follow the developer instructions. Never call built-in shell, file, patch, or web tools.")

(defun codex-available-p ()
  (cli-command-available-p *codex-cli-command*))

(defun codex-default-model ()
  (or (let ((env (sb-ext:posix-getenv "INFINITY_CODEX_MODEL")))
        (when (and (stringp env) (plusp (length env))) env))
      "gpt-6.2-sol"))

(defun codex-on-init (daemon)
  (rpc-call daemon "initialize"
            (jobj "clientInfo" (jobj "name" "infinity" "version" "0.1.0"))
            :timeout 20)
  (rpc-notify daemon "initialized" (jobj)))

(defun codex-on-server-request (daemon id method params)
  (declare (ignore method params))
  (rpc-reply daemon id
             :error (jobj "code" -32000
                          "message" "Tools and approvals are disabled in Infinity text mode.")))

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
             (thread-params (jobj "cwd" (ensure-cli-cwd)
                                  "ephemeral" :true
                                  "sandbox" "read-only"
                                  "approvalPolicy" "never"
                                  "model" model
                                  "baseInstructions" +codex-base-instructions+
                                  "developerInstructions" system-prompt))
             (thread-result (rpc-call daemon "thread/start" thread-params :timeout 30))
             (thread-obj (and (hash-table-p thread-result) (gethash "thread" thread-result)))
             (thread-id (and (hash-table-p thread-obj) (gethash "id" thread-obj))))
        (unless (and (stringp thread-id) (plusp (length thread-id)))
          (openrouter-fail "Codex did not return a thread ID."))
        (let ((lock (sb-thread:make-mutex :name "codex turn"))
              (ready (sb-thread:make-waitqueue :name "codex turn"))
              (events nil)
              (turn-id nil)
              (saw-text nil)
              (last-error nil))
          (rpc-register-listener
           daemon thread-id
           (lambda (event)
             (sb-thread:with-mutex (lock)
               (setf events (nconc events (list event)))
               (sb-thread:condition-notify ready))))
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
                 (loop
                   (when (worker-cancelled-p token)
                     (when turn-id
                       (ignore-errors
                         (rpc-send daemon
                                   (jobj "jsonrpc" "2.0"
                                         "id" (sb-thread:with-mutex ((cli-rpc-daemon-lock daemon))
                                                (incf (cli-rpc-daemon-next-id daemon)))
                                         "method" "turn/interrupt"
                                         "params" (jobj "threadId" thread-id "turnId" turn-id)))))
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
                           ((equal method "turn/completed")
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
            (rpc-unregister-listener daemon thread-id)
            (ignore-errors
              (rpc-send daemon
                        (jobj "jsonrpc" "2.0"
                              "id" (sb-thread:with-mutex ((cli-rpc-daemon-lock daemon))
                                     (incf (cli-rpc-daemon-next-id daemon)))
                              "method" "thread/unsubscribe"
                              "params" (jobj "threadId" thread-id))))))))))
