(in-package #:cl-user)

(defparameter +web-port+ (parse-integer (or (sb-ext:posix-getenv "INFINITY_PORT") "8080")))
(defparameter +web-directory+
  (merge-pathnames "../web/" (make-pathname :name nil :type nil :defaults *load-truename*)))

(defvar *web-generation* 0)

(defun watch-site (queue)
  (let ((watch (sb-ext:run-program
                "setpriv" '("--pdeathsig" "TERM" "inotifywait" "-mq" "-e" "close_write,moved_to,moved_from,delete"
                                "--format" "%w%f" "." "src/" "web/")
                :search t :wait nil :output :stream)))
    (sb-thread:make-thread
     (lambda ()
       (loop for path = (read-line (sb-ext:process-output watch) nil) while path do
         (cond ((member path '("web/index.html" "web/markdown-it.umd.min.js") :test #'equal)
                (incf *web-generation*))
               ((or (equal path "./boot.lisp")
                    (and (eql 0 (search "src/" path)) (equal "lisp" (pathname-type path))))
                (close-prompt-queue queue :reload)
                (return)))))
     :name "site file changes")
    watch))

(defstruct (prompt-queue (:constructor make-prompt-queue ()))
  (mutex (sb-thread:make-mutex :name "prompt queue"))
  (waitqueue (sb-thread:make-waitqueue :name "prompt queue"))
  (head nil)
  (tail nil)
  (closed nil))

(defun submit-prompt (queue session model text &optional (effort +openrouter-default-effort+)
                                                        (subagent-model model) (subagent-effort effort))
  (sb-thread:with-mutex ((prompt-queue-mutex queue))
    (unless (prompt-queue-closed queue)
      (let* ((prompt (accept-prompt session model text effort subagent-model subagent-effort))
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
    "message_id" "revision" "model" "reasoning" "subagent_model" "subagent_reasoning"
    "text" "status" "error"))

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

(defun web-public-event-p (event)
  (or (web-reply-ended-p event)
      (web-lifecycle-event-p event)
      (member (gethash "event" event) '("prompt.accepted" "assistant.delta") :test #'string=)))

(defun web-public-event (event)
  (web-public-copy event (jobj)))

(defun web-reply-event-p (event)
  (or (string= (gethash "event" event) "assistant.delta")
      (web-reply-ended-p event)
      (web-lifecycle-event-p event)))

(defun web-visible-events (session)
  (let ((events (session-events session))
        (terminals (make-hash-table :test 'equal))
        (rows (make-hash-table :test 'equal))
        (streams (make-hash-table :test 'equal))
        (visible nil))
    ;; A finished reply needs only its terminal record; its earlier deltas are never replayed.
    (loop for event across events
          when (web-reply-ended-p event)
            do (setf (gethash (gethash "message_id" event) terminals) event))
    (loop for event across events
          for name = (gethash "event" event)
          for id = (gethash "message_id" event)
          do (cond ((string= name "prompt.accepted")
                    (push (web-public-event event) visible))
                   ((web-reply-event-p event)
                    (let ((row (gethash id rows))
                          (terminal (gethash id terminals)))
                      (unless row
                        (setf row (web-public-copy (or terminal event) (jobj))
                              (gethash id rows) row)
                        (push row visible))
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

(defun web-session-state (session model)
  (json-encode
   (sb-thread:with-mutex ((session-mutex session))
     (jobj "session_id" (session-id session)
           "revision" *body-revision*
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

(defun web-accept-prompt (session queue default-model models headers body)
  (let ((type (cdr (assoc "content-type" headers :test #'string=))))
    (unless (and type (string-equal "application/json"
                                   (string-trim '(#\Space #\Tab)
                                                (subseq type 0 (position #\; type)))))
      (return-from web-accept-prompt
        (http-response 415 "application/json; charset=utf-8"
                       (json-encode (jobj "error" "Expected application/json"))))))
  (let* ((request (ignore-errors
                    (json-decode (sb-ext:octets-to-string body :external-format :utf-8))))
         (text (and (hash-table-p request) (gethash "text" request))))
    (unless (and (stringp text) (plusp (length (string-trim " " text))))
      (return-from web-accept-prompt
        (http-response 400 "application/json; charset=utf-8"
                       (json-encode (jobj "error" "Expected a non-empty text field")))))
    (flet ((selection (model-key effort-key fallback-model fallback-effort)
             (let* ((model (gethash model-key request fallback-model))
                    (entry (find model models :test #'equal :key (lambda (m) (gethash "id" m))))
                    (efforts (if entry (gethash "efforts" entry) +openrouter-efforts+))
                    (effort (gethash effort-key request (or (find fallback-effort efforts :test #'equal) :null))))
               (unless (or entry (equal model default-model))
                 (return-from web-accept-prompt
                   (http-response 400 "application/json; charset=utf-8"
                                  (json-encode (jobj "error" "Select a model from the OpenRouter catalog.")))))
               (unless (or (eq effort :null) (find effort efforts :test #'equal))
                 (return-from web-accept-prompt
                   (http-response 400 "application/json; charset=utf-8"
                                  (json-encode (jobj "error" "That reasoning level is not supported by the selected model.")))))
               (values model effort))))
      (multiple-value-bind (model effort)
          (selection "model" "reasoning" default-model +openrouter-default-effort+)
        (multiple-value-bind (subagent-model subagent-effort)
            (selection "subagent_model" "subagent_reasoning" model effort)
          (let ((prompt (submit-prompt queue session model text effort subagent-model subagent-effort)))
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
                                  "cursor" (gethash "id" prompt))))))))))

(defun start-web-viewer (session queue model &key (port +web-port+) (load-models #'openrouter-models))
  (let ((models nil) (catalog-lock (sb-thread:make-mutex :name "model catalog"))
        (catalog-load-lock (sb-thread:make-mutex :name "model catalog load")))
    (start-http-server port
      (lambda (method path headers body)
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
           (http-response 200 "application/json; charset=utf-8" (web-session-state session model)))
          ((and (string= method "GET") (string= "/api/events" path :end2 (position #\? path)))
           (web-events-response session path headers))
          ((and (string= method "GET") (string= path "/api/models"))
           (handler-case
               (let ((catalog
                       (sb-thread:with-mutex (catalog-load-lock)
                         (or (sb-thread:with-mutex (catalog-lock) models)
                             (let ((loaded (funcall load-models)))
                               (sb-thread:with-mutex (catalog-lock)
                                 (setf models loaded)))))))
                 (http-response
                  200 "application/json; charset=utf-8"
                  (json-encode (jobj "models" catalog "default_model" model
                                     "default_effort" +openrouter-default-effort+
                                     "efforts" +openrouter-efforts+))))
             (error ()
               (http-response 502 "application/json; charset=utf-8"
                              (json-encode (jobj "error" "Could not load OpenRouter models. Reload to try again."))))))
          ((and (string= method "POST") (string= path "/api/prompts"))
           (web-accept-prompt session queue model
                              (sb-thread:with-mutex (catalog-lock) models) headers body))
          ((string= method "GET")
           (http-response 404 "text/plain; charset=utf-8" "Not found"))
          (t (http-response 405 "text/plain; charset=utf-8" "Method not allowed")))))))

      ((member suite-id '("synthetic" "os-inventory" "filesystem" "office") :test #'string=)