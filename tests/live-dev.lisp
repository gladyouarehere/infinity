(in-package #:cl-user)

(defun run-live-dev-tests ()
  (with-temp-dir (dir)
    (let* ((socket (sb-ext:native-namestring (merge-pathnames "live.sock" dir)))
           (script (merge-pathnames "child.lisp" dir))
           (system (truename (merge-pathnames "../infinity-live.asd" *tests-directory*)))
           (insecure (sb-ext:native-namestring (merge-pathnames "insecure" dir)))
           (link (sb-ext:native-namestring (merge-pathnames "link" dir)))
           (existing (merge-pathnames "existing" dir))
           (old-gui (sb-ext:posix-getenv "INFINITY_GUI_SOCKET")))
      (sb-posix:mkdir insecure #o700)
      (sb-posix:chmod insecure #o755)
      (check "live-dev refuses an accessible socket parent"
             (handler-case (progn (infinity-live:stop-server (infinity-live:start-server
                                                             (concatenate 'string insecure "/live.sock"))) nil)
               (error () t)))
      (sb-posix:symlink (sb-ext:native-namestring dir) link)
      (check "live-dev does not follow symlink directories"
             (handler-case (progn (infinity-live:stop-server (infinity-live:start-server
                                                             (concatenate 'string link "/other.sock"))) nil)
               (error () t)))
      (with-open-file (out existing :direction :output) (write-line "keep" out))
      (check "live-dev never replaces an existing file"
             (and (handler-case (progn (infinity-live:stop-server (infinity-live:start-server existing)) nil)
                    (error () t))
                  (with-open-file (in existing) (equal "keep" (read-line in)))))
      (let* ((replacement (merge-pathnames "replacement.sock" dir))
             (server (infinity-live:start-server replacement)))
        (unwind-protect
             (progn
               (sb-posix:unlink replacement)
               (with-open-file (out replacement :direction :output) (write-line "keep" out)))
          (infinity-live:stop-server server))
        (check "stopping live dev does not unlink a replacement file"
               (with-open-file (in replacement) (equal "keep" (read-line in)))))
      (with-open-file (out script :direction :output)
        (format out "(require :asdf)~%(asdf:load-asd ~S)~%(asdf:load-system :infinity-live)~%" system)
        (format out "(let ((server (infinity-live:start-server ~S)))~%" socket)
        (format out "  (unwind-protect (progn (write-line \"READY\") (finish-output) (read-line *standard-input* nil))~%")
        (format out "    (infinity-live:stop-server server)))~%"))
      (let* ((child (sb-ext:run-program "sbcl" (list "--script" (sb-ext:native-namestring script))
                                       :search t :wait nil :input :stream :output :stream :error *error-output*))
             (in (sb-ext:process-input child)))
        (unwind-protect
             (progn
               (sb-ext:with-timeout 10
                 (loop for line = (read-line (sb-ext:process-output child) nil)
                       until (equal line "READY")
                       do (unless line (error "Live-dev child did not start."))))
               (sb-posix:setenv "INFINITY_GUI_SOCKET" socket 1)
               (let* ((status (dispatch-gui-call "[[gui]]{\"op\":\"status\"}"))
                      (pid (gethash "pid" status))
                      (defined (infinity-live:request
                                socket (jobj "op" "eval" "code"
                                             "(defun live-dev-test-double (x) (* 2 x)) (not (fboundp 'find-command))")))
                      (evaluated (dispatch-gui-call
                                  "[[gui]]{\"op\":\"eval\",\"code\":\"(progn (write-string \\\"hello\\\") (warn \\\"note\\\") (live-dev-test-double 21))\"}"))
                      (symbol (infinity-live:request socket (jobj "op" "inspect" "symbol" "live-dev-test-double"))))
                 (check "GUI targets the separate library-only SBCL PID"
                        (and (equal "gui" (gethash "scope" status))
                             (eq :true (gethash "available" status))
                             (equal (sb-posix:getcwd) (gethash "cwd" status))
                             (eql pid (sb-ext:process-pid child))
                             (/= pid (sb-posix:getpid))
                             (equalp #("T") (gethash "values" defined))))
                 (check "a definition can be evaluated and inspected without restarting the image"
                        (and (eql pid (gethash "pid" evaluated))
                             (equalp #("42") (gethash "values" evaluated))
                             (equal "hello" (gethash "stdout" evaluated))
                             (search "note" (aref (gethash "warnings" evaluated) 0))
                             (eq :true (gethash "found" symbol))
                             (equal "function" (gethash "kind" symbol))))
                 (let ((failure (dispatch-gui-call "[[gui]]{\"op\":\"inspect\",\"symbol\":\"nonexistent-live-dev-test-symbol\"}"))
                       (escape (dispatch-gui-call "[[gui]]{\"op\":\"status\",\"path\":\"/tmp/wrong\"}")))
                   (check "GUI preserves remote errors and rejects caller-supplied paths"
                          (and (eq :false (gethash "ok" failure))
                               (eq :true (gethash "available" failure))
                               (stringp (gethash "error" failure))
                               (eq :false (gethash "ok" escape))
                               (eq :false (gethash "available" escape))))))
               (let ((timed-out (infinity-live:request socket (jobj "op" "eval" "code" "(loop)" "timeout" 1)))
                     (status (infinity-live:request socket (jobj "op" "status"))))
                 (check "socket eval times out without stopping the image"
                        (and (eq :false (gethash "ok" timed-out))
                             (eq :true (gethash "timed_out" timed-out))
                             (eql (sb-ext:process-pid child) (gethash "pid" status)))))
               (terpri in)
               (finish-output in)
               (sb-ext:with-timeout 5 (sb-ext:process-wait child))
               (check "stopping live dev removes the socket"
                      (and (eql 0 (sb-ext:process-exit-code child))
                           (not (probe-file socket)))))
          (when (sb-ext:process-alive-p child)
            (sb-ext:process-kill child 9)
            (sb-ext:process-wait child))
          (sb-ext:process-close child)
          (if old-gui
              (sb-posix:setenv "INFINITY_GUI_SOCKET" old-gui 1)
              (sb-posix:unsetenv "INFINITY_GUI_SOCKET")))))))
