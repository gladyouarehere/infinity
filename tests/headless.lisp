(in-package #:cl-user)

(defun headless-test-run (dir &rest args)
  (sb-ext:run-program
   "/bin/sh" (list* "-c" "exec 0<&-; exec \"$@\"" "headless-test"
                   (namestring sb-ext:*runtime-pathname*) "--script" "boot.lisp" args)
   :directory dir :input nil :output :stream :error :output :wait nil
   ;; Only the fixture curl is available to the harness, with no real credentials.
   :environment (list (format nil "PATH=~Abin" (namestring dir))
                      "INFINITY_PORT=0" "INFINITY_PROVIDER=openrouter"
                      "OPENROUTER_API_KEY=offline-fixture" "OPENROUTER_MODEL=fixture/model")))

(defun headless-test-port (process)
  (let ((prefix "Infinity | page: http://127.0.0.1:") (lines '()))
    (sb-ext:with-timeout 5
      (loop for line = (read-line (sb-ext:process-output process) nil)
            while line
            when (eql 0 (search prefix line))
              return (parse-integer line :start (length prefix) :junk-allowed t)
            do (push line lines)
            finally (error "Headless boot did not advertise its HTTP service:~%~{~A~%~}"
                           (nreverse lines))))))

(defun headless-test-submit (port text)
  (let ((response (http-test-request port "/api/prompts" :method "POST"
                                     :content-type "application/json"
                                     :data (json-encode (jobj "text" text)))))
    (check "Headless HTTP accepts a queued prompt" (search "HTTP/1.1 202 " response))
    (json-decode (subseq response (1+ (position #\Newline response :from-end t))))))

(defun run-headless-tests ()
  (with-temp-dir (dir)
    (let ((root (merge-pathnames "../" *tests-directory*))
          (bin (merge-pathnames "bin/" dir)))
      (dolist (path (list* "boot.lisp" "src/load.lisp" +core-source-files+))
        (let ((dest (merge-pathnames path dir)))
          (ensure-directories-exist dest)
          (uiop:copy-file (merge-pathnames path root) dest)))
      (ensure-directories-exist (merge-pathnames "curl" bin))
      (write-mock-cli-script
       bin "curl" "#!/bin/sh
while IFS= read -r line; do request=$line; done
printf '%s\\n\\n' 'HTTP/1.1 200 OK'
case $request in
  *'hold for shutdown'*)
    printf '%s\\n\\n' 'data: {\"choices\":[{\"delta\":{\"content\":\"fixture waiting\"}}]}'
    exec /bin/sleep 8 ;;
  *'complete fixture turn'*)
    printf '%s\\n\\n' 'data: {\"choices\":[{\"delta\":{\"content\":\"fixture reply\"}}]}' 'data: [DONE]' ;;
  *) exit 2 ;;
esac
")
      (write-mock-cli-script bin "xdg-open" "#!/bin/sh
: > browser-launched
")
      (let ((process (headless-test-run dir "--headless")))
        (unwind-protect
             (let* ((port (headless-test-port process))
                    (state (web-test-snapshot port))
                    (reply (headless-test-submit port "complete fixture turn"))
                    (cursor (gethash "cursor" reply)))
               (check "Headless boot with fd 0 closed serves the session API"
                      (equal (gethash "session_id" state) (gethash "session_id" reply)))
               (with-web-test-stream (input port cursor)
                 (check-web-event input (+ cursor 1) "assistant.delta" "fixture reply")
                 (check-web-event input (+ cursor 2) "assistant.completed" "fixture reply"))
               (let* ((pending (headless-test-submit port "hold for shutdown"))
                      (cursor (gethash "cursor" pending)))
                 (with-web-test-stream (input port cursor)
                   (check-web-event input (+ cursor 1) "assistant.delta" "fixture waiting")
                   (sb-ext:process-kill process sb-posix:sigterm)
                   (sb-ext:with-timeout 3 (sb-ext:process-wait process)))
                 (check "Headless SIGTERM exits cleanly" (eql 0 (sb-ext:process-exit-code process)))
                 (let ((session (open-session (merge-pathnames ".infinity/" dir))))
                   (unwind-protect
                        (check "SIGTERM cancels the active provider turn before closing the journal"
                               (loop for event across (session-events session)
                                     thereis (and (equal "task.status" (gethash "event" event))
                                                  (equal "cancelled" (gethash "status" event))
                                                  (equal (gethash "turn_id" pending)
                                                         (gethash "turn_id" event)))))
                     (close-session session))))
               (check "Explicit headless mode does not launch a browser"
                      (not (probe-file (merge-pathnames "browser-launched" dir)))))
          (when (sb-ext:process-alive-p process)
            (sb-ext:process-kill process sb-posix:sigkill)
            (sb-ext:process-wait process))
          (sb-ext:process-close process))))))
