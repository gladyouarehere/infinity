(in-package #:cl-user)

(defun http-test-request (port path &key (method "GET") data content-type host origin)
  (let ((args (list "curl" "-sS" "-i" "-X" method)))
    (when content-type (setf args (nconc args (list "-H" (format nil "Content-Type: ~A" content-type)))))
    (when host (setf args (nconc args (list "-H" (format nil "Host: ~A" host)))))
    (when origin (setf args (nconc args (list "-H" (format nil "Origin: ~A" origin)))))
    (when data (setf args (nconc args (list "--data-binary" data))))
    (uiop:run-program (nconc args (list (format nil "http://127.0.0.1:~D~A" port path)))
                      :output '(:string :stripped nil))))

(defun run-http-tests ()
  (let ((server
          (start-http-server
           0
           (lambda (method path headers body)
             (declare (ignore headers))
             (cond
               ((and (string= method "GET") (string= path "/hello"))
                (http-response 200 "text/plain; charset=utf-8" "hello"))
               ((and (string= method "POST") (string= path "/echo"))
                (http-response 200 "text/plain; charset=utf-8"
                               (sb-ext:octets-to-string body :external-format :utf-8)))
               (t (http-response 404 "text/plain; charset=utf-8" "not found")))))))
    (unwind-protect
         (let ((port (http-server-port server)))
           (check "HTTP GET returns the dispatcher body"
                  (let ((response (http-test-request port "/hello")))
                    (and (search "HTTP/1.1 200 OK" response) (search "hello" response))))
           (check "HTTP unknown path returns 404"
                  (search "HTTP/1.1 404 Not Found" (http-test-request port "/missing")))
           (check "HTTP POST delivers the request body"
                  (search "posted" (http-test-request port "/echo" :method "POST" :data "posted")))
           (check "HTTP parser rejects non-numeric Content-Length"
                  (let ((raw (sb-ext:string-to-octets
                              (format nil "POST /echo HTTP/1.1~C~CHost: 127.0.0.1~C~CContent-Length: 4abc~C~C~C~Ctest"
                                      #\Return #\Newline #\Return #\Newline #\Return #\Newline #\Return #\Newline)
                              :external-format :utf-8)))
                    (handler-case
                        (let ((s (make-instance 'sb-bsd-sockets:inet-socket :type :stream :protocol :tcp)))
                          (unwind-protect
                               (progn
                                 (sb-bsd-sockets:socket-connect s #(127 0 0 1) port)
                                 (let ((st (sb-bsd-sockets:socket-make-stream s :input t :output t
                                                                              :element-type '(unsigned-byte 8))))
                                   (write-sequence raw st)
                                   (finish-output st)
                                   (let ((buf (make-array 256 :element-type '(unsigned-byte 8))))
                                     (let ((n (read-sequence buf st)))
                                       (search "HTTP/1.1 400 Bad Request"
                                               (sb-ext:octets-to-string buf :end n :external-format :utf-8))))))
                            (ignore-errors (sb-bsd-sockets:socket-close s))))
                      (error () nil)))))
      (stop-http-server server))))
