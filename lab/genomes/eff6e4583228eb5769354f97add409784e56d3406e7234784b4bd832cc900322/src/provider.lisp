(in-package :cl-user)

(defparameter +openrouter-default-model+ "deepseek/deepseek-v4.1-flash-1017")
(defparameter +openrouter-default-effort+ "low")
(defparameter +openrouter-efforts+ #("none" "minimal" "low" "medium" "high" "xhigh" "max" "ultra"))
(defparameter +openrouter-routings+ #("price" "throughput"))

(defun openrouter-provider-object (routing)
  "Normalize OpenRouter routing into a provider request object, or NIL."
  (cond
    ((and (stringp routing) (find routing +openrouter-routings+ :test #'equal))
     (jobj "sort" routing))
    ((hash-table-p routing)
     (let ((only (gethash "only" routing))
           (sort (gethash "sort" routing))
           (fallbacks (gethash "allow_fallbacks" routing :missing))
           (obj (jobj)))
       (when (and (vectorp only) (not (stringp only)) (plusp (length only))
                  (every (lambda (slug) (and (stringp slug) (plusp (length slug)))) only))
         (setf (gethash "only" obj) only
               (gethash "allow_fallbacks" obj)
               (if (member fallbacks '(:true :false)) fallbacks :false)))
       (when (and (stringp sort) (find sort +openrouter-routings+ :test #'equal))
         (setf (gethash "sort" obj) sort))
       (when (plusp (hash-table-count obj))
         obj)))))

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
(define-condition openrouter-empty-reply (openrouter-error) ())

(defstruct (worker-cancellation (:constructor make-worker-cancellation ()))
  (mutex (sb-thread:make-mutex :name "worker cancellation"))
  (cancelled nil)
  (processes '()))

(defvar *worker-cancellation* nil)
(defvar *evaluation-observer* nil)
(defvar *trace-provider-tool-arguments* nil)
(defvar *provider-response-metadata* nil)
(defvar *provider-usage* nil)
(defvar *usage-totals* (make-hash-table :test 'equal)
  "Provider usage summed since boot (calls, tokens, cost); infinity_lisp status reports it.")
(defvar *usage-totals-lock* (sb-thread:make-mutex :name "usage totals"))

(defun add-usage (totals usage)
  "Add one OpenRouter USAGE object to TOTALS: reported calls, prompt, cached, completion and reasoning tokens, cost."
  (let ((prompt-details (gethash "prompt_tokens_details" usage))
        (completion-details (gethash "completion_tokens_details" usage)))
    (flet ((bump (key value)
             (when (realp value) (setf (gethash key totals) (+ (gethash key totals 0) value)))))
      (bump "calls" 1)
      (bump "prompt_tokens" (gethash "prompt_tokens" usage))
      (bump "cached_tokens" (and (hash-table-p prompt-details) (gethash "cached_tokens" prompt-details)))
      (bump "completion_tokens" (gethash "completion_tokens" usage))
      (bump "reasoning_tokens" (and (hash-table-p completion-details)
                                    (gethash "reasoning_tokens" completion-details)))
      (bump "cost" (gethash "cost" usage)))
    totals))
(defvar *observed-provider-start* nil)
(defvar *observed-provider-first-progress-ms* nil)
(defvar *request-provider* nil)
(defvar *openrouter-model-tool-support* (make-hash-table :test 'equal))
(defvar *openrouter-model-tool-support-lock* (sb-thread:make-mutex :name "openrouter model tool support"))

(defun openrouter-model-supports-tools-p (model-id)
  "Return T unless the OpenRouter catalog explicitly reported no native tools support for MODEL-ID."
  (if (and (stringp model-id) (plusp (length model-id)))
      (sb-thread:with-mutex (*openrouter-model-tool-support-lock*)
        (not (eq :unsupported (gethash model-id *openrouter-model-tool-support*))))
      t))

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

(defun openrouter-error-message (input)
  "Return the bounded error.message of a JSON error body on INPUT, or NIL."
  (let* ((buf (make-string 16384))
         (end (ignore-errors (read-sequence buf input)))
         (obj (and end (ignore-errors (json-decode (subseq buf 0 end)))))
         (err (and (hash-table-p obj) (gethash "error" obj)))
         (msg (and (hash-table-p err) (gethash "message" err))))
    (and (stringp msg) (plusp (length msg))
         (subseq msg 0 (min 500 (length msg))))))

(defparameter +provider-secret-env-prefixes+
  '("OPENROUTER_API_KEY="))

(defun provider-child-environment ()
  "Strip provider credentials from child process environments."
  (remove-if (lambda (entry)
               (some (lambda (prefix)
                       (and (>= (length entry) (length prefix))
                            (string= prefix entry :end2 (length prefix))))
                     +provider-secret-env-prefixes+))
             (sb-ext:posix-environ)))

(defun provider-display-name (provider)
  (cond ((string= provider "openrouter") "OpenRouter")
        ((string= provider "agy") "Antigravity")
        ((string= provider "claude") "Claude")
        ((string= provider "codex") "Codex")
        (t (or provider "OpenRouter"))))

(defun selected-provider (dotenv-path)
  "Read explicit INFINITY_PROVIDER from environment or .env, or NIL for auto-detect."
  (let* ((settings (dotenv-settings dotenv-path))
         (raw (or (sb-ext:posix-getenv "INFINITY_PROVIDER")
                  (cdr (assoc "INFINITY_PROVIDER" settings :test #'string=)))))
    (when (and raw (plusp (length raw)))
      (unless (member raw '("openrouter" "agy" "codex" "claude") :test #'string=)
        (error "Unknown INFINITY_PROVIDER ~S; expected openrouter, agy, codex, or claude." raw))
      raw)))

(defun openrouter-configured-p (dotenv-path)
  (let* ((settings (dotenv-settings dotenv-path))
         (key (or (sb-ext:posix-getenv "OPENROUTER_API_KEY")
                  (cdr (assoc "OPENROUTER_API_KEY" settings :test #'string=)))))
    (and (stringp key) (plusp (length key)))))

(defun openrouter-model-options (json)
  (let* ((response (json-decode json))
         (models (and (hash-table-p response) (gethash "data" response))))
    (unless (and (vectorp models) (not (stringp models)) (plusp (length models)))
      (openrouter-fail "OpenRouter returned an empty or invalid model catalog."))
    (map 'vector
         (lambda (model)
           (unless (hash-table-p model)
             (openrouter-fail "OpenRouter returned an invalid model entry."))
           (let* ((id (gethash "id" model))
                  (name (gethash "name" model))
                  (reasoning (gethash "reasoning" model))
                  (efforts (and (hash-table-p reasoning) (gethash "supported_efforts" reasoning)))
                  (mandatory (and (hash-table-p reasoning) (eq (gethash "mandatory" reasoning) :true)))
                  (pricing (gethash "pricing" model))
                  (prompt-price (and (hash-table-p pricing) (gethash "prompt" pricing)))
                  (completion-price (and (hash-table-p pricing) (gethash "completion" pricing)))
                  (context-length (gethash "context_length" model))
                  (created (gethash "created" model))
                  (tps (or (gethash "tokens_per_second" model) (gethash "throughput" model)))
                  (supported-params (gethash "supported_parameters" model)))
             (unless (and (stringp id) (plusp (length id)))
               (openrouter-fail "OpenRouter returned an invalid model ID."))
             (when (and (vectorp supported-params) (not (stringp supported-params)))
               (sb-thread:with-mutex (*openrouter-model-tool-support-lock*)
                 (setf (gethash id *openrouter-model-tool-support*)
                       (if (find "tools" supported-params :test #'equal)
                           :supported
                           :unsupported))))
             (let ((entry
                     (jobj "provider" "openrouter" "id" id "name" (if (stringp name) name id)
                           "efforts" (remove-if-not
                                      (lambda (effort)
                                        (and (not (and mandatory (string= effort "none")))
                                             (or (eq efforts :null)
                                                 (and (vectorp efforts) (find effort efforts :test #'equal)))))
                                      +openrouter-efforts+))))
               (when (or (stringp prompt-price) (numberp prompt-price)
                         (stringp completion-price) (numberp completion-price))
                 (setf (gethash "pricing" entry)
                       (jobj "prompt" (if (or (stringp prompt-price) (numberp prompt-price)) prompt-price :null)
                             "completion" (if (or (stringp completion-price) (numberp completion-price)) completion-price :null))))
               (when (integerp context-length)
                 (setf (gethash "context_length" entry) context-length))
               (when (integerp created)
                 (setf (gethash "created" entry) created))
               (when (and (numberp tps) (plusp tps))
                 (setf (gethash "tokens_per_second" entry) tps))
               entry)))
         models)))

(defun openrouter-models ()
  (let ((process (sb-ext:run-program
                  "curl" '("--disable" "--fail" "--silent" "--proto" "=https"
                           "--connect-timeout" "5" "--max-time" "10" "--max-filesize" "10485760"
                           "https://openrouter.ai/api/v1/models")
                  :search t :wait nil :output :stream :error nil :external-format :utf-8
                  :environment (provider-child-environment))))
    (unwind-protect
         (let ((json (with-output-to-string (output)
                       (let ((input (sb-ext:process-output process)) (buffer (make-string 8192)))
                         (loop for count = (read-sequence buffer input)
                               while (plusp count) do (write-string buffer output :end count))))))
           (sb-ext:process-wait process)
           (unless (eql (sb-ext:process-exit-code process) 0)
             (openrouter-fail "Could not fetch the OpenRouter model catalog."))
           (openrouter-model-options json))
      (when (sb-ext:process-alive-p process)
        (ignore-errors (sb-ext:process-kill process 9)))
      (sb-ext:process-wait process)
      (sb-ext:process-close process))))

(defun openrouter-valid-model-id-p (id)
  (and (stringp id)
       (<= 1 (length id) 256)
       (find #\/ id)
       (not (search ".." id))
       (char/= #\/ (char id 0))
       (char/= #\/ (char id (1- (length id))))
       (every (lambda (ch)
                (or (alphanumericp ch) (find ch "._:/-")))
              id)))

(defun openrouter-parse-nonnegative-number (raw)
  (cond
    ((and (numberp raw) (>= raw 0)) (float raw 1d0))
    ((and (stringp raw) (plusp (length raw))
          (every (lambda (ch) (find ch "0123456789.-eE")) raw))
     (let ((parsed (ignore-errors (json-decode raw))))
       (when (and (numberp parsed) (>= parsed 0))
         (float parsed 1d0))))
    (t nil)))

(defun openrouter-endpoint-pricing-per-m (endpoint)
  (let ((pricing (and (hash-table-p endpoint) (gethash "pricing" endpoint))))
    (when (hash-table-p pricing)
      (let ((prompt (openrouter-parse-nonnegative-number (gethash "prompt" pricing)))
            (completion (openrouter-parse-nonnegative-number (gethash "completion" pricing))))
        (when (and prompt completion)
          (values (* prompt 1000000d0) (* completion 1000000d0)))))))

(defun openrouter-endpoint-throughput (endpoint)
  (let ((raw (and (hash-table-p endpoint) (gethash "throughput_last_30m" endpoint))))
    (cond
      ((and (numberp raw) (plusp raw)) (float raw 1d0))
      ((hash-table-p raw)
       (let ((p50 (or (gethash "p50" raw) (gethash "median" raw) (gethash "avg" raw))))
         (when (and (numberp p50) (plusp p50)) (float p50 1d0))))
      (t nil))))

(defun openrouter-endpoint-name (endpoint)
  (let ((name (or (gethash "provider_name" endpoint)
                  (gethash "name" endpoint)
                  (gethash "tag" endpoint))))
    (when (and (stringp name) (plusp (length name))) name)))

(defun openrouter-routing-summary (json)
  (let* ((response (json-decode json))
         (data (and (hash-table-p response) (gethash "data" response)))
         (raw-endpoints (and (hash-table-p data) (gethash "endpoints" data)))
         (all (if (and (vectorp raw-endpoints) (not (stringp raw-endpoints)))
                  (loop for ep across raw-endpoints when (hash-table-p ep) collect ep)
                  nil))
         (healthy (remove-if-not (lambda (ep)
                                   (let ((st (gethash "status" ep)))
                                     (or (null st) (eq st :null) (eql st 0))))
                                 all))
         (candidates (or healthy all))
         (priced '())
         (cheapest nil)
         (cheapest-total nil)
         (cheapest-prompt nil)
         (cheapest-completion nil)
         (fastest nil)
         (fastest-tps nil))
    (dolist (ep candidates)
      (multiple-value-bind (prompt completion) (openrouter-endpoint-pricing-per-m ep)
        (when (and prompt completion)
          (let ((total (+ prompt completion)))
            (push (list ep prompt completion) priced)
            (when (or (null cheapest)
                      (< total cheapest-total)
                      (and (= total cheapest-total) (< prompt cheapest-prompt))
                      (and (= total cheapest-total) (= prompt cheapest-prompt)
                           (< completion cheapest-completion)))
              (setf cheapest ep
                    cheapest-total total
                    cheapest-prompt prompt
                    cheapest-completion completion)))))
      (let ((tps (openrouter-endpoint-throughput ep)))
        (when (and tps (or (null fastest) (> tps fastest-tps)))
          (setf fastest ep fastest-tps tps))))
    (let ((balanced-obj (jobj "pricing_available" :false))
          (price-obj (jobj "endpoint" :null "throughput" :null "pricing_available" :false))
          (throughput-obj (jobj "endpoint" :null "throughput" :null "pricing_available" :false)))
      (when priced
        (setf (gethash "pricing_available" balanced-obj) :true
              (gethash "prompt_min" balanced-obj) (reduce #'min priced :key #'second)
              (gethash "prompt_max" balanced-obj) (reduce #'max priced :key #'second)
              (gethash "completion_min" balanced-obj) (reduce #'min priced :key #'third)
              (gethash "completion_max" balanced-obj) (reduce #'max priced :key #'third)))
      (when cheapest
        (let ((tps (openrouter-endpoint-throughput cheapest)))
          (setf (gethash "endpoint" price-obj) (or (openrouter-endpoint-name cheapest) :null)
                (gethash "throughput" price-obj) (or tps :null)
                (gethash "prompt" price-obj) cheapest-prompt
                (gethash "completion" price-obj) cheapest-completion
                (gethash "pricing_available" price-obj) :true)))
      (when fastest
        (setf (gethash "endpoint" throughput-obj) (or (openrouter-endpoint-name fastest) :null)
              (gethash "throughput" throughput-obj) fastest-tps)
        (multiple-value-bind (prompt completion) (openrouter-endpoint-pricing-per-m fastest)
          (when (and prompt completion)
            (setf (gethash "prompt" throughput-obj) prompt
                  (gethash "completion" throughput-obj) completion
                  (gethash "pricing_available" throughput-obj) :true))))
      (jobj "endpoint_count" (length candidates)
            "balanced" balanced-obj
            "price" price-obj
            "throughput" throughput-obj))))

(defun openrouter-model-routing (model-id &optional api-key)
  (unless (openrouter-valid-model-id-p model-id)
    (openrouter-fail "Invalid OpenRouter model ID."))
  (let* ((url (format nil "https://openrouter.ai/api/v1/models/~A/endpoints" model-id))
         (args (append '("--disable" "--fail" "--silent" "--proto" "=https"
                         "--connect-timeout" "5" "--max-time" "10" "--max-filesize" "2097152")
                       (when (and (stringp api-key) (plusp (length api-key)))
                         '("--config" "-"))
                       (list url)))
         (process (sb-ext:run-program
                   "curl" args
                   :search t :wait nil
                   :input (if (and (stringp api-key) (plusp (length api-key))) :stream nil)
                   :output :stream :error nil :external-format :utf-8
                   :environment (provider-child-environment))))
    (unwind-protect
         (progn
           (when (and (stringp api-key) (plusp (length api-key)))
             (with-open-stream (in (sb-ext:process-input process))
               (format in "header = ~A~%"
                       (json-encode (concatenate 'string "Authorization: Bearer " api-key)))))
           (let ((json (with-output-to-string (output)
                         (let ((input (sb-ext:process-output process)) (buffer (make-string 8192)))
                           (loop for count = (read-sequence buffer input)
                                 while (plusp count) do (write-string buffer output :end count))))))
             (sb-ext:process-wait process)
             (unless (eql (sb-ext:process-exit-code process) 0)
               (openrouter-fail "Could not fetch OpenRouter endpoints for ~A." model-id))
             (openrouter-routing-summary json)))
      (when (sb-ext:process-alive-p process)
        (ignore-errors (sb-ext:process-kill process 9)))
      (sb-ext:process-wait process)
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

(defstruct (openrouter-tool-call-acc (:conc-name ortc-))
  seq
  index
  id
  (type "function")
  (name (make-string-output-stream))
  (arguments (make-string-output-stream))
  (extras (make-hash-table :test 'equal)))

(defstruct (openrouter-stream-state (:conc-name orss-))
  (saw-text nil)
  (finish-reason nil)
  (tool-call-seq 0)
  (tool-calls nil)
  (tool-calls-by-index (make-hash-table :test 'eql))
  (last-tool-call nil)
  (reasoning-details nil)
  (reasoning-field-name nil)
  (reasoning-text (make-string-output-stream)))

(defun openrouter-copy-json-object (table)
  (let ((copy (jobj)))
    (maphash (lambda (k v) (setf (gethash k copy) v)) table)
    copy))

(defun openrouter-merge-tool-call-delta (state tc)
  (unless (hash-table-p tc)
    (openrouter-fail "Invalid tool call delta in the OpenRouter stream."))
  (let* ((raw-idx (gethash "index" tc))
         (idx (when (integerp raw-idx) raw-idx))
         (raw-id (gethash "id" tc))
         (id (when (and (stringp raw-id) (plusp (length raw-id))) raw-id))
         (raw-type (gethash "type" tc))
         (type (when (and (stringp raw-type) (plusp (length raw-type))) raw-type))
         (fn (gethash "function" tc))
         (slot nil))
    (when *trace-provider-tool-arguments*
      (evaluation-event "tool_call_delta"
                        "index" (gethash "index" tc :null)
                        "id" (gethash "id" tc :null)
                        "name" (if (hash-table-p fn) (gethash "name" fn :null) :null)
                        "arguments" (if (hash-table-p fn) (gethash "arguments" fn :null) :null)))
    (flet ((new-slot (slot-idx)
             (let ((s (make-openrouter-tool-call-acc
                       :seq (prog1 (orss-tool-call-seq state)
                              (incf (orss-tool-call-seq state)))
                       :index slot-idx)))
               (push s (orss-tool-calls state))
               s)))
      (cond
        (idx
         (let ((existing (gethash idx (orss-tool-calls-by-index state))))
           (cond
             ((and existing id (ortc-id existing) (not (string= id (ortc-id existing))))
              (setf slot (new-slot idx)
                    (gethash idx (orss-tool-calls-by-index state)) slot))
             (existing
              (setf slot existing))
             (t
              (setf slot (new-slot idx)
                    (gethash idx (orss-tool-calls-by-index state)) slot)))))
        (t
         (let ((last (orss-last-tool-call state)))
           (if (and id (or (null last)
                           (and (ortc-id last) (not (string= id (ortc-id last))))))
               (setf slot (new-slot nil))
               (setf slot (or last (new-slot nil))))))))
    (setf (orss-last-tool-call state) slot)
    (when (and id (null (ortc-id slot)))
      (setf (ortc-id slot) id))
    (when type
      (setf (ortc-type slot) type))
    (when (hash-table-p fn)
      (let ((name (gethash "name" fn))
            (args (gethash "arguments" fn)))
        (when (and (stringp name) (plusp (length name)))
          (write-string name (ortc-name slot)))
        (when (stringp args)
          (write-string args (ortc-arguments slot)))))
    (maphash (lambda (k v)
               (unless (or (member k '("index" "id" "type" "function") :test #'equal)
                           (eq v :null))
                 (setf (gethash k (ortc-extras slot)) v)))
             tc)))

(defun openrouter-merge-reasoning-detail (state item)
  (when (hash-table-p item)
    (let* ((rtype (gethash "type" item))
           (raw-idx (gethash "index" item))
           (ridx (when (integerp raw-idx) raw-idx))
           (raw-id (gethash "id" item))
           (rid (when (and (stringp raw-id) (plusp (length raw-id))) raw-id)))
      (cond
        ((member rtype '("reasoning.text" "reasoning.summary") :test #'equal)
         (let ((target
                 (find-if
                  (lambda (block)
                    (let* ((btype (gethash "type" block))
                           (b-raw-idx (gethash "index" block))
                           (bidx (when (integerp b-raw-idx) b-raw-idx))
                           (b-raw-id (gethash "id" block))
                           (bid (when (and (stringp b-raw-id) (plusp (length b-raw-id))) b-raw-id)))
                      (and (equal btype rtype)
                           (eql bidx ridx)
                           (cond
                             ((and bid rid) (string= bid rid))
                             ((or (and (null bid) (null rid))
                                  (not (null ridx)))
                              t)
                             (t nil)))))
                  (orss-reasoning-details state))))
           (if target
               (maphash
                (lambda (k v)
                  (cond
                    ((member k '("text" "summary") :test #'equal)
                     (when (and (stringp v) (plusp (length v)))
                       (let ((old (gethash k target)))
                         (setf (gethash k target)
                               (concatenate 'string (if (stringp old) old "") v)))))
                    ((string= k "signature")
                     (when (and (stringp v) (plusp (length v)))
                       (let ((old (gethash k target)))
                         (cond
                           ((or (null old) (eq old :null) (equal old ""))
                            (setf (gethash k target) v))
                           ((and (stringp old) (not (string= old v)))
                            (setf (gethash k target) (concatenate 'string old v)))))))
                    ((and (not (eq v :null))
                          (not (and (stringp v) (zerop (length v)))))
                     (setf (gethash k target) v))))
                item)
               (push (openrouter-copy-json-object item) (orss-reasoning-details state)))))
        (t
         (let* ((latest (first (orss-reasoning-details state)))
                (can-merge
                  (and latest
                       (equal (gethash "type" latest) rtype)
                       (eql (let ((v (gethash "index" latest))) (when (integerp v) v)) ridx)
                       (equal (let ((v (gethash "id" latest)))
                                (when (and (stringp v) (plusp (length v))) v))
                              rid)
                       (let ((old-data (gethash "data" latest))
                             (new-data (gethash "data" item)))
                         (and (or (null old-data) (eq old-data :null) (equal old-data ""))
                              (stringp new-data) (plusp (length new-data)))))))
           (if can-merge
               (maphash (lambda (k v)
                          (unless (eq v :null)
                            (setf (gethash k latest) v)))
                        item)
               (push (openrouter-copy-json-object item) (orss-reasoning-details state)))))))))

(defun openrouter-process-event (state data emit)
  (let ((object (handler-case (json-decode data)
                  (error () (openrouter-fail "Invalid JSON in the OpenRouter stream.")))))
    (unless (hash-table-p object)
      (openrouter-fail "Invalid event in the OpenRouter stream."))
    (let ((err (gethash "error" object)))
      (when (and err (not (eq err :null)))
        (openrouter-fail "OpenRouter reported an error during streaming~@[ (~A)~]."
                         (let ((msg (and (hash-table-p err) (gethash "message" err))))
                           (and (stringp msg) (plusp (length msg)) (subseq msg 0 (min 500 (length msg))))))))
    (let ((usage (gethash "usage" object)))
      (when (hash-table-p usage)
        (when *evaluation-observer* (setf *provider-usage* usage))
        (funcall emit :usage (jobj "usage" usage
                                   "id" (gethash "id" object :null)
                                   "provider" (gethash "provider" object :null)))))
    (when (and *evaluation-observer* *provider-response-metadata*)
      (loop for key in '("id" "provider")
            for value = (gethash key object)
            when (and (stringp value) (plusp (length value)))
              do (setf (gethash key *provider-response-metadata*) value)))
    (let ((choices (gethash "choices" object)))
      (unless (and (vectorp choices) (not (stringp choices)))
        (openrouter-fail "OpenRouter stream event has no choices array."))
      (when (plusp (length choices))
        (let ((choice (aref choices 0)))
          (unless (hash-table-p choice)
            (openrouter-fail "Invalid choice in the OpenRouter stream."))
          (let* ((reason (gethash "finish_reason" choice))
                 (delta (gethash "delta" choice))
                 (text (and (hash-table-p delta) (gethash "content" delta)))
                 (tool-calls (and (hash-table-p delta) (gethash "tool_calls" delta)))
                 (r-details (and (hash-table-p delta) (gethash "reasoning_details" delta)))
                 (r-content (and (hash-table-p delta) (gethash "reasoning_content" delta)))
                 (r-plain (and (hash-table-p delta) (gethash "reasoning" delta)))
                 (emitted-text nil)
                 (saw-non-text nil))
            (when (member reason '("error" "length" "content_filter") :test #'equal)
              (openrouter-fail "OpenRouter stopped producing a reply (~A)." reason))
            (when (and (stringp reason) (plusp (length reason)))
              (setf (orss-finish-reason state) reason))
            (when (and (vectorp r-details) (not (stringp r-details)) (plusp (length r-details)))
              (setf saw-non-text t)
              (loop for item across r-details do
                (openrouter-merge-reasoning-detail state item)))
            (cond
              ((and (stringp r-content) (plusp (length r-content)))
               (setf saw-non-text t)
               (unless (orss-reasoning-field-name state)
                 (setf (orss-reasoning-field-name state) "reasoning_content"))
               (write-string r-content (orss-reasoning-text state)))
              ((and (stringp r-plain) (plusp (length r-plain)))
               (setf saw-non-text t)
               (unless (orss-reasoning-field-name state)
                 (setf (orss-reasoning-field-name state) "reasoning"))
               (write-string r-plain (orss-reasoning-text state))))
            (when (and (vectorp tool-calls) (not (stringp tool-calls)) (plusp (length tool-calls)))
              (setf saw-non-text t)
              (loop for tc across tool-calls do
                (openrouter-merge-tool-call-delta state tc)))
            (when (and (stringp text) (plusp (length text)))
              (setf (orss-saw-text state) t
                    emitted-text t)
              (funcall emit :text text))
            (when (and saw-non-text (not emitted-text))
              (funcall emit :progress nil))))))))

(defun openrouter-finalize-tool-calls (state)
  (let* ((slots (copy-list (orss-tool-calls state)))
         (sorted (sort slots
                       (lambda (a b)
                         (let ((ia (or (ortc-index a) most-positive-fixnum))
                               (ib (or (ortc-index b) most-positive-fixnum)))
                           (if (= ia ib)
                               (< (ortc-seq a) (ortc-seq b))
                               (< ia ib)))))))
    (map 'vector
         (lambda (slot)
           (let ((id (ortc-id slot))
                 (name (get-output-stream-string (ortc-name slot)))
                 (args (get-output-stream-string (ortc-arguments slot))))
             (unless (and (stringp id) (plusp (length id)))
               (openrouter-fail "OpenRouter returned a tool call without an ID."))
             (unless (plusp (length name))
               (openrouter-fail "OpenRouter returned a tool call without a function name."))
             (when *trace-provider-tool-arguments*
               (evaluation-event "tool_call_arguments" "id" id "name" name "arguments" args))
             (let ((obj (jobj "id" id
                              "type" (or (ortc-type slot) "function")
                              "function" (jobj "name" name "arguments" args))))
               (maphash (lambda (k v) (setf (gethash k obj) v)) (ortc-extras slot))
               obj)))
         sorted)))

(defun read-openrouter-response (input emit)
  (let ((status (openrouter-status input))
        (data nil)
        (done nil)
        (state (make-openrouter-stream-state)))
    (unless (<= 200 status 299)
      (openrouter-fail "OpenRouter HTTP ~D~A~@[ (~A)~]." status
                       (case status
                         ((401 403) ": check OPENROUTER_API_KEY and its permissions")
                         (402 ": check your account credits")
                         (404 ": check OPENROUTER_MODEL")
                         (429 ": rate limited; try again later")
                         (otherwise ""))
                       ;; Auth failures keep the body private; others name the provider's reason.
                       (unless (member status '(401 403)) (openrouter-error-message input))))
    (loop for line = (openrouter-line input) while line do
      (cond
        ((zerop (length line))
         (when data
           (when done (openrouter-fail "OpenRouter sent data after [DONE]."))
           (let ((event (if (rest data) (format nil "~{~A~^~%~}" (nreverse data)) (first data))))
             (setf data nil)
             (if (string= event "[DONE]")
                 (setf done t)
                 (openrouter-process-event state event emit)))))
        ((and (>= (length line) 5) (string= "data:" line :end2 5))
         (push (subseq line (if (and (> (length line) 5) (char= (char line 5) #\Space)) 6 5))
               data))))
    (unless (and done (null data)) (openrouter-fail "OpenRouter stream ended without [DONE]."))
    (let* ((tool-calls (when (orss-tool-calls state)
                         (openrouter-finalize-tool-calls state)))
           (has-calls (and tool-calls (plusp (length tool-calls)))))
      (when (or (and (equal (orss-finish-reason state) "tool_calls") (not has-calls))
                (and (not (orss-saw-text state)) (not has-calls)))
        (error 'openrouter-empty-reply :format-control "OpenRouter returned no reply text."))
      (let ((r-details (orss-reasoning-details state))
            (r-text (get-output-stream-string (orss-reasoning-text state))))
        (cond
          (r-details
           (funcall emit :reasoning-details (coerce (nreverse r-details) 'vector)))
          ((and (plusp (length r-text)) (orss-reasoning-field-name state))
           (funcall emit :reasoning (cons (orss-reasoning-field-name state) r-text)))))
      (when has-calls
        (funcall emit :tool-calls tool-calls)))))

(defun provider-transport-once (url key request emit protocol connect-timeout max-time)
  "Run one curl request, owned by the worker that called it, and reap the child."
  (when *evaluation-observer*
    (setf *observed-provider-start* (get-internal-real-time)
          *observed-provider-first-progress-ms* nil)
    (when *provider-response-metadata* (clrhash *provider-response-metadata*)))
  (let ((token *worker-cancellation*))
    (when (worker-cancelled-p token) (worker-cancelled-fail))
    (let ((process
            (handler-case
                (sb-ext:run-program
                 "curl" (list "--disable" "--config" "-" "--proto" protocol
                              "--silent" "--include" "--suppress-connect-headers" "--no-buffer"
                              "--connect-timeout" (format nil "~D" connect-timeout)
                              "--max-time" (format nil "~D" max-time)
                              url)
                 :search t :wait nil :input :stream :output :stream :error nil
                 :external-format :utf-8
                 :environment (provider-child-environment))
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
        (sb-ext:process-close process)))))

(defun provider-transport (url key request emit &key (protocol "=https")
                                                   (connect-timeout 10) (max-time 120))
  (flet ((attempt () (provider-transport-once url key request emit protocol connect-timeout max-time)))
    (handler-case (attempt)
      (openrouter-empty-reply ()
        (handler-case (attempt)
          (openrouter-empty-reply ()
            (openrouter-fail "OpenRouter returned no reply text on two consecutive attempts.")))))))

(defun openrouter-transport (key request emit)
  (provider-transport "https://openrouter.ai/api/v1/chat/completions" key request emit))
