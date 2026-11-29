(in-package #:cl-user)

(load (merge-pathnames "../desktop/client.lisp" *load-truename*))

(defun run-desktop-client-tests ()
  (with-temp-dir (directory)
    (let ((session nil) (server nil) (client nil)
          (queue (make-prompt-queue))
          (changed (sb-thread:make-waitqueue :name "desktop test"))
          (mutex (sb-thread:make-mutex :name "desktop test"))
          (notices nil))
      (labels ((save-notice (kind value)
                 (sb-thread:with-mutex (mutex)
                   (push (cons kind value) notices)
                   (sb-thread:condition-notify changed)))
               (await-notice (kind predicate)
                 (sb-thread:with-mutex (mutex)
                   (loop with deadline = (+ (get-internal-real-time) (* 4 internal-time-units-per-second))
                         for found = (find-if (lambda (notice)
                                                (and (eq (car notice) kind) (funcall predicate (cdr notice))))
                                              notices)
                         for seconds = (/ (- deadline (get-internal-real-time)) internal-time-units-per-second)
                         when found do (setf notices (delete found notices :count 1)) (return (cdr found))
                         while (and (plusp seconds) (sb-thread:condition-wait changed mutex :timeout seconds)))))
               (post-prompt (text)
                 (infinity-desktop::client-request
                  client "POST" "/api/prompts"
                  (lambda (response failure) (save-notice :post (or failure response)))
                  (jobj "text" text))))
        (unwind-protect
             (progn
               (setf session (open-session directory)
                     server (start-web-viewer session queue "fixture/model" :port 0))
               (let* ((port (http-server-port server))
                      (session-id (session-id session))
                      (text (format nil "From desktop: ü~%keep the newline")))
                 (setf client (infinity-desktop::make-desktop-client
                               (format nil "http://127.0.0.1:~D" port) #'save-notice))
                 (infinity-desktop::start-desktop-client client)
                 (check "Desktop receives the real session snapshot"
                        (await-notice :snapshot (lambda (state) (equal (gethash "session_id" state) session-id))))
                 (post-prompt text)
                 (let ((response (await-notice :post (constantly t))))
                   (check "Desktop submits a prompt through the existing API"
                          (and (hash-table-p response) (equal (gethash "status" response) "queued")
                               (equal text (gethash "text" (next-prompt queue))))))
                 (check "Desktop receives the accepted prompt over SSE"
                        (await-notice :event (lambda (event) (and (equal "prompt.accepted" (gethash "event" event))
                                                                 (equal text (gethash "text" event))))))
                 (post-prompt "   ")
                 (check "Desktop exposes the server's JSON error for a rejected prompt"
                        (equal "Expected a non-empty text field" (await-notice :post (constantly t))))
                 ;; Cut the SSE stream. The same journal advances before the replacement listener starts.
                 (stop-http-server server)
                 (setf server nil)
                 (close-session session)
                 (setf session (open-session directory))
                 (submit-prompt queue session "fixture/model" "written during disconnect")
                 (setf server (start-web-viewer session queue "fixture/model" :port port))
                 (check "Desktop reconnects to the same session and recovers changes during the gap"
                        (await-notice :snapshot
                                      (lambda (state)
                                        (and (equal session-id (gethash "session_id" state))
                                             (find "written during disconnect" (gethash "events" state)
                                                   :key (lambda (event) (gethash "text" event)) :test #'equal)))))
                 (submit-prompt queue session "fixture/model" "after reconnect")
                 (check "Desktop receives new SSE events after reconnecting"
                        (await-notice :event (lambda (event) (equal "after reconnect" (gethash "text" event)))))))
          (when client (infinity-desktop::stop-desktop-client client))
          (when server (stop-http-server server))
          (when session (close-session session)))))))
