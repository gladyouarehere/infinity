(in-package #:cl-user)

(eval-when (:compile-toplevel :load-toplevel :execute)
  (require :sb-posix)
  (require :sb-bsd-sockets)
  (require :sb-introspect))

(defpackage #:infinity-live
  (:use #:cl)
  (:import-from #:infinity-json #:jobj #:json-encode #:json-decode)
  (:export #:start-server #:stop-server #:request #:evaluate #:inspect-symbol
           #:resolve-package #:eval-default-timeout #:eval-max-timeout))

(in-package #:infinity-live)

(defconstant eval-default-timeout 10)
(defconstant eval-max-timeout 60)
(defconstant +eval-output-limit+ 16384)

(defun truncate-text (text limit)
  (if (<= (length text) limit) text (concatenate 'string (subseq text 0 limit) "…")))

(defun eval-elapsed-ms (start)
  (round (* 1000 (- (get-internal-real-time) start)) internal-time-units-per-second))

(defun resolve-package (name)
  (if (or (null name) (eq name :null) (equal name ""))
      (find-package :cl-user)
      (or (find-package (string-upcase name))
          (find-package name)
          (error "Package ~S does not exist." name))))

(defun format-value (value &optional (limit 2000))
  (let ((*print-length* 50)
        (*print-level* 8)
        (*print-circle* t)
        (*print-readably* nil)
        (*print-pretty* nil))
    (truncate-text (handler-case (prin1-to-string value)
                     (error () (format nil "#<unprintable ~S>" (type-of value))))
                   limit)))

(defun capture-backtrace ()
  (map 'vector (lambda (frame)
                 (truncate-text (or (ignore-errors (princ-to-string frame)) "#<frame>") 240))
       (ignore-errors (sb-debug:list-backtrace :count 20))))

(defun evaluate-forms (code package)
  (let* ((stdout (make-string-output-stream))
         (stderr (make-string-output-stream))
         (input (make-string-input-stream ""))
         (terminal (make-two-way-stream input stdout))
         (*package* package)
         (*standard-output* stdout)
         (*error-output* stderr)
         (*trace-output* stdout)
         (*standard-input* input)
         (*terminal-io* terminal)
         (*debug-io* terminal)
         (*query-io* terminal)
         (*print-length* 50)
         (*print-level* 8)
         (*print-circle* t)
         (*print-readably* nil)
         (*debugger-hook* nil)
         (warnings '())
         (exit (gensym)))
    (labels ((failed (condition debugger-p)
               (let ((text (or (ignore-errors (princ-to-string condition))
                               "#<unprintable condition>")))
                 (jobj "ok" :false
                       "error_type" (prin1-to-string (type-of condition))
                       "error" (truncate-text (if debugger-p
                                                  (concatenate 'string "Debugger invoked: " text)
                                                  text)
                                              2000)
                       "backtrace" (capture-backtrace)))))
      (let* ((sb-ext:*invoke-debugger-hook*
               (lambda (condition hook &rest more)
                 (declare (ignore hook more))
                 (throw exit (failed condition t))))
             (result
               (catch exit
                 (handler-bind ((warning (lambda (warning)
                                           (when (< (length warnings) 30)
                                             (push (truncate-text (princ-to-string warning) 400) warnings))
                                           (when (find-restart 'muffle-warning warning)
                                             (muffle-warning warning))))
                                (serious-condition
                                  (lambda (condition)
                                    (throw exit (failed condition nil)))))
                   (let ((eof (gensym)) (values '()))
                     (with-input-from-string (in code)
                       (loop for form = (read in nil eof)
                             until (eq form eof)
                             do (setf values (multiple-value-list (eval form)))))
                     (jobj "ok" :true "values" (map 'vector #'format-value values)))))))
        (setf (gethash "package" result) (package-name package)
              (gethash "stdout" result) (truncate-text (get-output-stream-string stdout) +eval-output-limit+)
              (gethash "stderr" result) (truncate-text (get-output-stream-string stderr) +eval-output-limit+)
              (gethash "warnings" result) (coerce (nreverse warnings) 'vector))
        result))))

(defun evaluate (code &key package (timeout eval-default-timeout) bindings cancelled-p)
  "Evaluate source in this image. BINDINGS are (special-symbol . value) pairs.
Return a JSON object, or NIL if the caller's CANCELLED-P function reports cancellation."
  (unless (and (stringp code) (find-if-not (lambda (ch) (find ch '(#\Space #\Tab #\Return #\Newline))) code))
    (error "code must be a nonempty Lisp source string."))
  (unless (typep timeout `(integer 1 ,eval-max-timeout))
    (error "timeout must be between 1 and ~D seconds." eval-max-timeout))
  (let* ((pkg (resolve-package package))
         (start (get-internal-real-time))
         (deadline (+ start (* timeout internal-time-units-per-second)))
         (done (sb-thread:make-semaphore))
         (finished nil)
         (result nil))
    (sb-sys:without-interrupts
      (let ((thread
              (sb-thread:make-thread
               (lambda ()
                 (progv (mapcar #'car bindings) (mapcar #'cdr bindings)
                   (setf result (evaluate-forms code pkg)))
                 (sb-thread:signal-semaphore done))
               :name "infinity-lisp-eval")))
        (unwind-protect
             (sb-sys:with-local-interrupts
               (loop
                 (when (and cancelled-p (funcall cancelled-p))
                   (return-from evaluate nil))
                 (let ((remaining (/ (- deadline (get-internal-real-time)) internal-time-units-per-second)))
                   (when (if (plusp remaining)
                             (sb-thread:wait-on-semaphore done :timeout (min remaining 0.05))
                             (sb-thread:try-semaphore done))
                     (setf finished t)
                     (return))
                   (when (<= remaining 0)
                     (return)))))
          (unless finished
            (ignore-errors (sb-thread:terminate-thread thread)))
          (ignore-errors (sb-thread:join-thread thread :timeout 1)))))
    (unless finished
      (setf result (jobj "ok" :false "timed_out" :true
                         "error" (format nil "Lisp evaluation timed out after ~Ds." timeout))))
    (setf (gethash "pid" result) (sb-posix:getpid)
          (gethash "elapsed_ms" result) (eval-elapsed-ms start))
    result))

(defun find-symbol-from-string (spec package-name)
  (let* ((colon (position #\: spec))
         (pkg (if colon
                  (resolve-package (if (zerop colon) "KEYWORD" (subseq spec 0 colon)))
                  (resolve-package package-name)))
         (name (if colon (string-left-trim ":" (subseq spec colon)) spec)))
    (find-symbol (string-upcase name) pkg)))

(defun inspect-symbol (spec &key package (source-path #'namestring))
  "Describe an existing symbol without interning it."
  (multiple-value-bind (sym status) (find-symbol-from-string spec package)
    (unless status
      (return-from inspect-symbol
        (jobj "found" :false "symbol" spec "error" (format nil "Symbol ~S not found." spec))))
    (let* ((fbound (fboundp sym))
           (bound (boundp sym))
           (kind (cond ((special-operator-p sym) "special-operator")
                       ((macro-function sym) "macro")
                       ((and fbound (typep (symbol-function sym) 'generic-function)) "generic-function")
                       (fbound "function")
                       (t "none")))
           (arglist (when (and fbound (not (special-operator-p sym)))
                      (ignore-errors
                        (let ((ll (sb-introspect:function-lambda-list sym)))
                          (unless (eq ll :unknown) (format-value ll 500))))))
           (source (when fbound
                     (ignore-errors
                       (let* ((definition (sb-introspect:find-definition-source
                                           (or (macro-function sym) (symbol-function sym))))
                              (path (and definition (sb-introspect:definition-source-pathname definition))))
                         (when path (funcall source-path path))))))
           (fdoc (and fbound (ignore-errors (documentation sym 'function))))
           (vdoc (and bound (ignore-errors (documentation sym 'variable)))))
      (jobj "found" :true
            "name" (symbol-name sym)
            "package" (package-name (symbol-package sym))
            "status" (string-downcase (symbol-name status))
            "fbound" (if fbound :true :false)
            "kind" kind
            "arglist" (or arglist :null)
            "function_doc" (or fdoc :null)
            "source_file" (or source :null)
            "bound" (if bound :true :false)
            "value" (if bound (format-value (symbol-value sym) 1000) :null)
            "variable_doc" (or vdoc :null)))))

(defconstant +request-limit+ 65536)
(defconstant +response-limit+ 1048576)
(defconstant +io-timeout+ 3)

(defun lstat-if-exists (path)
  (handler-case (sb-posix:lstat path)
    (sb-posix:syscall-error (c)
      (unless (= (sb-posix:syscall-errno c) sb-posix:enoent)
        (error c)))))

(defun private-socket-path (path)
  (let* ((name (etypecase path (string path) (pathname (sb-ext:native-namestring path))))
         (full (if (and (plusp (length name)) (char= (char name 0) #\/))
                   name
                   (concatenate 'string (string-right-trim "/" (sb-posix:getcwd)) "/" name)))
         (uid (sb-posix:geteuid))
         (last (position #\/ full :from-end t)))
    (unless (and (plusp last) (< last (1- (length full)))
                 (not (find (code-char 0) full))
                 (<= (length (sb-ext:string-to-octets full :external-format :utf-8)) 107))
      (error "Invalid Unix socket path: ~S" path))
    (loop for start = 1 then (1+ end)
          for end = (position #\/ full :start start)
          for part = (subseq full start end)
          do (when (member part '("" "." "..") :test #'string=)
               (error "Socket path contains an empty, dot, or dot-dot component: ~S" path))
          while end
          do (let* ((directory (subseq full 0 end))
                    (stat (sb-posix:lstat directory))
                    (mode (sb-posix:stat-mode stat))
                    (owner (sb-posix:stat-uid stat)))
               ;; Sticky ancestors (e.g. /tmp) protect entries owned by us or root.
               (unless (and (sb-posix:s-isdir mode)
                            (if (= end last)
                                (and (= owner uid) (zerop (logand mode #o077)))
                                (and (or (= owner 0) (= owner uid))
                                     (or (zerop (logand mode #o022)) (logtest mode #o1000)))))
                 (error "Insecure Unix socket directory: ~S" directory))))
    full))

(defun owned-socket-p (stat)
  (and stat (= (logand (sb-posix:stat-mode stat) #o170000) #o140000)
       (= (sb-posix:stat-uid stat) (sb-posix:geteuid))))

(defun unlink-server-socket (path identity)
  (when identity
    (let ((stat (lstat-if-exists (private-socket-path path))))
      (when (and (owned-socket-p stat)
                 (= (sb-posix:stat-dev stat) (sb-posix:stat-dev identity))
                 (= (sb-posix:stat-ino stat) (sb-posix:stat-ino identity)))
        (sb-posix:unlink path)))))

(defun read-message (stream limit)
  (let ((bytes (make-array 256 :element-type '(unsigned-byte 8) :adjustable t :fill-pointer 0)))
    (loop for byte = (read-byte stream nil nil)
          do (cond ((null byte) (error "EOF before live-dev message terminator."))
                   ((= byte 10) (return))
                   ((>= (length bytes) limit) (error "Live-dev message exceeds ~D bytes." limit))
                   (t (vector-push-extend byte bytes))))
    (let ((object (json-decode (sb-ext:octets-to-string bytes :external-format :utf-8))))
      (unless (hash-table-p object) (error "Live-dev messages must be JSON objects."))
      object)))

(defun message-bytes (object limit)
  (check-type object hash-table)
  (let ((bytes (sb-ext:string-to-octets (json-encode object) :external-format :utf-8)))
    (unless (<= (length bytes) limit) (error "Live-dev message exceeds ~D bytes." limit))
    bytes))

(defun write-message (stream bytes)
  (write-sequence bytes stream)
  (write-byte 10 stream)
  (finish-output stream))

(defun dispatch-request (args)
  (let* ((op (gethash "op" args))
         (keys (cond ((equal op "status") '("op"))
                     ((equal op "inspect") '("op" "symbol" "package"))
                     ((equal op "eval") '("op" "code" "package" "timeout"))
                     (t (error "Expected live-dev op status, inspect, or eval."))))
         (package (gethash "package" args)))
    (maphash (lambda (key value)
               (declare (ignore value))
               (unless (member key keys :test #'equal)
                 (error "Unexpected field ~S for ~A." key op)))
             args)
    (unless (or (null package) (eq package :null) (stringp package))
      (error "package must be a string."))
    (cond
      ((equal op "status")
       (jobj "ok" :true "pid" (sb-posix:getpid) "transport" "unix"
             "cwd" (sb-posix:getcwd)
             "package" (package-name (resolve-package nil))
             "lisp_implementation" (format nil "~A ~A" (lisp-implementation-type) (lisp-implementation-version))))
      ((equal op "inspect")
       (let ((symbol (gethash "symbol" args)))
         (unless (and (stringp symbol) (plusp (length symbol))) (error "symbol must be a nonempty string."))
         (let ((result (inspect-symbol symbol :package package)))
           (setf (gethash "ok" result) (gethash "found" result))
           result)))
      (t
       (evaluate (gethash "code" args) :package package
                 :timeout (gethash "timeout" args eval-default-timeout))))))

(defun socket-stream (socket)
  (sb-bsd-sockets:socket-make-stream socket :input t :output t
                                    :element-type '(unsigned-byte 8) :buffering :full))

(defun serve-client (client)
  (let* ((stream (socket-stream client))
         (bytes (handler-case
                    (let ((args (sb-ext:with-timeout +io-timeout+ (read-message stream +request-limit+))))
                      (sb-ext:with-timeout (+ eval-max-timeout +io-timeout+)
                        (message-bytes (dispatch-request args) +response-limit+)))
                  (serious-condition (c)
                    (message-bytes (jobj "ok" :false "error" (truncate-text (princ-to-string c) 2000))
                                   +response-limit+)))))
    (sb-ext:with-timeout +io-timeout+ (write-message stream bytes))))

(defun server-loop (listener)
  (loop
    (sb-sys:without-interrupts
      (let ((client nil))
        (unwind-protect
             (sb-sys:with-local-interrupts
               (setf client (sb-bsd-sockets:socket-accept listener))
               (handler-case (serve-client client) (serious-condition () nil)))
          (when client (ignore-errors (sb-bsd-sockets:socket-close client))))))))

(defstruct server
  path identity socket thread)

(defun start-server (path)
  "Start a trusted same-user Unix socket REPL; PATH's private parent must already exist."
  (let* ((path (private-socket-path path))
         (listener (make-instance 'sb-bsd-sockets:local-socket :type :stream))
         (identity nil)
         (server nil))
    (unwind-protect
         (progn
           (when (lstat-if-exists path) (error "Socket path already exists: ~S" path))
           (sb-bsd-sockets:socket-bind listener path)
           (setf identity (sb-posix:lstat path))
           (sb-posix:chmod path #o600)
           (sb-bsd-sockets:socket-listen listener 8)
           (setf server (make-server :path path :identity identity :socket listener
                                     :thread (sb-thread:make-thread (lambda () (server-loop listener))
                                                                    :name "infinity-live-server"))))
      (unless server
        (unwind-protect (sb-bsd-sockets:socket-close listener)
          (unlink-server-socket path identity))))))

(defun stop-server (server)
  "Stop SERVER and remove only its own socket entry."
  (when (server-thread server)
    (let ((thread (server-thread server)))
      (setf (server-thread server) nil)
      (when (sb-thread:thread-alive-p thread)
        (ignore-errors (sb-thread:terminate-thread thread)))
      (unwind-protect
           (sb-thread:join-thread thread :default nil)
        (unwind-protect (sb-bsd-sockets:socket-close (server-socket server))
          (unlink-server-socket (server-path server) (server-identity server))))))
  nil)

(defun request (path request)
  "Send a JSON object to a private Unix socket and return a JSON object; transport errors signal."
  (let* ((path (private-socket-path path))
         (bytes (message-bytes request +request-limit+))
         (socket (make-instance 'sb-bsd-sockets:local-socket :type :stream)))
    (unwind-protect
         (progn
           (unless (owned-socket-p (lstat-if-exists path))
             (error "No owner-controlled Unix socket at ~S." path))
           (sb-ext:with-timeout +io-timeout+ (sb-bsd-sockets:socket-connect socket path))
           (let ((stream (socket-stream socket)))
             (sb-ext:with-timeout +io-timeout+ (write-message stream bytes))
             (sb-ext:with-timeout (+ eval-max-timeout (* 3 +io-timeout+))
               (read-message stream +response-limit+))))
      (sb-bsd-sockets:socket-close socket))))
