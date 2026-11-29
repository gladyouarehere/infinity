(in-package #:cl-user)
(eval-when (:compile-toplevel :load-toplevel :execute)
  (require :sb-bsd-sockets))

;;; shortcut: loopback only, one thread per connection, bounded requests and
;;; no keep-alive; upgrade when the HTTP API needs more concurrency or uploads.

(defstruct (http-server (:constructor %make-http-server (socket thread port)))
  socket thread port (stopped nil))

(defstruct (http-response (:constructor http-response (status content-type body)))
  status content-type body)

;; Parameters, not constants: a running image cannot change a defconstant, so tuning one would block live activation.
(defparameter +http-line-limit+ 8192)
(defparameter +http-header-count+ 100)
(defparameter +http-body-limit+ 1048576)

(defun http-split (text separator)
  (let ((start 0) (parts '()))
    (loop
      (let ((index (position separator text :start start)))
        (if index
            (progn (push (subseq text start index) parts)
                   (setf start (1+ index)))
            (return (nreverse (cons (subseq text start) parts))))))))

(defun http-read-line (stream limit)
  (let ((line (make-array 128 :element-type '(unsigned-byte 8) :adjustable t :fill-pointer 0)))
    (loop for byte = (read-byte stream nil nil)
          while byte
          do (cond ((= byte 10) (return (coerce line '(vector (unsigned-byte 8)))))
                   ((>= (length line) limit) (error "HTTP line too long"))
                   (t (vector-push-extend byte line))))))

(defun http-line-text (bytes)
  (string-right-trim '(#\Return)
                     (sb-ext:octets-to-string bytes :external-format :utf-8)))

(defun http-parse-request (stream)
  (let ((request-line (http-read-line stream +http-line-limit+)))
    (when request-line
      (let* ((parts (http-split (http-line-text request-line) #\Space))
             (headers '())
             (content-length 0)
             (seen-content-length nil)
             (complete nil))
        (unless (and (= (length parts) 3)
                     (plusp (length (first parts)))
                     (plusp (length (second parts)))
                     (char= (char (second parts) 0) #\/)
                     (member (third parts) '("HTTP/1.0" "HTTP/1.1") :test #'string=))
          (error "Malformed HTTP request line"))
        (loop repeat +http-header-count+ do
          (let* ((line (http-read-line stream +http-line-limit+))
                 (text (and line (http-line-text line))))
            (unless text (error "Truncated HTTP headers"))
            (when (zerop (length text)) (setf complete t) (return))
            (let ((colon (position #\: text)))
              (unless colon (error "Malformed HTTP header"))
              (let ((name (string-downcase (string-trim " " (subseq text 0 colon))))
                    (value (string-trim " " (subseq text (1+ colon)))))
                (when (string= name "content-length")
                  (when seen-content-length (error "Duplicate Content-Length"))
                  (setf seen-content-length t
                        content-length (and (plusp (length value))
                                            (every (lambda (ch) (char<= #\0 ch #\9)) value)
                                            (ignore-errors (parse-integer value)))))
                (push (cons name value) headers)))))
        (unless (and complete (integerp content-length)
                     (<= 0 content-length +http-body-limit+))
          (error "Invalid HTTP headers"))
        (let ((body (make-array content-length :element-type '(unsigned-byte 8))))
          (unless (= content-length (read-sequence body stream))
            (error "Truncated HTTP body"))
          (values (first parts) (second parts) (nreverse headers) body))))))

(defun http-reason (status)
  (or (cdr (assoc status '((200 . "OK") (202 . "Accepted") (400 . "Bad Request")
                           (403 . "Forbidden") (404 . "Not Found")
                           (405 . "Method Not Allowed") (409 . "Conflict")
                           (415 . "Unsupported Media Type")
                           (500 . "Internal Server Error") (502 . "Bad Gateway")
                           (503 . "Service Unavailable"))))
      "Status"))

(defun http-write-response (stream response)
  (let* ((body (http-response-body response))
         (bytes (unless (functionp body)
                  (etypecase body
                    (string (sb-ext:string-to-octets body :external-format :utf-8))
                    (vector (coerce body '(vector (unsigned-byte 8))))))))
    (write-sequence
     (sb-ext:string-to-octets
      (let ((crlf (coerce '(#\Return #\Newline) 'string)))
        (with-output-to-string (out)
          (format out "HTTP/1.1 ~D ~A~AContent-Type: ~A~A"
                  (http-response-status response) (http-reason (http-response-status response))
                  crlf (http-response-content-type response) crlf)
          (when bytes (format out "Content-Length: ~D~A" (length bytes) crlf))
          (unless bytes (format out "Cache-Control: no-cache~A" crlf))
          (format out "Connection: close~A~A" crlf crlf)))
      :external-format :utf-8)
     stream)
    (if bytes
        (progn (write-sequence bytes stream) (finish-output stream))
        (progn (finish-output stream) (funcall body stream)))))

(defun http-serve-connection (socket dispatcher)
  (unwind-protect
       (let ((stream (sb-bsd-sockets:socket-make-stream socket :input t :output t
                                                        :element-type '(unsigned-byte 8)
                                                        :buffering :none)))
         (handler-case
             (multiple-value-bind (method path headers body)
                 (handler-case (http-parse-request stream)
                   (error ()
                     (http-write-response stream
                                          (http-response 400 "text/plain; charset=utf-8" "Bad request"))
                     (values)))
               (when method
                 (let ((response
                         (handler-case (funcall dispatcher method path headers body)
                           (error (condition)
                             (format *error-output* "HTTP handler: ~A~%" condition)
                             (http-response 500 "text/plain; charset=utf-8"
                                            "Internal server error")))))
                   (http-write-response stream response))))
           (stream-error () nil)))
    (ignore-errors (sb-bsd-sockets:socket-close socket))))

(defun start-http-server (port dispatcher &key (host #(127 0 0 1)) (backlog 16))
  "Serve DISPATCHER on HOST:PORT in the background; port 0 picks a free port.
DISPATCHER takes (method path headers body), where headers is an alist of
downcased names and body an octet vector, and returns an HTTP-RESPONSE.
Its response body may be a function that writes to the connection's octet stream."
  (let ((socket (make-instance 'sb-bsd-sockets:inet-socket :type :stream :protocol :tcp)))
    (handler-case
        (progn
          (setf (sb-bsd-sockets:sockopt-reuse-address socket) t)
          (sb-bsd-sockets:socket-bind socket host port)
          (sb-bsd-sockets:socket-listen socket backlog))
      (error (condition)
        (ignore-errors (sb-bsd-sockets:socket-close socket))
        (when (typep condition 'sb-bsd-sockets:address-in-use-error)
          (error "Port ~D is already in use; stop the running Infinity instance or set INFINITY_PORT." port))
        (error condition)))
    (let* ((bound-port (nth-value 1 (sb-bsd-sockets:socket-name socket)))
           (server (%make-http-server socket nil bound-port))
           (thread (sb-thread:make-thread
                    (lambda ()
                      (loop
                        (when (http-server-stopped server) (return))
                        (when (sb-sys:wait-until-fd-usable
                               (sb-bsd-sockets:socket-file-descriptor socket) :input 0.2)
                          (let ((peer (handler-case (sb-bsd-sockets:socket-accept socket)
                                        (error (condition)
                                          (unless (http-server-stopped server)
                                            (format *error-output* "HTTP accept failed: ~A~%" condition))
                                          (return)))))
                            (sb-thread:make-thread
                             (lambda () (http-serve-connection peer dispatcher))
                             :name "infinity-http-client"))))
                    :name "infinity-http"))))
      (setf (http-server-thread server) thread)
      server)))

(defun stop-http-server (server)
  (setf (http-server-stopped server) t)
  (ignore-errors (sb-bsd-sockets:socket-close (http-server-socket server)))
  (sb-thread:join-thread (http-server-thread server) :timeout 5))
