(in-package #:cl-user)

(defun process-test-call (obj)
  (dispatch-process-call (concatenate 'string +process-tool-prefix+ (json-encode obj))))

(defun run-process-tools-tests ()
  (with-temp-dir (dir)
    (uiop:with-current-directory (dir)
      (ensure-directories-exist "sub/")
      ;; Basic execution with args and stdout
      (let ((res (process-test-call (jobj "op" "run" "program" "printf" "args" #("hello %s" "world")))))
        (check "process run captures stdout and exit code 0"
               (and (null (gethash "error" res))
                    (eql 0 (gethash "exit_code" res))
                    (eq :false (gethash "timed_out" res))
                    (equal "hello world" (gethash "stdout" res))
                    (equal "" (gethash "stderr" res)))))
      (check "process run treats an omitted op as run"
             (equal "hi" (gethash "stdout" (process-test-call (jobj "program" "printf" "args" #("hi"))))))
      (let* ((*process-scope* (make-process-scope))
             (res (process-test-call (jobj "op" "run" "program" "sh"
                                           "args" #("-c" "setsid sleep 300 >/dev/null 2>&1 & echo $!"))))
             (pid (parse-integer (gethash "stdout" res) :junk-allowed t)))
        (check "a detached child of a response loop is found and stopped when the loop ends"
               (and pid
                    (member pid (process-scope-pids (car *process-scope*)))
                    (member pid (stop-process-scope *process-scope*))
                    (null (process-scope-pids (car *process-scope*))))))
      ;; Native-Lisp-first hints nudge against shells/inline scripts/userland utilities
      (check "process-native-lisp-hint nudges on shells, inline scripts, and re-implementable CLI utilities, not project runtimes"
             (and (search "infinity_lisp" (process-native-lisp-hint "bash" '("-c" "ls")))
                  (stringp (process-native-lisp-hint "/usr/bin/nmap" '("-p" "80" "127.0.0.1")))
                  (search "infinity_lisp" (process-native-lisp-hint "python3" '("-c" "print(1)")))
                  (stringp (process-native-lisp-hint "xxd" '("/tmp/a.png")))
                  (stringp (process-native-lisp-hint "jq" '(".a")))
                  (null (process-native-lisp-hint "pytest" '("-q")))
                  (null (process-native-lisp-hint "cargo" '("test")))
                  (search "one-off work" (process-native-lisp-hint "jq" '(".a")))))
      ;; Stdin, stderr, and nonzero exit code (and shell hint attached to result)
      (let ((res (process-test-call (jobj "op" "run" "program" "sh"
                                          "args" #("-c" "cat; echo errline >&2; exit 7")
                                          "stdin" "from-stdin"))))
        (check "process run feeds stdin, separates stdout/stderr/exit code, and attaches lisp_first_hint on shells"
               (and (eql 7 (gethash "exit_code" res))
                    (eq :false (gethash "ok" res))
                    (equal "from-stdin" (gethash "stdout" res))
                    (search "errline" (gethash "stderr" res))
                    (stringp (gethash "lisp_first_hint" res)))))
      ;; Workspace cwd validation
      (let ((ok-cwd (process-test-call (jobj "op" "run" "program" "pwd" "cwd" "sub")))
            (bad-cwd (process-test-call (jobj "op" "run" "program" "pwd" "cwd" ".."))))
        (check "process run honors workspace cwd and rejects parent traversal"
               (and (eql 0 (gethash "exit_code" ok-cwd))
                    (search "/sub" (gethash "stdout" ok-cwd))
                    (stringp (gethash "error" bad-cwd)))))
      ;; Timeout enforcement
      (let ((res (process-test-call (jobj "op" "run" "program" "sleep" "args" #("10") "timeout" 1))))
        (check "process run terminates commands exceeding timeout"
               (and (eq :true (gethash "timed_out" res))
                    (not (eql 0 (gethash "exit_code" res))))))
      ;; Provider credential stripping
      (let ((old-key (sb-ext:posix-getenv "OPENROUTER_API_KEY")))
        (unwind-protect
             (progn
               (sb-posix:setenv "OPENROUTER_API_KEY" "secret-sentinel-key" 1)
               (let ((res (process-test-call (jobj "op" "run" "program" "env"))))
                 (check "process run strips OPENROUTER_API_KEY from child environment"
                        (and (eql 0 (gethash "exit_code" res))
                             (not (search "secret-sentinel-key" (gethash "stdout" res)))))))
          (if old-key
              (sb-posix:setenv "OPENROUTER_API_KEY" old-key 1)
              (sb-posix:unsetenv "OPENROUTER_API_KEY"))))
      ;; Cancellation stops a running child promptly
      (let* ((token (make-worker-cancellation))
             (cancelled nil)
             (thread (sb-thread:make-thread
                      (lambda ()
                        (let ((*worker-cancellation* token))
                          (handler-case
                              (process-test-call (jobj "op" "run" "program" "sleep" "args" #("30") "timeout" 30))
                            (worker-cancelled-error () (setf cancelled t))))))))
        (sleep 0.1)
        (cancel-worker token)
        (sb-thread:join-thread thread :timeout 3)
        (check "worker cancellation aborts an in-flight process tool immediately"
               cancelled)))))
