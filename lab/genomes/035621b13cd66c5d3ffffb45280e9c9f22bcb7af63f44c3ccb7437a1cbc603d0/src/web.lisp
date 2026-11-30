(in-package #:cl-user)
(eval-when (:compile-toplevel :load-toplevel :execute)
  (require :sb-posix))

(defparameter +web-port+ (parse-integer (or (sb-ext:posix-getenv "INFINITY_PORT") "8080")))
(defparameter +web-directory+
  (merge-pathnames "web/"
                   (if (and (boundp '*infinity-root-directory*) *infinity-root-directory*)
                       *infinity-root-directory*
                       (merge-pathnames "../" (make-pathname :name nil :type nil :defaults *load-truename*)))))

(defvar *web-generation* 0)

(defun web-lisp-source-p (path)
  (and (eql 0 (search "src/" path))
       (> (length path) 9)
       (string= ".lisp" path :start2 (- (length path) 5))))

(defun watch-site (queue)
  (let ((watch (sb-ext:run-program
                "setpriv" '("--pdeathsig" "TERM" "inotifywait" "-mq" "-e" "close_write,moved_to,moved_from,delete"
                                "--format" "%w%f" "." "src/" "web/")
                :search t :wait nil :output :stream
                :environment (provider-child-environment))))
    (sb-thread:make-thread
     (lambda ()
       (loop for path = (read-line (sb-ext:process-output watch) nil) while path do
         (cond ((member path '("web/index.html" "web/markdown-it.umd.min.js") :test #'equal)
                (incf *web-generation*))
               ((equal path "./boot.lisp")
                (close-prompt-queue queue :reload)
                (return))
               ((web-lisp-source-p path)
                (unless (agent-managed-lisp-write-p path)
                  (close-prompt-queue queue :reload)
                  (return))))))
     :name "site file changes")
    watch))

(defstruct (prompt-queue (:constructor make-prompt-queue ()))
  (mutex (sb-thread:make-mutex :name "prompt queue"))
  (waitqueue (sb-thread:make-waitqueue :name "prompt queue"))
  (head nil)
  (tail nil)
  (closed nil))

(defun submit-prompt (queue session model text &optional (effort +openrouter-default-effort+)
                                                        (subagent-model model) (subagent-effort effort)
                                                        (provider *active-provider*)
                                                        (subagent-provider provider)
                                                        (routing :null)
                                                        (subagent-routing routing))
  (sb-thread:with-mutex ((prompt-queue-mutex queue))
    (unless (prompt-queue-closed queue)
      (let* ((prompt (accept-prompt session model text effort subagent-model subagent-effort
                                    provider subagent-provider routing subagent-routing))
             (cell (list prompt)))
        (if (prompt-queue-tail queue)
            (setf (cdr (prompt-queue-tail queue)) cell)
            (setf (prompt-queue-head queue) cell))
        (setf (prompt-queue-tail queue) cell)
        (sb-thread:condition-notify (prompt-queue-waitqueue queue))
        prompt))))

(defun next-prompt (queue)
  (sb-thread:with-mutex ((prompt-queue-mutex queue))
    (loop
      (cond ((prompt-queue-head queue)
             (let ((item (pop (prompt-queue-head queue))))
               (unless (prompt-queue-head queue) (setf (prompt-queue-tail queue) nil))
               (return item)))
            ((prompt-queue-closed queue) (return (prompt-queue-closed queue)))
            (t (sb-thread:condition-wait (prompt-queue-waitqueue queue)
                                         (prompt-queue-mutex queue)))))))

(defun close-prompt-queue (queue &optional (reason :eof))
  (sb-thread:with-mutex ((prompt-queue-mutex queue))
    (unless (prompt-queue-closed queue) (setf (prompt-queue-closed queue) reason))
    (sb-thread:condition-broadcast (prompt-queue-waitqueue queue))))

(defun web-read-file (name)
  (with-open-file (file (merge-pathnames name +web-directory+)
                        :direction :input :element-type '(unsigned-byte 8))
    (let ((bytes (make-array (file-length file) :element-type '(unsigned-byte 8))))
      (read-sequence bytes file)
      bytes)))

(defparameter +web-public-fields+
  '("event" "id" "version" "session_id" "timestamp" "task_id" "turn_id"
    "message_id" "revision" "provider" "model" "reasoning" "routing"
    "subagent_provider" "subagent_model" "subagent_reasoning" "subagent_routing"
    "text" "status" "error"
    "call_id" "command" "op" "summary" "arguments" "result" "diff" "elapsed_ms"
    "parent" "paths" "pid" "rollback"))

(defun web-public-copy (source destination)
  (dolist (field +web-public-fields+ destination)
    (multiple-value-bind (value present) (gethash field source)
      (if present
          (setf (gethash field destination) value)
          (remhash field destination)))))

(defun web-reply-ended-p (event)
  (or (string= (gethash "event" event) "assistant.completed")
      (and (string= (gethash "event" event) "task.status")
           (member (gethash "status" event) '("failed" "cancelled") :test #'string=))))

(defun web-lifecycle-event-p (event)
  (and (string= (gethash "event" event) "task.status")
       (member (gethash "status" event) '("running" "responding") :test #'string=)))

(defun web-command-event-p (event)
  (member (gethash "event" event) '("command.started" "command.finished") :test #'string=))

(defun web-revision-event-p (event)
  (member (gethash "event" event) '("revision.activated" "revision.failed") :test #'string=))

(defun web-public-event-p (event)
  (or (web-reply-ended-p event)
      (web-lifecycle-event-p event)
      (web-command-event-p event)
      (web-revision-event-p event)
      (string= (gethash "event" event) "ecosystem.updated")
      (member (gethash "event" event) '("prompt.accepted" "assistant.delta" "assistant.reset") :test #'string=)))

(defun web-public-event (event)
  (web-public-copy event (jobj)))

(defparameter +web-inline-detail-chars+ 2048)

(defun web-trim-command-row (row)
  "Leave large results and diffs out of snapshot ROW; the UI fetches them from /api/calls."
  (dolist (field '("result" "diff"))
    (let ((value (gethash field row)))
      (when (and (stringp value) (> (length value) +web-inline-detail-chars+))
        (remhash field row)
        (setf (gethash "details_omitted" row) :true))))
  row)

(defun web-call-detail (session call-id turn-id task-id)
  "Full public row for one tool call, with its started arguments, or NIL."
  (let ((started nil) (finished nil))
    (sb-thread:with-mutex ((session-mutex session))
      (loop for event across (session-events session)
            when (and (equal call-id (gethash "call_id" event))
                      (or (null turn-id) (equal turn-id (gethash "turn_id" event)))
                      (or (null task-id) (equal task-id (gethash "task_id" event))))
              do (cond ((equal "command.started" (gethash "event" event)) (setf started event))
                       ((equal "command.finished" (gethash "event" event)) (setf finished event)))))
    (when (or started finished)
      (let ((row (web-public-copy (or finished started) (jobj))))
        (when (and started finished (not (nth-value 1 (gethash "arguments" finished))))
          (setf (gethash "arguments" row) (gethash "arguments" started)))
        row))))

(defun web-reply-event-p (event)
  (or (string= (gethash "event" event) "assistant.delta")
      (string= (gethash "event" event) "assistant.reset")
      (web-reply-ended-p event)
      (web-lifecycle-event-p event)))

(defun web-visible-events (session)
  (let ((events (session-events session))
        (terminals (make-hash-table :test 'equal))
        (command-terminals (make-hash-table :test 'equal))
        (command-rows (make-hash-table :test 'equal))
        (rows (make-hash-table :test 'equal))
        (streams (make-hash-table :test 'equal))
        (visible nil))
    ;; A finished reply or command needs only one visible row in timeline order.
    (loop for event across events
          for name = (gethash "event" event)
          do (cond ((web-reply-ended-p event)
                    (setf (gethash (gethash "message_id" event) terminals) event))
                   ((string= name "command.finished")
                    (let ((key (command-event-key event)))
                      (when key
                        (setf (gethash key command-terminals) event))))))
    (loop for event across events
          for name = (gethash "event" event)
          for id = (gethash "message_id" event)
          do (cond ((string= name "prompt.accepted")
                    (push (web-public-event event) visible))
                   ((web-revision-event-p event)
                    (push (web-public-event event) visible))
                   ((string= name "command.started")
                    (let ((key (command-event-key event)))
                      (when key
                        (let* ((finished (gethash key command-terminals))
                               (row (web-public-copy (or finished event) (jobj))))
                          (when (and finished (nth-value 1 (gethash "arguments" event))
                                     (not (nth-value 1 (gethash "arguments" finished))))
                            (setf (gethash "arguments" row) (gethash "arguments" event)))
                          (setf (gethash key command-rows) row)
                          (push (web-trim-command-row row) visible)))))
                   ((string= name "command.finished")
                    (let ((key (command-event-key event)))
                      (when (and key (not (gethash key command-rows)))
                        (let ((row (web-public-event event)))
                          (setf (gethash key command-rows) row)
                          (push (web-trim-command-row row) visible)))))
                   ((web-reply-event-p event)
                    (let ((row (gethash id rows))
                          (terminal (gethash id terminals)))
                      (unless row
                        (setf row (web-public-copy (or terminal event) (jobj))
                              (gethash id rows) row)
                        (push row visible))
                      (when (and (not terminal) (string= name "assistant.reset"))
                        (setf (gethash id streams) (make-string-output-stream)
                              (gethash "text" row) ""))
                      (when (and (not terminal) (string= name "assistant.delta"))
                        (let ((stream (or (gethash id streams)
                                          (setf (gethash id streams)
                                                (make-string-output-stream)))))
                          (write-string (gethash "text" event) stream)))
                      (when (and (not terminal) (web-lifecycle-event-p event))
                        (web-public-copy event row))))))
    (maphash (lambda (id stream)
               (setf (gethash "text" (gethash id rows))
                     (get-output-stream-string stream)))
             streams)
    (map 'vector #'identity (nreverse visible))))

(defun web-providers-label (providers)
  (format nil "~{~A~^ + ~}" (mapcar #'provider-display-name providers)))

(defun web-session-state (session model &optional (provider "openrouter") (providers (list provider))
                                                  task-controller)
  (json-encode
   (sb-thread:with-mutex ((session-mutex session))
     (jobj "session_id" (session-id session)
           "revision" *body-revision*
           "pid" (sb-posix:getpid)
           "active_task" (or (and task-controller (task-controller-active-info task-controller)) :null)
           "provider" provider
           "providers" (coerce providers 'vector)
           "provider_name" (web-providers-label providers)
           "model" model
           "cursor" (session-cursor session)
           "events" (web-visible-events session)))))

(defun web-stream-events (session cursor stream)
  (loop
    for event = nil then
      (sb-thread:with-mutex ((session-mutex session))
        (loop
          (cond ((not (open-stream-p (session-stream session))) (return :closed))
                ((< cursor (session-cursor session))
                 (return (aref (session-events session) cursor)))
                ((not (sb-thread:condition-wait (session-changed session)
                                                (session-mutex session) :timeout 10))
                 (return nil)))))
    until (eq event :closed)
    do (when event (incf cursor))
       (when (or (null event) (web-public-event-p event))
         (write-sequence
          (sb-ext:string-to-octets
           (if event
               (format nil "id: ~D~%event: ~A~%data: ~A~%~%" cursor (gethash "event" event)
                       (json-encode (web-public-event event)))
               (format nil ": heartbeat~%~%"))
           :external-format :utf-8)
          stream)
         (finish-output stream))))

(defun web-events-response (session path headers)
  (let* ((separator (position #\? path))
         (query (and separator (subseq path (1+ separator))))
         (after (or (cdr (assoc "last-event-id" headers :test #'string=))
                    (cond ((null query) "0")
                          ((and (>= (length query) 6) (string= "after=" query :end2 6))
                           (subseq query 6)))))
         (cursor (and after (<= 1 (length after) 19)
                      (every (lambda (ch) (char<= #\0 ch #\9)) after)
                      (parse-integer after))))
    (if (and cursor (sb-thread:with-mutex ((session-mutex session))
                      (<= cursor (session-cursor session))))
        (http-response 200 "text/event-stream; charset=utf-8"
                       (lambda (stream) (web-stream-events session cursor stream)))
        (http-response 400 "application/json; charset=utf-8"
                       (json-encode (jobj "error" "Invalid event cursor"))))))

(defun web-find-catalog-entry (models model requested-provider default-provider)
  (when models
    (or (when requested-provider
          (find-if (lambda (m)
                     (and (equal model (gethash "id" m))
                          (equal requested-provider (or (gethash "provider" m) default-provider))))
                   models))
        (when (null requested-provider)
          (or (find-if (lambda (m)
                         (and (equal model (gethash "id" m))
                              (equal default-provider (or (gethash "provider" m) default-provider))))
                       models)
              (find model models :test #'equal :key (lambda (m) (gethash "id" m))))))))

(defun web-resolve-agent-settings (request default-model models default-provider providers)
  "Validate orchestrator and subagent provider/model/reasoning/routing selections.
Returns (values provider model effort routing sub-provider sub-model sub-effort sub-routing error-response)."
  (flet ((fail (message)
           (return-from web-resolve-agent-settings
             (values nil nil nil nil nil nil nil nil
                     (http-response 400 "application/json; charset=utf-8"
                                    (json-encode (jobj "error" message))))))
         (selection (provider-key model-key effort-key routing-key
                     fallback-provider fallback-model fallback-effort fallback-routing)
           (let* ((raw-prov (gethash provider-key request))
                  (requested-prov (when (and (stringp raw-prov) (plusp (length raw-prov))) raw-prov))
                  (raw-model (gethash model-key request))
                  (model (if (and (stringp raw-model) (plusp (length raw-model))) raw-model fallback-model))
                  (entry (web-find-catalog-entry models model requested-prov default-provider))
                  (resolved-prov (or (and entry (gethash "provider" entry))
                                     requested-prov
                                     fallback-provider))
                  (efforts (if entry (gethash "efforts" entry) +openrouter-efforts+))
                  (raw-effort (multiple-value-bind (val present) (gethash effort-key request)
                                (if present val (or (find fallback-effort efforts :test #'equal) :null))))
                  (effort (if (or (null raw-effort) (eq raw-effort :null) (equal raw-effort ""))
                              :null
                              raw-effort))
                  (raw-routing (multiple-value-bind (val present) (gethash routing-key request)
                                 (if present val fallback-routing)))
                  (routing (cond ((or (null raw-routing) (eq raw-routing :null)
                                      (equal raw-routing "") (equal raw-routing "balanced"))
                                  :null)
                                 ((and (stringp raw-routing)
                                       (find raw-routing +openrouter-routings+ :test #'equal))
                                  (if (equal resolved-prov "openrouter") raw-routing :null))
                                 (t :invalid))))
             (unless (member resolved-prov providers :test #'equal)
               (return-from web-resolve-agent-settings
                 (values nil nil nil nil nil nil nil nil
                         (http-response 400 "application/json; charset=utf-8"
                                        (json-encode (jobj "error" "Selected provider is not active."))))))
             (unless (or entry (and (equal model default-model) (equal resolved-prov default-provider)))
               (return-from web-resolve-agent-settings
                 (values nil nil nil nil nil nil nil nil
                         (http-response 400 "application/json; charset=utf-8"
                                        (json-encode (jobj "error"
                                                           (format nil "Select a model from the ~A catalog."
                                                                   (web-providers-label providers))))))))
             (unless (or (eq effort :null) (find effort efforts :test #'equal))
               (return-from web-resolve-agent-settings
                 (values nil nil nil nil nil nil nil nil
                         (http-response 400 "application/json; charset=utf-8"
                                        (json-encode (jobj "error" "That reasoning level is not supported by the selected model."))))))
             (when (eq routing :invalid)
               (return-from web-resolve-agent-settings
                 (values nil nil nil nil nil nil nil nil
                         (http-response 400 "application/json; charset=utf-8"
                                        (json-encode (jobj "error" "Invalid OpenRouter routing selection."))))))
             (values resolved-prov model effort routing))))
    (declare (ignorable #'fail))
    (multiple-value-bind (provider model effort routing)
        (selection "provider" "model" "reasoning" "routing"
                   default-provider default-model +openrouter-default-effort+ :null)
      (multiple-value-bind (subagent-provider subagent-model subagent-effort subagent-routing)
          (selection "subagent_provider" "subagent_model" "subagent_reasoning" "subagent_routing"
                     provider model effort routing)
        (values provider model effort routing
                subagent-provider subagent-model subagent-effort subagent-routing nil)))))

(defun web-accept-prompt (session queue default-model models headers body
                          &optional (default-provider "openrouter") (providers (list default-provider)))
  (unless (web-json-content-type-p headers)
    (return-from web-accept-prompt
      (http-response 415 "application/json; charset=utf-8"
                     (json-encode (jobj "error" "Expected application/json")))))
  (let* ((request (ignore-errors
                    (json-decode (sb-ext:octets-to-string body :external-format :utf-8))))
         (text (and (hash-table-p request) (gethash "text" request))))
    (unless (and (stringp text) (plusp (length (string-trim '(#\Space #\Tab #\Newline #\Return) text))))
      (return-from web-accept-prompt
        (http-response 400 "application/json; charset=utf-8"
                       (json-encode (jobj "error" "Expected a non-empty text field")))))
    (multiple-value-bind (provider model effort routing
                          subagent-provider subagent-model subagent-effort subagent-routing
                          err-response)
        (web-resolve-agent-settings request default-model models default-provider providers)
      (when err-response
        (return-from web-accept-prompt err-response))
      (let ((prompt (submit-prompt queue session model text effort
                                   subagent-model subagent-effort
                                   provider subagent-provider
                                   routing subagent-routing)))
        (unless prompt
          (return-from web-accept-prompt
            (http-response 503 "application/json; charset=utf-8"
                           (json-encode (jobj "error" "Infinity is shutting down")))))
        (http-response 202 "application/json; charset=utf-8"
                       (json-encode
                        (jobj "status" "queued"
                              "session_id" (session-id session)
                              "task_id" (gethash "task_id" prompt)
                              "turn_id" (gethash "turn_id" prompt)
                              "cursor" (gethash "id" prompt))))))))

(defun web-url-decode (text)
  (let ((bytes (make-array (length text) :element-type '(unsigned-byte 8) :fill-pointer 0))
        (i 0) (len (length text)))
    (loop while (< i len) do
      (let ((ch (char text i)))
        (cond
          ((and (char= ch #\%) (<= (+ i 3) len))
           (let ((hi (digit-char-p (char text (+ i 1)) 16))
                 (lo (digit-char-p (char text (+ i 2)) 16)))
             (unless (and hi lo) (return-from web-url-decode nil))
             (vector-push (+ (* 16 hi) lo) bytes)
             (incf i 3)))
          ((char= ch #\+)
           (vector-push (char-code #\Space) bytes)
           (incf i))
          (t
           (let ((code (char-code ch)))
             (when (> code 127) (return-from web-url-decode nil))
             (vector-push code bytes)
             (incf i))))))
    (ignore-errors (sb-ext:octets-to-string bytes :external-format :utf-8))))

(defun web-query-param (path name)
  (let* ((sep (position #\? path))
         (query (and sep (subseq path (1+ sep))))
         (prefix (concatenate 'string name "=")))
    (when query
      (loop for start = 0 then (1+ end)
            for end = (position #\& query :start start)
            for part = (subseq query start end)
            when (and (>= (length part) (length prefix))
                      (string= prefix part :end2 (length prefix)))
              return (web-url-decode (subseq part (length prefix)))
            while end))))

(defun web-origin-allowed-p (origin port)
  (or (null origin)
      (and port
           (or (string-equal origin (format nil "http://127.0.0.1:~D" port))
               (string-equal origin (format nil "http://localhost:~D" port))))))

(defun web-json-content-type-p (headers)
  (let ((type (cdr (assoc "content-type" headers :test #'string=))))
    (and type (string-equal "application/json"
                            (string-trim '(#\Space #\Tab)
                                         (subseq type 0 (position #\; type)))))))

(defun web-watcher-message (session headers body)
  "Accept an observation, pause or heartbeat from the outside watcher. It can never stop the process."
  (unless (web-json-content-type-p headers)
    (return-from web-watcher-message
      (http-response 415 "application/json; charset=utf-8" (json-encode (jobj "error" "Expected application/json")))))
  (let* ((request (ignore-errors (json-decode (sb-ext:octets-to-string body :external-format :utf-8))))
         (kind (and (hash-table-p request) (gethash "kind" request)))
         (text (and (hash-table-p request) (gethash "text" request)))
         (turn (and (hash-table-p request) (turn-guard-key (gethash "turn_id" request)))))
    (flet ((reject (message)
             (return-from web-watcher-message
               (http-response 400 "application/json; charset=utf-8" (json-encode (jobj "error" message))))))
      (unless (member kind '("observation" "pause" "heartbeat") :test #'equal)
        (reject "kind must be observation, pause or heartbeat"))
      (unless (or (equal kind "heartbeat") (and (stringp turn) (plusp (length turn))))
        (reject "turn_id is required"))
      (unless (and (stringp text) (<= (length text) 2000))
        (reject "text must be a string of at most 2000 characters"))
      (cond ((equal kind "observation") (observe-turn turn text))
            ((equal kind "pause") (pause-turn turn (format nil "the watcher saw: ~A" text))))
      (record-event session (concatenate 'string "watcher." kind) "text" text
                    "turn_id" (if (equal kind "heartbeat") :null turn) "revision" *body-revision*)
      (http-response 200 "application/json; charset=utf-8" (json-encode (jobj "ok" :true))))))

(defun web-default-prefs-path (session)
  (merge-pathnames "model-prefs.json" (pathname (session-stream session))))

(defun web-read-model-prefs (path)
  (let ((parsed (ignore-errors
                  (with-open-file (in path :direction :input :if-does-not-exist nil :external-format :utf-8)
                    (when in
                      (let ((text (make-string (file-length in))))
                        (let ((n (read-sequence text in)))
                          (json-decode (subseq text 0 n))))))))
        (models (jobj))
        (recent #()))
    (when (hash-table-p parsed)
      (let ((raw-models (gethash "models" parsed))
            (raw-recent (gethash "recent" parsed)))
        (when (hash-table-p raw-models) (setf models raw-models))
        (when (and (vectorp raw-recent) (not (stringp raw-recent))) (setf recent raw-recent))))
    (jobj "models" models "recent" recent)))

(defun web-write-model-prefs (path prefs)
  (let* ((abs-path (merge-pathnames path))
         (tmp (merge-pathnames "model-prefs.json.tmp" abs-path)))
    (ensure-directories-exist abs-path)
    (with-open-file (out tmp :direction :output :if-exists :supersede :external-format :utf-8)
      (write-string (json-encode prefs) out)
      (terpri out))
    (sb-posix:rename (sb-ext:native-namestring tmp :as-file t)
                     (sb-ext:native-namestring abs-path :as-file t))
    prefs))

(defun web-valid-pref-routing-p (value)
  (or (null value) (eq value :null)
      (and (stringp value)
           (member value '("balanced" "price" "throughput") :test #'string=))))

(defun web-valid-pref-reasoning-p (value)
  (or (null value) (eq value :null)
      (and (stringp value)
           (or (string= value "")
               (find value +openrouter-efforts+ :test #'string=)))))

(defun web-update-model-prefs (path lock headers body)
  (unless (web-json-content-type-p headers)
    (return-from web-update-model-prefs
      (http-response 415 "application/json; charset=utf-8"
                     (json-encode (jobj "error" "Expected application/json")))))
  (let ((patch (ignore-errors
                 (json-decode (sb-ext:octets-to-string body :external-format :utf-8)))))
    (unless (hash-table-p patch)
      (return-from web-update-model-prefs
        (http-response 400 "application/json; charset=utf-8"
                       (json-encode (jobj "error" "Expected a JSON object")))))
    (sb-thread:with-mutex (lock)
      (let* ((current (web-read-model-prefs path))
             (models (gethash "models" current))
             (raw-models (gethash "models" patch))
             (raw-recent (gethash "recent" patch)))
        (when (hash-table-p raw-models)
          (maphash
           (lambda (key entry)
             (when (and (stringp key) (<= 1 (length key) 300) (hash-table-p entry))
               (let ((routing (gethash "routing" entry))
                     (reasoning (gethash "reasoning" entry))
                     (dest (or (gethash key models) (setf (gethash key models) (jobj)))))
                 (when (nth-value 1 (gethash "routing" entry))
                   (unless (web-valid-pref-routing-p routing)
                     (return-from web-update-model-prefs
                       (http-response 400 "application/json; charset=utf-8"
                                      (json-encode (jobj "error" "Invalid routing preference.")))))
                   (setf (gethash "routing" dest) (if (stringp routing) routing :null)))
                 (when (nth-value 1 (gethash "reasoning" entry))
                   (unless (web-valid-pref-reasoning-p reasoning)
                     (return-from web-update-model-prefs
                       (http-response 400 "application/json; charset=utf-8"
                                      (json-encode (jobj "error" "Invalid reasoning preference.")))))
                   (setf (gethash "reasoning" dest) (if (stringp reasoning) reasoning :null))))))
           raw-models))
        (when (and (vectorp raw-recent) (not (stringp raw-recent)))
          (let ((clean (loop for item across raw-recent
                             for count from 0 below 50
                             when (and (stringp item) (<= 1 (length item) 300))
                               collect item)))
            (setf (gethash "recent" current) (coerce clean 'vector))))
        (web-write-model-prefs path current)
        (http-response 200 "application/json; charset=utf-8" (json-encode current))))))

(defun web-validate-benchmark-options (suite-id raw-options)
  (let ((opts (if (hash-table-p raw-options) raw-options (jobj)))
        (clean (jobj)))
    (cond
      ((member suite-id '("synthetic" "os-inventory" "filesystem" "office") :test #'string=)
       (let ((trials (gethash "trials" opts 1)))
         (unless (and (integerp trials) (<= 1 trials 5))
           (return-from web-validate-benchmark-options
             (values nil "Expected trials between 1 and 5.")))
         (setf (gethash "trials" clean) trials)))
      ((string= suite-id "swe-bench")
       (let ((limit (gethash "limit" opts 5))
             (budget (gethash "token_budget" opts 100000)))
         (unless (and (integerp limit) (<= 1 limit 20))
           (return-from web-validate-benchmark-options
             (values nil "Expected SWE-bench issue limit between 1 and 20.")))
         (unless (and (integerp budget) (<= 0 budget 5000000))
           (return-from web-validate-benchmark-options
             (values nil "Expected token_budget between 0 and 5000000.")))
         (setf (gethash "limit" clean) limit
               (gethash "token_budget" clean) budget)))
      ((string= suite-id "polyglot")
       (let ((repo (gethash "repo_path" opts "/tmp/polyglot"))
             (budget (gethash "token_budget" opts 100000)))
         (unless (and (stringp repo) (<= 1 (length repo) 500) (not (find (code-char 0) repo)))
           (return-from web-validate-benchmark-options
             (values nil "Expected a valid local polyglot repository path.")))
         (unless (and (integerp budget) (<= 0 budget 5000000))
           (return-from web-validate-benchmark-options
             (values nil "Expected token_budget between 0 and 5000000.")))
         (setf (gethash "repo_path" clean) repo
               (gethash "token_budget" clean) budget))))
    (values clean nil)))

(defun web-benchmark-run-route (path)
  "Match /api/benchmarks/runs/<id> or /api/benchmarks/runs/<id>/stop."
  (let ((prefix "/api/benchmarks/runs/"))
    (when (and (> (length path) (length prefix))
               (string= prefix path :end2 (length prefix)))
      (let* ((rest (subseq path (length prefix)))
             (slash (position #\/ rest)))
        (cond
          ((null slash) (values rest :item))
          ((string= (subseq rest slash) "/stop") (values (subseq rest 0 slash) :stop))
          (t nil))))))

(defun web-start-benchmark (bench-mgr default-model models headers body default-provider providers)
  (unless (web-json-content-type-p headers)
    (return-from web-start-benchmark
      (http-response 415 "application/json; charset=utf-8"
                     (json-encode (jobj "error" "Expected application/json")))))
  (let* ((request (ignore-errors
                    (json-decode (sb-ext:octets-to-string body :external-format :utf-8))))
         (suite-id (and (hash-table-p request) (gethash "suite" request)))
         (spec (and (stringp suite-id) (benchmark-find-suite suite-id))))
    (unless spec
      (return-from web-start-benchmark
        (http-response 400 "application/json; charset=utf-8"
                       (json-encode (jobj "error" "Expected a valid benchmark suite.")))))
    (multiple-value-bind (options opt-err)
        (web-validate-benchmark-options suite-id (gethash "options" request))
      (when opt-err
        (return-from web-start-benchmark
          (http-response 400 "application/json; charset=utf-8"
                         (json-encode (jobj "error" opt-err)))))
      (let ((agents :null))
        (when (getf spec :uses-agents)
          (multiple-value-bind (provider model effort routing
                                sub-provider sub-model sub-effort sub-routing
                                err-response)
              (web-resolve-agent-settings request default-model models default-provider providers)
            (when err-response
              (return-from web-start-benchmark err-response))
            (setf agents (jobj "orchestrator" (jobj "provider" provider
                                                    "model" model
                                                    "reasoning" effort
                                                    "routing" routing)
                               "subagents" (jobj "provider" sub-provider
                                                 "model" sub-model
                                                 "reasoning" sub-effort
                                                 "routing" sub-routing)))))
        (multiple-value-bind (run err-kind detail)
            (benchmark-start-run bench-mgr suite-id options agents)
          (cond
            ((eq err-kind :busy)
             (http-response 409 "application/json; charset=utf-8"
                            (json-encode (jobj "error" "Another benchmark is already running."
                                               "active_run_id" detail))))
            (err-kind
             (http-response 400 "application/json; charset=utf-8"
                            (json-encode (jobj "error" (or detail "Could not start benchmark.")))))
            (t
             (http-response 202 "application/json; charset=utf-8" (json-encode run)))))))))

(defun web-task-stop-target (path)
  "Match /api/tasks/stop or /api/tasks/<id>/stop. Return (values matched-p task-id)."
  (cond
    ((string= path "/api/tasks/stop") (values t nil))
    ((and (> (length path) 16)
          (string= "/api/tasks/" path :end2 11)
          (string= "/stop" path :start2 (- (length path) 5)))
     (let ((id (subseq path 11 (- (length path) 5))))
       (when (and (plusp (length id)) (not (find #\/ id)))
         (values t id))))
    (t (values nil nil))))

(defstruct (web-viewer-context (:constructor make-web-viewer-context))
  session
  queue
  model
  port
  server
  load-models
  load-routing
  prefs-path
  bench-mgr
  task-controller
  provider
  providers
  label
  models
  (catalog-lock (sb-thread:make-mutex :name "model catalog"))
  (catalog-load-lock (sb-thread:make-mutex :name "model catalog load"))
  (routing-cache (make-hash-table :test 'equal))
  (routing-lock (sb-thread:make-mutex :name "routing cache"))
  (prefs-lock (sb-thread:make-mutex :name "model prefs")))

(defun web-handle-request (ctx method path headers body)
  "Top-level named HTTP router for the web viewer so live reloads of src/web.lisp
hot-patch running routes immediately without restarting SBCL."
  (let ((session (web-viewer-context-session ctx))
        (queue (web-viewer-context-queue ctx))
        (model (web-viewer-context-model ctx))
        (port (web-viewer-context-port ctx))
        (server (web-viewer-context-server ctx))
        (load-models (web-viewer-context-load-models ctx))
        (load-routing (web-viewer-context-load-routing ctx))
        (prefs-path (web-viewer-context-prefs-path ctx))
        (bench-mgr (web-viewer-context-bench-mgr ctx))
        (task-controller (web-viewer-context-task-controller ctx))
        (provider (web-viewer-context-provider ctx))
        (providers (web-viewer-context-providers ctx))
        (label (web-viewer-context-label ctx))
        (catalog-lock (web-viewer-context-catalog-lock ctx))
        (catalog-load-lock (web-viewer-context-catalog-load-lock ctx))
        (routing-cache (web-viewer-context-routing-cache ctx))
        (routing-lock (web-viewer-context-routing-lock ctx))
        (prefs-lock (web-viewer-context-prefs-lock ctx)))
    (cond
      ((let ((host (cdr (assoc "host" headers :test #'string=))))
         (not (and host (member (subseq host 0 (position #\: host))
                                '("127.0.0.1" "localhost") :test #'string-equal))))
       (http-response 400 "text/plain; charset=utf-8" "Expected a loopback Host"))
      ((and (string= method "GET") (string= path "/"))
       (http-response 200 "text/html; charset=utf-8" (web-read-file "index.html")))
      ((and (string= method "GET") (string= path "/markdown-it.umd.min.js"))
       (http-response 200 "text/javascript; charset=utf-8" (web-read-file "markdown-it.umd.min.js")))
      ((and (string= method "GET") (string= path "/api/site-version"))
       (http-response 200 "text/plain; charset=utf-8"
                      (format nil "~D:~D" (sb-posix:getpid) *web-generation*)))
      ((and (string= method "GET") (string= path "/api/session"))
       (http-response 200 "application/json; charset=utf-8"
                      (web-session-state session model provider providers task-controller)))
      ((and (string= method "GET") (> (length path) 11) (string= "/api/calls/" path :end2 11))
       (let ((row (web-call-detail session (subseq path 11 (position #\? path))
                                   (web-query-param path "turn_id")
                                   (web-query-param path "task_id"))))
         (if row
             (http-response 200 "application/json; charset=utf-8" (json-encode row))
             (http-response 404 "application/json; charset=utf-8"
                            (json-encode (jobj "error" "Unknown tool call."))))))
      ((and (string= method "GET") (string= path "/api/capabilities"))
       (http-response 200 "application/json; charset=utf-8"
                      (json-encode (capabilities-json))))
      ((and (string= method "GET") (string= "/api/ecosystem" path :end2 (position #\? path)))
       (let ((query (web-query-param path "query"))
             (kind (web-query-param path "kind")))
         (http-response 200 "application/json; charset=utf-8"
                        (json-encode (ecosystem-snapshot :query query :kind kind)))))
      ((and (string= method "POST") (nth-value 0 (web-task-stop-target path)))
       (let ((bound-port (or (and server (http-server-port server)) (and (plusp port) port))))
         (if (web-origin-allowed-p (cdr (assoc "origin" headers :test #'string=)) bound-port)
             (let* ((target-id (nth-value 1 (web-task-stop-target path)))
                    (stopped (task-controller-stop (or task-controller *active-task-controller*) target-id)))
               (http-response 200 "application/json; charset=utf-8"
                              (json-encode (jobj "stopped" (if stopped :true :false)))))
             (http-response 403 "application/json; charset=utf-8"
                            (json-encode (jobj "error" "Cross-origin request rejected"))))))
      ((and (string= method "GET") (string= "/api/events" path :end2 (position #\? path)))
       (web-events-response session path headers))
      ((and (string= method "GET") (string= "/api/models/routing" path :end2 (position #\? path)))
       (let ((model-id (web-query-param path "model")))
         (cond
           ((not (and load-routing (member "openrouter" providers :test #'equal)))
            (http-response 404 "application/json; charset=utf-8"
                           (json-encode (jobj "error" "OpenRouter routing is unavailable."))))
           ((not (openrouter-valid-model-id-p model-id))
            (http-response 400 "application/json; charset=utf-8"
                           (json-encode (jobj "error" "Expected a valid OpenRouter model ID."))))
           (t
            (handler-case
                (let* ((now (get-universal-time))
                       (cached (sb-thread:with-mutex (routing-lock)
                                 (let ((hit (gethash model-id routing-cache)))
                                   (when (and hit (< (- now (car hit)) 60))
                                     (cdr hit)))))
                       (summary (or cached
                                    (let ((fresh (funcall load-routing model-id)))
                                      (setf (gethash "model" fresh) model-id)
                                      (sb-thread:with-mutex (routing-lock)
                                        (setf (gethash model-id routing-cache)
                                              (cons now fresh)))
                                      fresh))))
                  (http-response 200 "application/json; charset=utf-8"
                                 (json-encode summary)))
              (error ()
                (http-response 502 "application/json; charset=utf-8"
                               (json-encode (jobj "error" "Could not load OpenRouter routing options.")))))))))
      ((and (string= method "GET") (string= path "/api/model-prefs"))
       (let ((prefs (sb-thread:with-mutex (prefs-lock)
                      (web-read-model-prefs prefs-path))))
         (http-response 200 "application/json; charset=utf-8" (json-encode prefs))))
      ((and (string= method "POST") (string= path "/api/model-prefs"))
       (let ((bound-port (or (and server (http-server-port server)) (and (plusp port) port))))
         (if (web-origin-allowed-p (cdr (assoc "origin" headers :test #'string=)) bound-port)
             (web-update-model-prefs prefs-path prefs-lock headers body)
             (http-response 403 "application/json; charset=utf-8"
                            (json-encode (jobj "error" "Cross-origin request rejected"))))))
      ((and (string= method "GET") (string= path "/api/models"))
       (handler-case
           (let ((catalog
                   (sb-thread:with-mutex (catalog-load-lock)
                     (or (sb-thread:with-mutex (catalog-lock) (web-viewer-context-models ctx))
                         (let ((loaded (funcall load-models)))
                           (sb-thread:with-mutex (catalog-lock)
                             (setf (web-viewer-context-models ctx) loaded)))))))
             (http-response
              200 "application/json; charset=utf-8"
              (json-encode (jobj "provider" provider
                                 "providers" (coerce providers 'vector)
                                 "provider_name" label
                                 "models" catalog "default_model" model
                                 "default_effort" +openrouter-default-effort+
                                 "efforts" +openrouter-efforts+))))
         (error ()
           (http-response 502 "application/json; charset=utf-8"
                          (json-encode (jobj "error"
                                             (format nil "Could not load ~A models. Reload to try again."
                                                     label)))))))
      ((and (string= method "POST") (string= path "/api/watcher"))
       (let ((bound-port (or (and server (http-server-port server)) (and (plusp port) port))))
         (if (web-origin-allowed-p (cdr (assoc "origin" headers :test #'string=)) bound-port)
             (web-watcher-message session headers body)
             (http-response 403 "application/json; charset=utf-8"
                            (json-encode (jobj "error" "Cross-origin request rejected"))))))
      ((and (string= method "POST") (string= path "/api/prompts"))
       (let ((bound-port (or (and server (http-server-port server)) (and (plusp port) port))))
         (if (web-origin-allowed-p (cdr (assoc "origin" headers :test #'string=)) bound-port)
             (web-accept-prompt session queue model
                                (sb-thread:with-mutex (catalog-lock) (web-viewer-context-models ctx))
                                headers body provider providers)
             (http-response 403 "application/json; charset=utf-8"
                            (json-encode (jobj "error" "Cross-origin request rejected"))))))
      ((and (string= method "GET") (string= path "/api/benchmarks"))
       (let ((active-id (sb-thread:with-mutex ((benchmark-manager-lock bench-mgr))
                          (benchmark-manager-active-id bench-mgr))))
         (http-response
          200 "application/json; charset=utf-8"
          (json-encode (jobj "suites" (benchmark-suite-catalog bench-mgr)
                             "active_run_id" (or active-id :null)
                             "runs" (benchmark-list-runs bench-mgr))))))
      ((and (string= method "POST") (string= path "/api/benchmarks/runs"))
       (let ((bound-port (or (and server (http-server-port server)) (and (plusp port) port))))
         (if (web-origin-allowed-p (cdr (assoc "origin" headers :test #'string=)) bound-port)
             (web-start-benchmark bench-mgr model
                                  (sb-thread:with-mutex (catalog-lock) (web-viewer-context-models ctx))
                                  headers body provider providers)
             (http-response 403 "application/json; charset=utf-8"
                            (json-encode (jobj "error" "Cross-origin request rejected"))))))
      ((multiple-value-bind (run-id action) (web-benchmark-run-route path)
         (when action
           (let ((bound-port (or (and server (http-server-port server)) (and (plusp port) port))))
             (cond
               ((not (benchmark-valid-id-p run-id))
                (http-response 400 "application/json; charset=utf-8"
                               (json-encode (jobj "error" "Invalid benchmark run ID."))))
               ((and (eq action :item) (string= method "GET"))
                (let ((run (benchmark-get-run bench-mgr run-id)))
                  (if run
                      (http-response 200 "application/json; charset=utf-8" (json-encode run))
                      (http-response 404 "application/json; charset=utf-8"
                                     (json-encode (jobj "error" "Benchmark run not found."))))))
               ((and (eq action :stop) (string= method "POST"))
                (if (web-origin-allowed-p (cdr (assoc "origin" headers :test #'string=)) bound-port)
                    (multiple-value-bind (run err) (benchmark-stop-run bench-mgr run-id)
                      (cond
                        ((eq err :not-found)
                         (http-response 404 "application/json; charset=utf-8"
                                        (json-encode (jobj "error" "Benchmark run not found."))))
                        (t (http-response 200 "application/json; charset=utf-8" (json-encode run)))))
                    (http-response 403 "application/json; charset=utf-8"
                                   (json-encode (jobj "error" "Cross-origin request rejected")))))
               ((and (eq action :item) (string= method "DELETE"))
                (if (web-origin-allowed-p (cdr (assoc "origin" headers :test #'string=)) bound-port)
                    (multiple-value-bind (ok err) (benchmark-delete-run bench-mgr run-id)
                      (declare (ignore ok))
                      (cond
                        ((eq err :busy)
                         (http-response 409 "application/json; charset=utf-8"
                                        (json-encode (jobj "error" "Stop the running benchmark before deleting it."))))
                        ((eq err :not-found)
                         (http-response 404 "application/json; charset=utf-8"
                                        (json-encode (jobj "error" "Benchmark run not found."))))
                        (t (http-response 200 "application/json; charset=utf-8"
                                          (json-encode (jobj "deleted" :true "id" run-id))))))
                    (http-response 403 "application/json; charset=utf-8"
                                   (json-encode (jobj "error" "Cross-origin request rejected")))))
               (t (http-response 405 "text/plain; charset=utf-8" "Method not allowed")))))))
      ((string= method "GET")
       (http-response 404 "text/plain; charset=utf-8" "Not found"))
      (t (http-response 405 "text/plain; charset=utf-8" "Method not allowed")))))

(defun start-web-viewer (session queue model &key (port +web-port+) (load-models #'openrouter-models)
                                                  (load-routing #'openrouter-model-routing)
                                                  (prefs-path (web-default-prefs-path session))
                                                  (benchmarks-dir (web-default-benchmarks-dir session))
                                                  (benchmark-runner #'benchmark-default-runner)
                                                  (benchmark-manager nil)
                                                  (task-controller nil)
                                                  (provider "openrouter")
                                                  (providers (list provider)))
  (let* ((bench-mgr (or benchmark-manager
                        (make-benchmark-manager benchmarks-dir :runner benchmark-runner)))
         (ctx (make-web-viewer-context
               :session session
               :queue queue
               :model model
               :port port
               :load-models load-models
               :load-routing load-routing
               :prefs-path prefs-path
               :bench-mgr bench-mgr
               :task-controller task-controller
               :provider provider
               :providers providers
               :label (web-providers-label providers)))
         (server (start-http-server
                  port
                  (lambda (method path headers body)
                    (web-handle-request ctx method path headers body)))))
    (setf (web-viewer-context-server ctx) server)
    server))
