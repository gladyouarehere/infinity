(in-package :cl-user)

(defparameter +openrouter-default-model+ "deepseek/deepseek-v4.1-flash-1017")
(defparameter +openrouter-default-effort+ "low")
(defparameter +openrouter-efforts+ #("none" "minimal" "low" "medium" "high" "xhigh" "max"))

(defun dotenv-settings (path)
  (with-open-file (input path :if-does-not-exist nil :external-format :utf-8)
    (when input
      (let ((whitespace '(#\Space #\Tab #\Return)))
        (loop for raw = (read-line input nil)
              for line = (and raw (string-trim whitespace raw))
              for equals = (and line (position #\= line))
              while raw
              when (and equals (char/= (char line 0) #\#))
                collect
                (let* ((name (string-right-trim whitespace (subseq line 0 equals)))
                       (value (string-left-trim whitespace (subseq line (1+ equals))))
                       (length (length value)))
                  (when (and (>= length 2) (find (char value 0) "'\"")
                             (char= (char value 0) (char value (1- length))))
                    (setf value (subseq value 1 (1- length))))
                  (cons name value)) into settings
              finally (return (nreverse settings)))))))

(defun openrouter-settings (path)
  (let* ((settings (dotenv-settings path))
         (key (or (sb-ext:posix-getenv "OPENROUTER_API_KEY")
                  (cdr (assoc "OPENROUTER_API_KEY" settings :test #'string=))))
         (model (or (sb-ext:posix-getenv "OPENROUTER_MODEL")
                    (cdr (assoc "OPENROUTER_MODEL" settings :test #'string=))
                    +openrouter-default-model+)))
    (unless (and key (plusp (length key)))
      (error "Set OPENROUTER_API_KEY in .env or export it before starting Infinity."))
    (unless (every (lambda (ch) (<= 33 (char-code ch) 126)) key)
      (error "OPENROUTER_API_KEY must not contain spaces or control characters."))
    (when (zerop (length model))
      (error "OPENROUTER_MODEL is empty; set a model ID or remove the setting."))
    (values key model)))

(define-condition openrouter-error (simple-error) ())

(defstruct (worker-cancellation (:constructor make-worker-cancellation ()))
  (mutex (sb-thread:make-mutex :name "worker cancellation"))
  (cancelled nil)
  (processes '()))

(defvar *worker-cancellation* nil)
(defvar *evaluation-observer* nil)
(defvar *provider-usage* nil)
(defvar *observed-provider-start* nil)

(defun evaluation-event (kind &rest fields)
  (when *evaluation-observer*
    (funcall *evaluation-observer* (apply #'jobj "kind" kind fields))))

(defun elapsed-ms (start)
  (/ (* 1000 (- (get-internal-real-time) start)) (float internal-time-units-per-second 1d0)))

(define-condition worker-cancelled-error (openrouter-error) ())

(defun worker-cancelled-fail ()
  (error 'worker-cancelled-error :format-control "The worker was cancelled."))

(defun worker-cancelled-p (token)
  (and token
       (sb-thread:with-mutex ((worker-cancellation-mutex token))
         (worker-cancellation-cancelled token))))

(defun cancel-worker (token)
  "Mark TOKEN cancelled and kill its registered curl children without waiting for them.
The owning transport reaps each child in its own cleanup."
  (when token
    (let ((processes nil))
      (sb-thread:with-mutex ((worker-cancellation-mutex token))
        (unless (worker-cancellation-cancelled token)
          (setf (worker-cancellation-cancelled token) t
                processes (worker-cancellation-processes token)
                (worker-cancellation-processes token) nil)))
      ;; Killing here is what unblocks a transport parked in read-line/read-sequence.
      (dolist (process processes)
        (ignore-errors (sb-ext:process-kill process 9))))))

(defun register-worker-process (process)
  "Register PROCESS with the current worker; kill it at once if cancellation beat registration."
  (let ((token *worker-cancellation*) (cancelled nil))
    (when token
      (sb-thread:with-mutex ((worker-cancellation-mutex token))
        (if (worker-cancellation-cancelled token)
            (setf cancelled t)
            (push process (worker-cancellation-processes token)))))
    (when cancelled (ignore-errors (sb-ext:process-kill process 9)))
    process))

(defun unregister-worker-process (process)
  (let ((token *worker-cancellation*))
    (when token
      (sb-thread:with-mutex ((worker-cancellation-mutex token))
        (setf (worker-cancellation-processes token)
              (remove process (worker-cancellation-processes token)))))))


(defun openrouter-fail (message &rest args)
  (when (worker-cancelled-p *worker-cancellation*)
    (worker-cancelled-fail))
  (error 'openrouter-error :format-control message :format-arguments args))

(defun openrouter-model-options (json)
  (let* ((response (json-decode json))
         (models (and (hash-table-p response) (gethash "data" response))))
    (unless (and (vectorp models) (not (stringp models)) (plusp (length models)))
      (openrouter-fail "OpenRouter returned an empty or invalid model catalog."))
    (map 'vector
         (lambda (model)
           (let* ((id (gethash "id" model))
                  (name (gethash "name" model))
                  (reasoning (gethash "reasoning" model))
                  (efforts (and (hash-table-p reasoning) (gethash "supported_efforts" reasoning)))
                  (mandatory (and (hash-table-p reasoning) (eq (gethash "mandatory" reasoning) :true))))
             (unless (and (stringp id) (plusp (length id)))
               (openrouter-fail "OpenRouter returned an invalid model ID."))
             (jobj "id" id "name" (if (stringp name) name id)
                   "efforts" (remove-if-not
                              (lambda (effort)
                                (and (not (and mandatory (string= effort "none")))
                                     (or (eq efforts :null)
                                         (and (vectorp efforts) (find effort efforts :test #'equal)))))
                              +openrouter-efforts+))))
         models)))

(defun openrouter-models ()
  (let ((process (sb-ext:run-program
                  "curl" '("--disable" "--fail" "--silent" "--proto" "=https"
                           "--connect-timeout" "5" "--max-time" "10" "--max-filesize" "10485760"
                           "https://openrouter.ai/api/v1/models")
                  :search t :wait nil :output :stream :error nil :external-format :utf-8)))
    (unwind-protect
         (let ((json (with-output-to-string (output)
                       (let ((input (sb-ext:process-output process)) (buffer (make-string 8192)))
                         (loop for count = (read-sequence buffer input)
                               while (plusp count) do (write-string buffer output :end count))))))
           (sb-ext:process-wait process)
           (unless (eql (sb-ext:process-exit-code process) 0)
             (openrouter-fail "Could not fetch the OpenRouter model catalog."))
           (openrouter-model-options json))
      (sb-ext:process-close process))))

(defun openrouter-line (input)
  (let ((line (read-line input nil)))
    (and line (string-right-trim '(#\Return) line))))

(defun openrouter-status (input)
  (loop
    for line = (openrouter-line input)
    for space = (and line (position #\Space line))
    for status = (and space (>= space 5) (string= "HTTP/" line :end2 5)
                      (parse-integer line :start (1+ space) :junk-allowed t))
    do (unless status (openrouter-fail "No HTTP response from OpenRouter."))
       (loop for header = (openrouter-line input)
             do (unless header (openrouter-fail "Incomplete OpenRouter HTTP headers."))
             until (zerop (length header)))
    unless (<= 100 status 199) return status))

(defun openrouter-event-text (data)
  (let ((object (handler-case (json-decode data)
                  (error () (openrouter-fail "Invalid JSON in the OpenRouter stream.")))))
    (unless (hash-table-p object)
      (openrouter-fail "Invalid event in the OpenRouter stream."))
    (when (nth-value 1 (gethash "error" object))
      (openrouter-fail "OpenRouter reported an error during streaming."))
    (when (and *evaluation-observer* (hash-table-p (gethash "usage" object)))
      (setf *provider-usage* (gethash "usage" object)))
    (let ((choices (gethash "choices" object)))
      (unless (and (vectorp choices) (not (stringp choices)))
        (openrouter-fail "OpenRouter stream event has no choices array."))
      (when (plusp (length choices))
        (let ((choice (aref choices 0)))
          (unless (hash-table-p choice)
            (openrouter-fail "Invalid choice in the OpenRouter stream."))
          (let* ((reason (gethash "finish_reason" choice))
                 (delta (gethash "delta" choice))
                 (text (and (hash-table-p delta) (gethash "content" delta))))
            (when (member reason '("error" "length" "content_filter") :test #'equal)
              (openrouter-fail "OpenRouter stopped producing a reply (~A)." reason))
            (when (and (stringp text) (plusp (length text))) text)))))))

;; shortcut: one text choice; add tool-call decoding when tool schemas are sent.
(defun read-openrouter-response (input emit)
  (let ((status (openrouter-status input)) (data nil) (done nil) (saw-text nil))
    (unless (<= 200 status 299)
      (openrouter-fail "OpenRouter HTTP ~D~A." status
                       (case status
                         ((401 403) ": check OPENROUTER_API_KEY and its permissions")
                         (402 ": check your account credits")
                         (404 ": check OPENROUTER_MODEL")
                         (429 ": rate limited; try again later")
                         (otherwise ""))))
    (loop for line = (openrouter-line input) while line do
      (cond
        ((zerop (length line))
         (when data
           (when done (openrouter-fail "OpenRouter sent data after [DONE]."))
           (let ((event (if (rest data) (format nil "~{~A~^~%~}" (nreverse data)) (first data))))
             (setf data nil)
             (if (string= event "[DONE]")
                 (setf done t)
                 (let ((text (openrouter-event-text event)))
                   (when text
                     (setf saw-text t)
                     (funcall emit :text text)))))))
        ((and (>= (length line) 5) (string= "data:" line :end2 5))
         (push (subseq line (if (and (> (length line) 5) (char= (char line 5) #\Space)) 6 5))
               data))))
    (unless (and done (null data)) (openrouter-fail "OpenRouter stream ended without [DONE]."))
    (unless saw-text (openrouter-fail "OpenRouter returned no reply text."))))

(defun provider-transport (url key request emit &key (protocol "=https")
                                                   (connect-timeout 10) (max-time 120))
  "Run one curl request, owned by the worker that called it, and reap the child."
  (when *evaluation-observer* (setf *observed-provider-start* (get-internal-real-time)))
  (let* ((token *worker-cancellation*)
         (process
           (handler-case
               (sb-ext:run-program
                "curl" (list "--disable" "--config" "-" "--proto" protocol
                             "--silent" "--include" "--suppress-connect-headers" "--no-buffer"
                             "--connect-timeout" (format nil "~D" connect-timeout)
                             "--max-time" (format nil "~D" max-time)
                             url)
                :search t :wait nil :input :stream :output :stream :error nil
                :external-format :utf-8
                :environment (remove-if (lambda (entry)
                                          (and (>= (length entry) 19)
                                               (string= "OPENROUTER_API_KEY=" entry :end2 19)))
                                        (sb-ext:posix-environ)))
             (error () (openrouter-fail "Cannot start curl; install curl and check PATH.")))))
    (unwind-protect
         (progn
           (register-worker-process process)
           (when (worker-cancelled-p token) (worker-cancelled-fail))
           (flet ((emit* (kind value)
                    (unless (worker-cancelled-p token) (funcall emit kind value))))
             (handler-case
                 (progn
                   ;; curl reads both the header and the body from its private config pipe.
                   (handler-case
                       (with-open-stream (input (sb-ext:process-input process))
                         (format input "header = ~A~%header = ~A~%data-binary = ~A~%"
                                 (json-encode (concatenate 'string "Authorization: Bearer " key))
                                 (json-encode "Content-Type: application/json")
                                 (json-encode (json-encode request))))
                     (error () (openrouter-fail "Could not send the request to curl.")))
                   (handler-case (read-openrouter-response (sb-ext:process-output process) #'emit*)
                     (stream-error () (openrouter-fail "Could not read the OpenRouter stream.")))
                   (sb-ext:process-wait process)
                   (unless (eql (sb-ext:process-exit-code process) 0)
                     (openrouter-fail "OpenRouter connection failed (curl exit ~A)."
                                      (sb-ext:process-exit-code process)))
                   (when (worker-cancelled-p token) (worker-cancelled-fail))
                   (emit* :done nil))
               (error (condition)
                 (when (worker-cancelled-p token) (worker-cancelled-fail))
                 (error condition)))))
      (unregister-worker-process process)
      (when (sb-ext:process-alive-p process)
        (ignore-errors (sb-ext:process-kill process 9)))
      (sb-ext:process-wait process)
      (sb-ext:process-close process))))

(defun openrouter-transport (key request emit)
  (provider-transport "https://openrouter.ai/api/v1/chat/completions" key request emit))
