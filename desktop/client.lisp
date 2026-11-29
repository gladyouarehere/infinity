(defpackage #:infinity-desktop
  (:use #:cl #:infinity-json))
(in-package #:infinity-desktop)

(defstruct (desktop-client (:constructor %make-desktop-client (endpoint notify)))
  endpoint notify
  (lock (sb-thread:make-mutex :name "desktop client"))
  stopped workers processes)

(defun make-desktop-client (endpoint notify)
  ;; The existing API trusts loopback; a remote harness must be reached via SSH.
  (let* ((prefix (find-if (lambda (p) (and (< (length p) (length endpoint))
                                         (string= p endpoint :end2 (length p))))
                          '("http://127.0.0.1:" "http://localhost:")))
         (port (and prefix (subseq endpoint (length prefix)))))
    (unless (and port (<= (length port) 5) (every (lambda (ch) (char<= #\0 ch #\9)) port)
                 (<= 1 (parse-integer port) 65535))
      (error "Expected a loopback URL such as http://127.0.0.1:8080 (use SSH for a remote harness).")))
  (%make-desktop-client endpoint notify))

(defun client-worker (client name function)
  (sb-thread:with-mutex ((desktop-client-lock client))
    (unless (desktop-client-stopped client)
      (push (sb-thread:make-thread
             (lambda ()
               (unwind-protect (funcall function)
                 (sb-thread:with-mutex ((desktop-client-lock client))
                   (setf (desktop-client-workers client)
                         (delete sb-thread:*current-thread* (desktop-client-workers client))))))
             :name name)
            (desktop-client-workers client)))))

(defun client-stopped-p (client)
  (sb-thread:with-mutex ((desktop-client-lock client))
    (desktop-client-stopped client)))

(defun client-curl (client path args input-p function)
  (let ((process
          (sb-thread:with-mutex ((desktop-client-lock client))
            (when (desktop-client-stopped client) (error "Client closed."))
            (let ((process (sb-ext:run-program
                            "curl" (append '("--disable" "--silent" "--globoff" "--noproxy" "*" "--proto" "=http"
                                             "--connect-timeout" "3")
                                           args (list (concatenate 'string (desktop-client-endpoint client) path)))
                            :search t :wait nil :input (when input-p :stream) :output :stream
                            :error nil :external-format :utf-8)))
              (push process (desktop-client-processes client))
              process))))
    (unwind-protect (funcall function process)
      (ignore-errors (when (sb-ext:process-alive-p process) (sb-ext:process-kill process 15)))
      (sb-ext:process-wait process)
      (sb-thread:with-mutex ((desktop-client-lock client))
        (setf (desktop-client-processes client) (delete process (desktop-client-processes client)))
        (sb-ext:process-close process)))))

(defun client-json (client method path &optional body)
  (client-curl client path
               (append (list "--fail-with-body" "--max-time" "20" "--request" method)
                       (when body '("--header" "Content-Type: application/json" "--data-binary" "@-")))
               body
               (lambda (process)
                 (when body
                   (with-open-stream (in (sb-ext:process-input process))
                     (write-string (json-encode body) in)))
                 (let ((text (uiop:slurp-stream-string (sb-ext:process-output process))))
                   (sb-ext:process-wait process)
                   (let* ((exit (sb-ext:process-exit-code process))
                          (value (ignore-errors (json-decode text)))
                          (detail (and (hash-table-p value) (gethash "error" value))))
                     (cond ((and (eql exit 0) (hash-table-p value)) value)
                           ((stringp detail) (error "~A" detail))
                           ((eql exit 0) (error "Harness returned an invalid JSON object."))
                           (t (error "Harness request failed (curl exit ~A)." exit))))))))

(defun client-request (client method path callback &optional body)
  (client-worker client "infinity-desktop-request"
                 (lambda ()
                   (multiple-value-bind (result failure)
                       (handler-case (client-json client method path body)
                         (error (condition) (values nil (princ-to-string condition))))
                     (unless (client-stopped-p client)
                       (funcall callback result failure))))))

(defun read-desktop-events (stream cursor emit)
  (let ((id nil) (data nil))
    (loop for raw = (read-line stream nil) while raw
          for line = (string-right-trim '(#\Return) raw) do
      (cond ((zerop (length line))
             (when data
               (unless (and id (<= 1 (length id) 19) (every (lambda (ch) (char<= #\0 ch #\9)) id))
                 (error "Harness sent an invalid event ID."))
               (let ((next (parse-integer id)))
                 (when (> next cursor)
                   (let ((event (json-decode (if (rest data) (format nil "~{~A~^~%~}" (nreverse data))
                                                 (first data)))))
                     (unless (and (hash-table-p event) (stringp (gethash "event" event))
                                  (eql next (gethash "id" event)))
                       (error "Harness sent an invalid event payload."))
                     (funcall emit event)
                     (setf cursor next)))))
             (setf id nil data nil))
            (t (let* ((colon (position #\: line))
                      (start (and colon (1+ colon)))
                      (value (and start (if (and (< start (length line)) (char= (char line start) #\Space))
                                            (1+ start) start))))
                 (cond ((and colon (string= line "id" :end1 colon)) (setf id (subseq line value)))
                       ((and colon (string= line "data" :end1 colon)) (push (subseq line value) data)))))))))

(defun start-desktop-client (client)
  (client-worker
   client "infinity-desktop-events"
   (lambda ()
     (let ((notify (desktop-client-notify client)))
       (loop until (client-stopped-p client) do
         (handler-case
             (let* ((snapshot (client-json client "GET" "/api/session"))
                    (cursor (gethash "cursor" snapshot))
                    (events (gethash "events" snapshot)))
               (unless (and (typep cursor '(integer 0)) (stringp (gethash "session_id" snapshot))
                            (vectorp events) (not (stringp events)))
                 (error "Harness returned an invalid session snapshot."))
               (funcall notify :snapshot snapshot)
               (funcall notify :status "Connected")
               (client-curl client (format nil "/api/events?after=~D" cursor)
                            '("--fail" "--no-buffer" "--speed-time" "35" "--speed-limit" "1") nil
                            (lambda (process)
                              (read-desktop-events (sb-ext:process-output process) cursor
                                                   (lambda (event) (funcall notify :event event)))))
               (unless (client-stopped-p client) (funcall notify :status "Disconnected; reconnecting")))
           (error (condition)
             (unless (client-stopped-p client)
               (funcall notify :status (format nil "Disconnected: ~A" condition)))))
         (unless (client-stopped-p client) (sleep 0.5)))))))

(defun stop-desktop-client (client)
  (let ((workers
          (sb-thread:with-mutex ((desktop-client-lock client))
            (setf (desktop-client-stopped client) t)
            (dolist (process (desktop-client-processes client))
              (ignore-errors (sb-ext:process-kill process 15)))
            (desktop-client-workers client))))
    (dolist (worker workers)
      (sb-thread:join-thread worker :default nil))))
