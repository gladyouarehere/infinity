(in-package :cl-user)

(defun git-test-run (argv)
  (let ((process (sb-ext:run-program "git" argv :search t :output :stream :error :stream)))
    (unwind-protect
         (unless (zerop (sb-ext:process-exit-code process))
           (error "git ~{~A~^ ~} failed" argv))
      (sb-ext:process-close process))))

(defun git-test-call (json)
  (dispatch-git-call (concatenate 'string +git-tool-prefix+ json)))

(defun run-git-tools-tests ()
  (with-temp-dir (dir)
    (uiop:with-current-directory (dir)
      (check "git status outside a repository returns a structured error"
             (let ((res (git-test-call "{\"op\":\"status\"}")))
               (and (eq :false (gethash "ok" res))
                    (plusp (gethash "exit_code" res))
                    (stringp (gethash "error" res)))))))

  (with-temp-dir (remote-dir)
    (with-temp-dir (repo-dir)
      (uiop:with-current-directory (remote-dir)
        (git-test-run '("init" "--bare" "-b" "main")))
      (uiop:with-current-directory (repo-dir)
        (git-test-run '("init" "-b" "main"))
        (git-test-run '("config" "user.name" "Test Author"))
        (git-test-run '("config" "user.email" "test@example.com"))
        (git-test-run (list "remote" "add" "origin" (namestring remote-dir)))

        (with-open-file (out "hello.txt" :direction :output :if-does-not-exist :create)
          (write-line "line one" out)
          (write-line "line two" out))
        (with-open-file (out "other.txt" :direction :output :if-does-not-exist :create)
          (write-line "other content" out))

        (let ((status (git-test-call "{\"op\":\"status\"}")))
          (check "git status lists untracked files on main"
                 (and (eq :true (gethash "ok" status))
                      (= 0 (gethash "exit_code" status))
                      (search "main" (gethash "stdout" status))
                      (search "hello.txt" (gethash "stdout" status))
                      (search "other.txt" (gethash "stdout" status)))))

        (let ((status (git-test-call "{\"op\":\"status\",\"paths\":[\"hello.txt\"]}")))
          (check "git status respects paths filter"
                 (and (eq :true (gethash "ok" status))
                      (search "hello.txt" (gethash "stdout" status))
                      (not (search "other.txt" (gethash "stdout" status))))))

        (let ((add (git-test-call "{\"op\":\"add\",\"paths\":[\"hello.txt\"]}")))
          (check "git add stages requested paths"
                 (and (eq :true (gethash "ok" add))
                      (search "A  hello.txt" (gethash "stdout" (git-test-call "{\"op\":\"status\"}"))))))

        (let ((diff (git-test-call "{\"op\":\"diff\",\"staged\":true}")))
          (check "git diff staged shows staged additions"
                 (and (eq :true (gethash "ok" diff))
                      (search "+line one" (gethash "stdout" diff)))))

        (let ((commit (git-test-call "{\"op\":\"commit\",\"message\":\"Initial commit\"}")))
          (check "git commit creates a commit"
                 (and (eq :true (gethash "ok" commit))
                      (search "Initial commit" (gethash "stdout" commit)))))

        (let ((add-all (git-test-call "{\"op\":\"add\",\"all\":true}")))
          (check "git add all stages remaining files"
                 (eq :true (gethash "ok" add-all))))
        (check "second commit succeeds"
               (eq :true (gethash "ok" (git-test-call "{\"op\":\"commit\",\"message\":\"Add other\"}"))))

        (let ((log (git-test-call "{\"op\":\"log\",\"limit\":1}")))
          (check "git log respects limit and oneline default"
                 (and (eq :true (gethash "ok" log))
                      (search "Add other" (gethash "stdout" log))
                      (not (search "Initial commit" (gethash "stdout" log))))))

        (let ((log (git-test-call "{\"op\":\"log\",\"oneline\":false,\"paths\":[\"hello.txt\"]}")))
          (check "git log supports medium format and path filtering"
                 (and (eq :true (gethash "ok" log))
                      (search "Author: Test Author" (gethash "stdout" log))
                      (search "Initial commit" (gethash "stdout" log))
                      (not (search "Add other" (gethash "stdout" log))))))

        (let ((show (git-test-call "{\"op\":\"show\",\"ref\":\"HEAD\",\"stat\":true}")))
          (check "git show inspects HEAD with stat"
                 (and (eq :true (gethash "ok" show))
                      (search "Add other" (gethash "stdout" show))
                      (search "other.txt" (gethash "stdout" show)))))

        (let ((blame (git-test-call "{\"op\":\"blame\",\"path\":\"hello.txt\",\"start_line\":2,\"end_line\":2}")))
          (check "git blame reports authorship for requested line range"
                 (and (eq :true (gethash "ok" blame))
                      (search "Test Author" (gethash "stdout" blame))
                      (search "line two" (gethash "stdout" blame))
                      (not (search "line one" (gethash "stdout" blame))))))

        ;; Working tree edits, diff, restore (staged & unstaged)
        (with-open-file (out "hello.txt" :direction :output :if-exists :supersede)
          (write-line "line one edited" out)
          (write-line "line two" out))
        (let ((diff (git-test-call "{\"op\":\"diff\",\"paths\":[\"hello.txt\"]}")))
          (check "git diff shows unstaged edits"
                 (and (eq :true (gethash "ok" diff))
                      (search "-line one" (gethash "stdout" diff))
                      (search "+line one edited" (gethash "stdout" diff)))))

        (check "git add stages edited file"
               (eq :true (gethash "ok" (git-test-call "{\"op\":\"add\",\"paths\":[\"hello.txt\"]}"))))
        (check "git restore staged unstages file without discarding edits"
               (and (eq :true (gethash "ok" (git-test-call "{\"op\":\"restore\",\"staged\":true,\"paths\":[\"hello.txt\"]}")))
                    (search "line one edited" (uiop:read-file-string "hello.txt"))))
        (check "git restore discards unstaged edits"
               (and (eq :true (gethash "ok" (git-test-call "{\"op\":\"restore\",\"paths\":[\"hello.txt\"]}")))
                    (equal (format nil "line one~%line two~%") (uiop:read-file-string "hello.txt"))))

        ;; Stash push, list, pop
        (with-open-file (out "hello.txt" :direction :output :if-exists :supersede)
          (write-line "stashed line" out))
        (check "git stash push saves working changes"
               (and (eq :true (gethash "ok" (git-test-call "{\"op\":\"stash\",\"action\":\"push\",\"message\":\"wip edit\"}")))
                    (search "line one" (uiop:read-file-string "hello.txt"))))
        (check "git stash list shows saved stash"
               (let ((list-res (git-test-call "{\"op\":\"stash\",\"action\":\"list\"}")))
                 (and (eq :true (gethash "ok" list-res))
                      (search "wip edit" (gethash "stdout" list-res)))))
        (check "git stash apply restores changes and keeps the stash"
               (and (eq :true (gethash "ok" (git-test-call "{\"op\":\"stash\",\"action\":\"apply\"}")))
                    (search "stashed line" (uiop:read-file-string "hello.txt"))
                    (search "wip edit" (gethash "stdout" (git-test-call "{\"op\":\"stash\",\"action\":\"list\"}")))))
        (git-test-run '("restore" "hello.txt"))
        (check "git stash pop restores working changes"
               (and (eq :true (gethash "ok" (git-test-call "{\"op\":\"stash\",\"action\":\"pop\",\"ref\":\"stash@{0}\"}")))
                    (search "stashed line" (uiop:read-file-string "hello.txt"))))
        (git-test-call "{\"op\":\"restore\",\"paths\":[\"hello.txt\"]}")

        (with-open-file (out "scratch.txt" :direction :output)
          (write-line "disposable" out))
        (git-test-run '("stash" "push" "--include-untracked" "-m" "drop fixture"))
        (check "git stash drop removes the entry without applying it"
               (and (eq :true (gethash "ok" (git-test-call "{\"op\":\"stash\",\"action\":\"drop\"}")))
                    (equal "" (gethash "stdout" (git-test-call "{\"op\":\"stash\",\"action\":\"list\"}")))
                    (null (probe-file "scratch.txt"))))

        ;; Branch & checkout
        (check "git checkout create makes and switches to a new branch"
               (eq :true (gethash "ok" (git-test-call "{\"op\":\"checkout\",\"ref\":\"feature\",\"create\":true}"))))
        (let ((branches (git-test-call "{\"op\":\"branch\"}")))
          (check "git branch lists created branch as current"
                 (and (eq :true (gethash "ok" branches))
                      (search "* feature" (gethash "stdout" branches))
                      (search "main" (gethash "stdout" branches)))))
        (check "git checkout switches back to main"
               (eq :true (gethash "ok" (git-test-call "{\"op\":\"checkout\",\"ref\":\"main\"}"))))

        ;; Push, fetch, pull against local bare remote
        (check "git push pushes main to local bare remote"
               (eq :true (gethash "ok" (git-test-call "{\"op\":\"push\",\"remote\":\"origin\",\"branch\":\"main\",\"set_upstream\":true}"))))
        (check "git fetch succeeds against local bare remote"
               (eq :true (gethash "ok" (git-test-call "{\"op\":\"fetch\",\"remote\":\"origin\",\"prune\":true}"))))
        (check "git pull succeeds when up to date"
               (eq :true (gethash "ok" (git-test-call "{\"op\":\"pull\",\"remote\":\"origin\",\"branch\":\"main\"}"))))

        ;; Truncation
        (let ((*git-max-output-chars* 12))
          (let ((res (git-test-call "{\"op\":\"log\",\"oneline\":false}")))
            (check "git output exceeding max chars is bounded and marked truncated"
                   (and (eq :true (gethash "ok" res))
                        (eq :true (gethash "truncated" res))
                        (= 12 (length (gethash "stdout" res)))))))

        ;; Timeout
        (let ((slow-git (merge-pathnames "fake-git.sh" remote-dir)))
          (with-open-file (out slow-git :direction :output :if-exists :supersede)
            (format out "#!/bin/sh~%exec sleep 5~%"))
          (sb-posix:chmod (namestring slow-git) #o755)
          (let ((*git-binary* (namestring slow-git))
                (*git-tool-timeout-seconds* 0.2d0))
            (let ((res (git-test-call "{\"op\":\"status\"}")))
              (check "hung git command is killed on timeout"
                     (search "timed out" (or (gethash "error" res) ""))))
            (with-open-file (out slow-git :direction :output :if-exists :overwrite)
              (format out "#!/bin/sh~%sleep 2 >&2 &~%exit 0~%"))
            (let* ((start (get-internal-real-time))
                   (res (git-test-call "{\"op\":\"status\"}")))
              (check "git times out when a helper holds an output pipe open after git exits"
                     (and (search "timed out" (or (gethash "error" res) ""))
                          (< (elapsed-ms start) 1800))))))

        ;; Cancellation
        (let ((token (make-worker-cancellation)))
          (cancel-worker token)
          (check "cancelled worker aborts before spawning git"
                 (handler-case
                     (let ((*worker-cancellation* token))
                       (git-test-call "{\"op\":\"status\"}")
                       nil)
                   (worker-cancelled-error () t))))

        ;; Environment hygiene
        (check "git child environment sets non-interactive variables and strips provider secrets"
               (let ((env (git-child-environment)))
                 (and (member "GIT_TERMINAL_PROMPT=0" env :test #'string=)
                      (member "GIT_PAGER=cat" env :test #'string=)
                      (member "GIT_EDITOR=true" env :test #'string=)
                      (notany (lambda (entry)
                                (and (>= (length entry) 19)
                                     (string= "OPENROUTER_API_KEY=" entry :end2 19)))
                              env))))

        ;; Validation and injection defense
        (dolist (bad '("123"
                       "{\"op\":\"unknown\"}"
                       "{\"op\":\"status\",\"extra\":1}"
                       "{\"op\":\"diff\",\"ref\":\"--exec=id\"}"
                       "{\"op\":\"log\",\"limit\":0}"
                       "{\"op\":\"log\",\"limit\":999}"
                       "{\"op\":\"log\",\"oneline\":\"yes\"}"
                       "{\"op\":\"blame\",\"path\":\"hello.txt\",\"start_line\":5,\"end_line\":2}"
                       "{\"op\":\"add\"}"
                       "{\"op\":\"add\",\"all\":true,\"paths\":[\"hello.txt\"]}"
                       "{\"op\":\"add\",\"paths\":[\"../escape\"]}"
                       "{\"op\":\"add\",\"paths\":[\"/etc/passwd\"]}"
                       "{\"op\":\"add\",\"paths\":[\".git/config\"]}"
                       "{\"op\":\"add\",\"paths\":[\":(top)hello.txt\"]}"
                       "{\"op\":\"restore\",\"paths\":[]}"
                       "{\"op\":\"commit\",\"message\":\"   \"}"
                       "{\"op\":\"checkout\",\"ref\":\"-b\"}"
                       "{\"op\":\"checkout\",\"ref\":\"main\",\"start_point\":\"HEAD\"}"
                       "{\"op\":\"stash\",\"action\":\"drop\",\"message\":\"nope\"}"
                       "{\"op\":\"stash\",\"action\":\"push\",\"ref\":\"stash@{0}\"}"
                       "{\"op\":\"push\",\"remote\":\"--upload-pack=id\"}"
                       "{\"op\":\"push\",\"remote\":\"origin\",\"branch\":\"+main\"}"
                       "{\"op\":\"push\",\"remote\":\"origin\",\"branch\":\":main\"}"
                       "{\"op\":\"push\",\"branch\":\"main\"}"))
          (check (format nil "invalid git call rejected: ~A" bad)
                 (stringp (gethash "error" (git-test-call bad)))))

        ;; Integration with call-with-file-tools loop
        (let ((round 0) (request (jobj "messages" #())))
          (check "split [[git]] marker dispatches git tool without leaking prefix"
                 (equal "clean repo"
                        (with-output-to-string (out)
                          (call-with-file-tools
                           (lambda (req emit)
                             (if (= 1 (incf round))
                                 (progn (funcall emit :text "[[gi")
                                        (funcall emit :text "t]]{\"op\":\"status\"}"))
                                 (let ((content (gethash "content" (aref (gethash "messages" req) 1))))
                                   (check "git tool result reaches model"
                                          (and (search "Git tool result" content)
                                               (search "\"ok\":true" content)))
                                   (funcall emit :text "clean repo")))
                             (funcall emit :done nil))
                           request (lambda (v) (write-string v out)))))))

        (let ((round 0) (resets 0))
          (call-with-file-tools
           (lambda (req emit)
             (case (incf round)
               (1 (funcall emit :text (format nil "Let me commit this.~%~%[[git]]{\"op\":\"commit\",\"message\":\"blocked\"}")))
               (2 (check "prose-prefixed git write gets a format correction"
                         (search "No tool was run" (gethash "content" (aref (gethash "messages" req) 1))))
                  (funcall emit :text (format nil "Checking status.~%~%[[git]]{\"op\":\"status\"}")))
               (3 (check "narrated read-only git status executes cleanly"
                         (search "\"op\":\"status\"" (gethash "content" (aref (gethash "messages" req) 3))))
                  (funcall emit :text (format nil "Checking stashes.~%~%[[git]]{\"op\":\"stash\",\"action\":\"list\"}")))
               (4 (check "narrated git stash list executes as read-only"
                         (search "\"op\":\"stash\"" (gethash "content" (aref (gethash "messages" req) 5))))
                  (funcall emit :text "All checked")))
             (funcall emit :done nil))
           (jobj "messages" #()) #'identity nil (lambda () (incf resets)))
          (check "narrated git retries complete and trigger output resets"
                 (and (= round 4) (= resets 3))))

        (let ((round 0) (request (jobj "messages" #())))
          (call-with-file-tools
           (lambda (req emit)
             (case (incf round)
               (1 (funcall emit :text "[[file]]{\"op\":\"list\"}"))
               (2 (check "file tool works in mixed loop"
                         (search "hello.txt" (gethash "content" (aref (gethash "messages" req) 1))))
                  (funcall emit :text "[[git]]{\"op\":\"log\",\"limit\":1}"))
               (t (check "git tool works alongside file tool in same loop"
                         (search "Add other" (gethash "content" (aref (gethash "messages" req) 3))))
                  (funcall emit :text "both worked")))
             (funcall emit :done nil))
           request #'identity))

        (check "orchestrator and subagent prompts advertise [[git]]"
               (and (search +git-tool-prefix+ (orchestrator-system-prompt))
                    (search +git-tool-prefix+ +subagent-system-prompt+)))))))
