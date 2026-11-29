(in-package :cl-user)

(defvar *cli-cwd* nil)
(defvar *cli-subagent-p* nil)
(defvar *cli-cwd-lock* (sb-thread:make-mutex :name "cli cwd"))
(defvar *cli-registry-lock* (sb-thread:make-mutex :name "cli registry"))
(defvar *cli-daemons* nil)
(defvar *cli-shutdown-hooks* nil)

(defun find-in-path (name &optional (path (sb-ext:posix-getenv "PATH")))
  "Return an absolute executable filename usable after changing the child's cwd."
  (cond
    ((not (and (stringp name) (plusp (length name)))) nil)
    ((find #\/ name)
     (when (ignore-errors
             (and (sb-posix:s-isreg (sb-posix:stat-mode (sb-posix:stat name)))
                  (zerop (sb-posix:access name sb-posix:x-ok))))
       (if (char= (char name 0) #\/)
           name
           (format nil "~A/~A" (sb-posix:getcwd) name))))
    (path
     (loop for start = 0 then (1+ end)
           for end = (position #\: path :start start)
           for directory = (subseq path start end)
           for candidate = (format nil "~A/~A" (if (string= directory "") "." directory) name)
           when (ignore-errors
                  (and (sb-posix:s-isreg (sb-posix:stat-mode (sb-posix:stat candidate)))
                       (zerop (sb-posix:access candidate sb-posix:x-ok))))
             return (if (char= (char candidate 0) #\/) candidate
                        (format nil "~A/~A" (sb-posix:getcwd) candidate))
           while end))))

(defun cli-command-parts (spec)
  (let ((parts (if (functionp spec) (funcall spec) spec)))
    (if (stringp parts) (list parts) parts)))

(defun cli-command-available-p (spec)
  (let ((parts (cli-command-parts spec)))
    (and (consp parts) (not (null (find-in-path (first parts)))))))

(defun call-with-cli-directory (function)
  "Provide a private empty working directory for the lifetime of a worker group."
  (let ((directory (sb-posix:mkdtemp "/tmp/infinity-cli-cwd.XXXXXX")))
    (unwind-protect (funcall function directory)
      (ignore-errors (sb-posix:rmdir directory)))))

(defun ensure-cli-cwd ()
  "Return a shared private empty directory used as cwd for CLI subprocesses."
  (sb-thread:with-mutex (*cli-cwd-lock*)
    (unless (and *cli-cwd*
                 (ignore-errors
                   (sb-posix:s-isdir (sb-posix:stat-mode (sb-posix:stat *cli-cwd*)))))
      (setf *cli-cwd* (sb-posix:mkdtemp "/tmp/infinity-cli-cwd.XXXXXX")))
    *cli-cwd*))

(defun cli-cwd-pathname ()
  (pathname (concatenate 'string (ensure-cli-cwd) "/")))

(defun register-cli-daemon (daemon)
  (sb-thread:with-mutex (*cli-registry-lock*)
    (pushnew daemon *cli-daemons* :test #'eq))
  daemon)

(defun register-cli-shutdown-hook (fn)
  (sb-thread:with-mutex (*cli-registry-lock*)
    (pushnew fn *cli-shutdown-hooks* :test #'eq))
  fn)

(defun format-cli-conversation (messages)
  "Return system instructions and the user-facing prompt as two values."
  (let (systems turns)
    (map nil (lambda (message)
               (let ((role (gethash "role" message))
                     (content (gethash "content" message)))
                 (check-type content string)
                 (cond ((equal role "system") (push content systems))
                       ((member role '("user" "assistant") :test #'equal)
                        (push message turns))
                       (t (error "Unsupported CLI conversation role.")))))
         messages)
    (unless (and turns (equal "user" (gethash "role" (first turns))))
      (error "CLI conversation must end with a user message."))
    (let ((current (gethash "content" (pop turns))))
      (values (format nil "~{~A~^~%~%~}" (nreverse systems))
              (if turns
                  (with-output-to-string (out)
                    (format out "[Prior conversation]~%")
                    (dolist (message (nreverse turns))
                      (format out "~A: ~A~%" (string-capitalize (gethash "role" message))
                              (gethash "content" message)))
                    (format out "~%[Current message]~%~A" current))
                  current)))))

(defstruct (rpc-waiter (:constructor make-rpc-waiter ()))
  (mutex (sb-thread:make-mutex :name "rpc waiter"))
  (waitqueue (sb-thread:make-waitqueue :name "rpc waiter"))
  (done nil)
  (result nil)
  (error nil))

(defstruct cli-rpc-daemon
  (name "cli" :type string)
  command
  on-init
  on-server-request
  on-notification
  (start-lock (sb-thread:make-mutex :name "cli rpc start"))
  (lock (sb-thread:make-mutex :name "cli rpc state"))
  (write-lock (sb-thread:make-mutex :name "cli rpc write"))
  (process nil)
  (reader-thread nil)
  (stderr-thread nil)
  (stderr-lines nil)
  (next-id 0)
  (pending (make-hash-table :test 'eql))
  (listeners (make-hash-table :test 'equal))
  (alive nil))

(defun rpc-daemon-stderr-summary (daemon)
  (sb-thread:with-mutex ((cli-rpc-daemon-lock daemon))
    (let ((lines (reverse (cli-rpc-daemon-stderr-lines daemon))))
      (when lines
        (format nil "~{~A~^ | ~}" (last lines (min 3 (length lines))))))))

(defun rpc-record-stderr (daemon line)
  (let ((trimmed (string-trim '(#\Space #\Tab #\Return #\Newline) line)))
    (when (plusp (length trimmed))
      (sb-thread:with-mutex ((cli-rpc-daemon-lock daemon))
        (push trimmed (cli-rpc-daemon-stderr-lines daemon))
        (when (> (length (cli-rpc-daemon-stderr-lines daemon)) 20)
          (setf (cli-rpc-daemon-stderr-lines daemon)
                (subseq (cli-rpc-daemon-stderr-lines daemon) 0 20)))))))

(defun rpc-send (daemon payload)
  (let ((encoded (json-encode payload)))
    (sb-thread:with-mutex ((cli-rpc-daemon-write-lock daemon))
      (let ((process (cli-rpc-daemon-process daemon)))
        (unless (and process (sb-ext:process-alive-p process))
          (openrouter-fail "~A CLI daemon is not running." (cli-rpc-daemon-name daemon)))
        (let ((in (sb-ext:process-input process)))
          (write-string encoded in)
          (write-char #\Newline in)
          (finish-output in))))))

(defun rpc-notify (daemon method params)
  (rpc-send daemon (jobj "jsonrpc" "2.0" "method" method "params" params)))

(defun rpc-reply (daemon id &key (result nil result-p) error)
  (rpc-send daemon
            (if error
                (jobj "jsonrpc" "2.0" "id" id "error" error)
                (jobj "jsonrpc" "2.0" "id" id "result" (if result-p result (jobj))))))

(defun rpc-register-listener (daemon key fn)
  (sb-thread:with-mutex ((cli-rpc-daemon-lock daemon))
    (setf (gethash key (cli-rpc-daemon-listeners daemon)) fn)))

(defun rpc-unregister-listener (daemon key)
  (sb-thread:with-mutex ((cli-rpc-daemon-lock daemon))
    (remhash key (cli-rpc-daemon-listeners daemon))))

(defun rpc-dispatch-listener (daemon key payload)
  (let ((fn (sb-thread:with-mutex ((cli-rpc-daemon-lock daemon))
              (gethash key (cli-rpc-daemon-listeners daemon)))))
    (when fn (funcall fn payload))))

(defun rpc-fail-all (daemon message)
  (let ((waiters nil)
        (listeners nil))
    (sb-thread:with-mutex ((cli-rpc-daemon-lock daemon))
      (setf (cli-rpc-daemon-alive daemon) nil)
      (maphash (lambda (id waiter)
                 (declare (ignore id))
                 (push waiter waiters))
               (cli-rpc-daemon-pending daemon))
      (clrhash (cli-rpc-daemon-pending daemon))
      (maphash (lambda (k fn)
                 (declare (ignore k))
                 (push fn listeners))
               (cli-rpc-daemon-listeners daemon)))
    (dolist (waiter waiters)
      (sb-thread:with-mutex ((rpc-waiter-mutex waiter))
        (unless (rpc-waiter-done waiter)
          (setf (rpc-waiter-error waiter) message
                (rpc-waiter-done waiter) t)
          (sb-thread:condition-broadcast (rpc-waiter-waitqueue waiter)))))
    (dolist (fn listeners)
      (ignore-errors (funcall fn (cons :eof message))))))

(defun rpc-error-message (err)
  (cond
    ((hash-table-p err)
     (let ((msg (gethash "message" err)))
       (if (and (stringp msg) (plusp (length msg))) msg "JSON-RPC error")))
    ((stringp err) err)
    (t "JSON-RPC error")))

(defun rpc-reader-loop (daemon process)
  (let ((out (sb-ext:process-output process)))
    (unwind-protect
         (loop for raw = (ignore-errors (read-line out nil))
               while raw
               for line = (string-right-trim '(#\Return) raw)
               when (plusp (length line)) do
                 (let ((msg (ignore-errors (json-decode line))))
                   (when (hash-table-p msg)
                     (multiple-value-bind (id id-present) (gethash "id" msg)
                       (let ((method (gethash "method" msg)))
                         (cond
                           ((and id-present (stringp method))
                            (let ((handler (cli-rpc-daemon-on-server-request daemon)))
                              (when handler
                                (ignore-errors
                                  (funcall handler daemon id method (gethash "params" msg))))))
                           (id-present
                            (let ((waiter (sb-thread:with-mutex ((cli-rpc-daemon-lock daemon))
                                            (prog1 (gethash id (cli-rpc-daemon-pending daemon))
                                              (remhash id (cli-rpc-daemon-pending daemon))))))
                              (when waiter
                                (sb-thread:with-mutex ((rpc-waiter-mutex waiter))
                                  (multiple-value-bind (err err-present) (gethash "error" msg)
                                    (if (and err-present (not (eq err :null)))
                                        (setf (rpc-waiter-error waiter) (rpc-error-message err))
                                        (setf (rpc-waiter-result waiter) (gethash "result" msg))))
                                  (setf (rpc-waiter-done waiter) t)
                                  (sb-thread:condition-broadcast (rpc-waiter-waitqueue waiter))))))
                           ((stringp method)
                            (let ((handler (cli-rpc-daemon-on-notification daemon)))
                              (when handler
                                (ignore-errors
                                  (funcall handler daemon method (gethash "params" msg))))))))))))
      (let* ((summary (rpc-daemon-stderr-summary daemon))
             (reason (if summary
                         (format nil "~A CLI daemon exited (~A)." (cli-rpc-daemon-name daemon) summary)
                         (format nil "~A CLI daemon exited unexpectedly." (cli-rpc-daemon-name daemon)))))
        (rpc-fail-all daemon reason)))))

(defun rpc-stderr-loop (daemon process)
  (let ((err (sb-ext:process-error process)))
    (loop for line = (ignore-errors (read-line err nil))
          while line do (rpc-record-stderr daemon line))))

(defun rpc-cleanup-process (process reader stderr)
  (when process
    (ignore-errors (close (sb-ext:process-input process)))
    (when (sb-ext:process-alive-p process)
      (ignore-errors (sb-ext:process-kill process 15))
      (let ((deadline (+ (get-internal-real-time)
                         (round (* 0.5 internal-time-units-per-second)))))
        (loop while (and (sb-ext:process-alive-p process)
                         (< (get-internal-real-time) deadline))
              do (sleep 0.02)))
      (when (sb-ext:process-alive-p process)
        (ignore-errors (sb-ext:process-kill process 9))))
    (ignore-errors (sb-ext:process-wait process))
    (ignore-errors (sb-ext:process-close process)))
  (when (and reader (not (eq reader sb-thread:*current-thread*)))
    (ignore-errors (sb-thread:join-thread reader :timeout 1)))
  (when (and stderr (not (eq stderr sb-thread:*current-thread*)))
    (ignore-errors (sb-thread:join-thread stderr :timeout 1))))

(defun stop-rpc-daemon (daemon)
  (let (process reader stderr)
    (sb-thread:with-mutex ((cli-rpc-daemon-start-lock daemon))
      (sb-thread:with-mutex ((cli-rpc-daemon-lock daemon))
        (setf (cli-rpc-daemon-alive daemon) nil
              process (cli-rpc-daemon-process daemon)
              reader (cli-rpc-daemon-reader-thread daemon)
              stderr (cli-rpc-daemon-stderr-thread daemon)
              (cli-rpc-daemon-process daemon) nil
              (cli-rpc-daemon-reader-thread daemon) nil
              (cli-rpc-daemon-stderr-thread daemon) nil))
      (rpc-fail-all daemon (format nil "~A CLI daemon stopped." (cli-rpc-daemon-name daemon)))
      (rpc-cleanup-process process reader stderr))))

(defun ensure-rpc-daemon (daemon)
  (sb-thread:with-mutex ((cli-rpc-daemon-start-lock daemon))
    (let ((existing (cli-rpc-daemon-process daemon)))
      (when (and (cli-rpc-daemon-alive daemon) existing (sb-ext:process-alive-p existing))
        (return-from ensure-rpc-daemon daemon)))
    ;; Clean up any previously exited process before respawning.
    (let (old-proc old-reader old-stderr)
      (sb-thread:with-mutex ((cli-rpc-daemon-lock daemon))
        (setf old-proc (cli-rpc-daemon-process daemon)
              old-reader (cli-rpc-daemon-reader-thread daemon)
              old-stderr (cli-rpc-daemon-stderr-thread daemon)
              (cli-rpc-daemon-process daemon) nil
              (cli-rpc-daemon-reader-thread daemon) nil
              (cli-rpc-daemon-stderr-thread daemon) nil
              (cli-rpc-daemon-stderr-lines daemon) nil))
      (rpc-cleanup-process old-proc old-reader old-stderr))
    (let* ((parts (cli-command-parts (cli-rpc-daemon-command daemon)))
           (exe (and (consp parts) (find-in-path (first parts)))))
      (unless exe
        (openrouter-fail "~A CLI executable (~A) not found on PATH."
                         (cli-rpc-daemon-name daemon) (first parts)))
      (let* ((process (sb-ext:run-program
                       exe (rest parts)
                       :search nil :wait nil
                       :directory (cli-cwd-pathname)
                       :input :stream :output :stream :error :stream
                       :external-format :utf-8
                       :environment (provider-child-environment)))
             (stderr-thread (sb-thread:make-thread
                             (lambda () (rpc-stderr-loop daemon process))
                             :name (format nil "~A stderr" (cli-rpc-daemon-name daemon))))
             (reader-thread (sb-thread:make-thread
                             (lambda () (rpc-reader-loop daemon process))
                             :name (format nil "~A rpc reader" (cli-rpc-daemon-name daemon)))))
        (sb-thread:with-mutex ((cli-rpc-daemon-lock daemon))
          (setf (cli-rpc-daemon-process daemon) process
                (cli-rpc-daemon-reader-thread daemon) reader-thread
                (cli-rpc-daemon-stderr-thread daemon) stderr-thread
                (cli-rpc-daemon-alive daemon) t))
        (handler-case
            (when (cli-rpc-daemon-on-init daemon)
              (funcall (cli-rpc-daemon-on-init daemon) daemon))
          (error (condition)
            (sb-thread:with-mutex ((cli-rpc-daemon-lock daemon))
              (setf (cli-rpc-daemon-alive daemon) nil
                    (cli-rpc-daemon-process daemon) nil
                    (cli-rpc-daemon-reader-thread daemon) nil
                    (cli-rpc-daemon-stderr-thread daemon) nil))
            (rpc-cleanup-process process reader-thread stderr-thread)
            (error condition)))
        daemon))))

(defun rpc-call (daemon method params &key (timeout 30) on-cancel on-wait)
  (let* ((waiter (make-rpc-waiter))
         (id (sb-thread:with-mutex ((cli-rpc-daemon-lock daemon))
               (unless (cli-rpc-daemon-alive daemon)
                 (openrouter-fail "~A CLI daemon is not running." (cli-rpc-daemon-name daemon)))
               (let ((next (incf (cli-rpc-daemon-next-id daemon))))
                 (setf (gethash next (cli-rpc-daemon-pending daemon)) waiter)
                 next))))
    (unwind-protect
         (progn
           (handler-case
               (rpc-send daemon (jobj "jsonrpc" "2.0" "id" id "method" method "params" params))
             (error (condition)
               (sb-thread:with-mutex ((cli-rpc-daemon-lock daemon))
                 (remhash id (cli-rpc-daemon-pending daemon)))
               (error condition)))
           (let ((deadline (+ (get-internal-real-time)
                              (round (* timeout internal-time-units-per-second))))
                 (token *worker-cancellation*))
             (loop
               (multiple-value-bind (finished err val)
                   (sb-thread:with-mutex ((rpc-waiter-mutex waiter))
                     (cond
                       ((rpc-waiter-done waiter)
                        (values t (rpc-waiter-error waiter) (rpc-waiter-result waiter)))
                       ((sb-thread:condition-wait (rpc-waiter-waitqueue waiter)
                                                  (rpc-waiter-mutex waiter) :timeout 0.05)
                        (if (rpc-waiter-done waiter)
                            (values t (rpc-waiter-error waiter) (rpc-waiter-result waiter))
                            (values nil nil nil)))
                       (t (values nil nil nil))))
                 (when finished
                   (if err
                       (openrouter-fail "~A: ~A" (cli-rpc-daemon-name daemon) err)
                       (return val)))
                 (when (worker-cancelled-p token)
                   (when on-cancel (ignore-errors (funcall on-cancel)))
                   (worker-cancelled-fail))
                 (when (>= (get-internal-real-time) deadline)
                   (openrouter-fail "~A timed out waiting for ~A." (cli-rpc-daemon-name daemon) method))
                 (when on-wait (funcall on-wait))))))
      (sb-thread:with-mutex ((cli-rpc-daemon-lock daemon))
        (remhash id (cli-rpc-daemon-pending daemon))))))

(defun shutdown-cli-transports ()
  "Terminate all warm CLI daemons and workers and remove the shared empty cwd."
  (let (daemons hooks)
    (sb-thread:with-mutex (*cli-registry-lock*)
      (setf daemons (copy-list *cli-daemons*)
            hooks (copy-list *cli-shutdown-hooks*)))
    (dolist (daemon daemons)
      (ignore-errors (stop-rpc-daemon daemon)))
    (dolist (fn hooks)
      (ignore-errors (funcall fn)))
    (sb-thread:with-mutex (*cli-cwd-lock*)
      (when *cli-cwd*
        (ignore-errors (sb-posix:rmdir *cli-cwd*))
        (setf *cli-cwd* nil)))))
