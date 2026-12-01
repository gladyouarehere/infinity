(in-package #:cl-user)

(eval-when (:compile-toplevel :load-toplevel :execute)
  (require :sb-bsd-sockets))

(defun cli-mcp-stdio (path)
  (let ((socket (make-instance 'sb-bsd-sockets:local-socket :type :stream))
        (input (sb-sys:make-fd-stream 0 :input t :external-format :utf-8 :buffering :line))
        (output (sb-sys:make-fd-stream 1 :output t :external-format :utf-8 :buffering :line)))
    (unwind-protect
         (progn
           (sb-bsd-sockets:socket-connect socket path)
           (let ((stream (sb-bsd-sockets:socket-make-stream socket :input t :output t
                                                            :external-format :utf-8 :buffering :line)))
             (loop for request = (read-line input nil) while request do
               (write-line request stream)
               (finish-output stream)
               (let ((reply (read-line stream nil)))
                 (unless reply (return))
                 (when (plusp (length reply))
                   (write-line reply output)
                   (finish-output output))))))
      (sb-bsd-sockets:socket-close socket))))
