(in-package #:cl-user)

(defstruct (cli-mcp (:constructor make-cli-mcp (directory path listener specs)))
  directory path listener specs thread
  (lock (sb-thread:make-mutex :name "Infinity MCP turn"))
  (changed (sb-thread:make-waitqueue :name "Infinity MCP turn"))
  active pending)

(declaim (special *infinity-root-directory*)) ; defined later in src/lisp-runtime.lisp

(defparameter *cli-mcp-directory*
  (make-pathname :name nil :type nil
                 :defaults (or *load-truename* *compile-file-truename* (truename "."))))

(defun cli-mcp-stdio-file ()
  ;; Live staging trees are removed, so resolve from the workspace when available.
  (merge-pathnames
   "cli-mcp-stdio.lisp"
   (if (and (boundp '*infinity-root-directory*) *infinity-root-directory*)
       (merge-pathnames "src/" *infinity-root-directory*)
       *cli-mcp-directory*)))

(defun cli-mcp-config (bridge)
  ;; Keep SBCL diagnostics off stdout: stdout is the MCP JSON channel.
  (jobj "command" (namestring sb-ext:*runtime-pathname*)
        "args" (vector "--noinform" "--no-sysinit" "--no-userinit" "--non-interactive"
                       "--eval" (format nil "(let ((*standard-output* *error-output*)) (load ~S) (cli-mcp-stdio ~S))"
                                        (namestring (cli-mcp-stdio-file))
                                        (cli-mcp-path bridge)))))

(defun cli-mcp-tool-result (result failed)
  (jobj "content" (vector (jobj "type" "text" "text" (json-encode result)))
        "isError" (if failed :true :false)))

(defun cli-mcp-inactive-result ()
  (cli-mcp-tool-result (jobj "error" "No active Infinity turn.") t))

(defun cli-mcp-wait-for-tool (bridge params)
  (sb-thread:with-mutex ((cli-mcp-lock bridge))
    (unless (cli-mcp-active bridge) (return-from cli-mcp-wait-for-tool (cli-mcp-inactive-result)))
    ;; One stdio client reads a reply before forwarding its next request.
    (let ((ticket (list params)))
      (setf (cli-mcp-pending bridge) ticket)
      (loop until (cdr ticket) do
        (sb-thread:condition-wait (cli-mcp-changed bridge) (cli-mcp-lock bridge)))
      (cdr ticket))))

(defun call-with-cli-mcp-turn (bridge thunk)
  (if (null bridge)
      (funcall thunk)
      (progn
        (sb-thread:with-mutex ((cli-mcp-lock bridge)) (setf (cli-mcp-active bridge) t))
        (unwind-protect (funcall thunk)
          (sb-thread:with-mutex ((cli-mcp-lock bridge))
            (setf (cli-mcp-active bridge) nil)
            (let ((ticket (shiftf (cli-mcp-pending bridge) nil)))
              (when ticket
                (setf (cdr ticket) (cli-mcp-inactive-result))
                (sb-thread:condition-notify (cli-mcp-changed bridge)))))))))

(defun pump-cli-mcp (bridge)
  ;; Only the owning turn thread has the dynamic bindings for journaling and edit preview.
  (when bridge
    (let ((ticket (sb-thread:with-mutex ((cli-mcp-lock bridge))
                    (shiftf (cli-mcp-pending bridge) nil))))
      (when ticket
        (let ((reply nil))
          (unwind-protect
               (let ((params (car ticket)))
                 (unless *structured-tool-invoke* (error "No structured tool dispatcher."))
                 (multiple-value-bind (result failed)
                     (funcall *structured-tool-invoke* (gethash "name" params) (gethash "arguments" params))
                   (setf reply (cli-mcp-tool-result result failed))))
            (sb-thread:with-mutex ((cli-mcp-lock bridge))
              (setf (cdr ticket) (or reply (cli-mcp-inactive-result)))
              (sb-thread:condition-notify (cli-mcp-changed bridge)))))))))

(defun cli-mcp-reply (bridge request)
  (multiple-value-bind (id present) (gethash "id" request)
    (unless present (return-from cli-mcp-reply nil))
    (let ((method (gethash "method" request))
          (params (gethash "params" request)))
      (flet ((reply (result) (jobj "jsonrpc" "2.0" "id" id "result" result))
             (fail (code message) (jobj "jsonrpc" "2.0" "id" id "error"
                                        (jobj "code" code "message" message))))
        (cond ((equal method "initialize")
               (reply (jobj "protocolVersion" (if (hash-table-p params)
                                                   (gethash "protocolVersion" params "2024-11-05")
                                                   "2024-11-05")
                            "capabilities" (jobj "tools" (jobj))
                            "serverInfo" (jobj "name" "Infinity" "version" "1.0"))))
              ((equal method "tools/list") (reply (jobj "tools" (cli-mcp-specs bridge))))
              ((equal method "ping") (reply (jobj)))
              ((equal method "tools/call")
               (if (hash-table-p params)
                   (reply (cli-mcp-wait-for-tool bridge params))
                   (fail -32602 "Expected a tool name and arguments.")))
              (t (fail -32601 "Unknown MCP method.")))))))

(defun cli-mcp-error-reply (request condition)
  (let ((id (gethash "id" request)))
    (and id (jobj "jsonrpc" "2.0" "id" id
                  "error" (jobj "code" -32603 "message" (princ-to-string condition))))))

(defun cli-mcp-serve (bridge socket)
  (let ((stream (sb-bsd-sockets:socket-make-stream socket :input t :output t
                                                   :element-type '(unsigned-byte 8) :buffering :full)))
    (loop for line = (http-read-line stream +http-body-limit+) while line do
      (let* ((request (json-decode (http-line-text line)))
             (reply (when (hash-table-p request)
                      (handler-case (cli-mcp-reply bridge request)
                        (error (condition) (cli-mcp-error-reply request condition))))))
        (when reply
          (write-sequence (sb-ext:string-to-octets (json-encode reply) :external-format :utf-8) stream))
        ;; The stdio proxy strips this acknowledgement for notifications.
        (write-byte 10 stream)
        (finish-output stream)))))

(defun cli-mcp-listen (bridge)
  (loop
    (sb-sys:without-interrupts
      (let ((client nil))
        (unwind-protect
             (sb-sys:with-local-interrupts
               (setf client (sb-bsd-sockets:socket-accept (cli-mcp-listener bridge)))
               (handler-case (cli-mcp-serve bridge client) (error () nil)))
          (when client (ignore-errors (sb-bsd-sockets:socket-close client))))))))

(defun stop-cli-mcp (bridge)
  (when bridge
    (let ((thread (cli-mcp-thread bridge)))
      (when thread
        (ignore-errors (sb-thread:terminate-thread thread))
        (sb-thread:join-thread thread :default nil)))
    (ignore-errors (sb-bsd-sockets:socket-close (cli-mcp-listener bridge)))
    (ignore-errors (sb-posix:unlink (cli-mcp-path bridge)))
    (ignore-errors (sb-posix:rmdir (cli-mcp-directory bridge)))))

(defun start-cli-mcp ()
  (let* ((specs (structured-tool-specs))
         (socket (make-instance 'sb-bsd-sockets:local-socket :type :stream))
         (directory (sb-posix:mkdtemp "/tmp/infinity-mcp.XXXXXX"))
         (path (concatenate 'string directory "/rpc"))
         (bridge (make-cli-mcp directory path socket specs)))
    (handler-case
        (progn
          (sb-bsd-sockets:socket-bind socket path)
          (sb-bsd-sockets:socket-listen socket 1)
          (setf (cli-mcp-thread bridge)
                (sb-thread:make-thread (lambda () (cli-mcp-listen bridge)) :name "Infinity MCP socket"))
          bridge)
      (error (condition) (stop-cli-mcp bridge) (error condition)))))
