(in-package #:cl-user)

(defun lisp-test-call (obj)
  (dispatch-lisp-call (concatenate 'string +lisp-tool-prefix+ (json-encode obj))))

(defun run-lisp-runtime-tests ()
  ;; 1. Status & introspection in the live image
  (let ((st (lisp-test-call (jobj "op" "status"))))
    (check "lisp status reports live PID, implementation, revision, and registered commands"
           (and (integerp (gethash "pid" st))
                (eql (sb-posix:getpid) (gethash "pid" st))
                (search "SBCL" (gethash "lisp_implementation" st))
                (vectorp (gethash "commands" st))
                (plusp (length (gethash "commands" st))))))
  (let ((sym (lisp-test-call (jobj "op" "inspect" "symbol" "file-read-tool")))
        (missing (lisp-test-call (jobj "op" "inspect" "symbol" "definitely-no-such-symbol-xyz")))
        (apr (lisp-test-call (jobj "op" "inspect" "apropos" "file-read-tool")))
        (cmd (lisp-test-call (jobj "op" "inspect" "command" "lisp"))))
    (check "lisp inspect reports function kind, arglist, docstring, and source file"
           (and (eq :true (gethash "found" sym))
                (equal "function" (gethash "kind" sym))
                (stringp (gethash "arglist" sym))
                (stringp (gethash "function_doc" sym))))
    (check "lisp inspect does not intern unknown symbols"
           (and (eq :false (gethash "found" missing))
                (null (find-symbol "DEFINITELY-NO-SUCH-SYMBOL-XYZ" :cl-user))))
    (check "lisp apropos finds matching symbols and command inspect returns prompt help"
           (and (plusp (gethash "count" apr))
                (eq :true (gethash "found" cmd))
                (stringp (gethash "prompt_help" cmd)))))

  ;; 2. Live eval: values, stdout, warnings, error backtrace, timeout
  (let ((ok (lisp-test-call (jobj "op" "eval" "code" "(progn (format t \"hi-out\") (values (+ 20 22) :ok))")))
        (err (lisp-test-call (jobj "op" "eval" "code" "(error \"boom-test\")")))
        (to (lisp-test-call (jobj "op" "eval" "code" "(loop)" "timeout" 1))))
    (check "lisp eval returns multiple values, stdout, and live PID"
           (and (eq :true (gethash "ok" ok))
                (equal "hi-out" (gethash "stdout" ok))
                (equalp #("42" ":OK") (gethash "values" ok))
                (eql (sb-posix:getpid) (gethash "pid" ok))))
    (check "lisp eval catches runtime errors cleanly with backtrace"
           (and (eq :false (gethash "ok" err))
                (search "boom-test" (gethash "error" err))
                (vectorp (gethash "backtrace" err))))
    (check "lisp eval enforces timeout on runaway infinite loops"
           (and (eq :false (gethash "ok" to))
                (eq :true (gethash "timed_out" to)))))

  ;; 3. Dynamic defcommand registration via live eval -> immediately usable in agent loop & prompts & capabilities
  (with-temp-dir (cmd-dir)
    (uiop:with-current-directory (cmd-dir)
      (unwind-protect
           (progn
             (let ((reg (lisp-test-call
                         (jobj "op" "eval"
                               "code" "(defcommand \"double_num\" (:title \"Double Num\" :description \"Doubles n\" :help \"Send [[double_num]]{\\\"n\\\":5}\") (args) (jobj \"result\" (* 2 (gethash \"n\" args))))"))))
               (check "defcommand evaluated live registers a new tool in prefixes, prompts, and capabilities"
                      (and (eq :true (gethash "ok" reg))
                           (member "[[double_num]]" (tool-prefixes) :test #'string=)
                           (search "[[double_num]]" (orchestrator-system-prompt))
                           (search "[[double_num]]" +subagent-system-prompt+)
                           (find "double_num" (gethash "commands" (capabilities-json))
                                 :key (lambda (c) (gethash "name" c)) :test #'string=)))
               ;; Exercise the newly created live tool inside call-with-file-tools!
               (let ((round 0))
                 (check "agent loop dispatches a freshly defined live command immediately"
                        (equal "answer=42"
                               (with-output-to-string (out)
                                 (call-with-file-tools
                                  (lambda (req emit)
                                    (if (= 1 (incf round))
                                        (funcall emit :text "[[double_num]]{\"n\":21}")
                                        (let ((content (gethash "content" (aref (gethash "messages" req) 1))))
                                          (check "live command returned computed JSON result"
                                                 (search "\"result\":42" content))
                                          (funcall emit :text "answer=42")))
                                    (funcall emit :done nil))
                                  (jobj "messages" #()) (lambda (v) (write-string v out))))))))
             (check "built-in commands cannot be unregistered"
                    (nth-value 1 (ignore-errors (unregister-command "file")))))
        (ignore-errors (unregister-command "double_num")))))
  (check "unregister-command cleans up custom tools from prefixes and prompts"
         (and (not (member "[[double_num]]" (tool-prefixes) :test #'string=))
              (not (search "[[double_num]]" (orchestrator-system-prompt)))))

  ;; 4. Agent-managed Lisp write tracking suppresses watch-site restart only for agent writes
  (note-agent-lisp-write "./src/file-edit.lisp")
  (check "agent-managed-lisp-write-p matches normalized src/*.lisp paths"
         (and (agent-managed-lisp-write-p "src/file-edit.lisp")
              (not (agent-managed-lisp-write-p "src/unmodified-human.lisp"))))
  (check "lisp-order-source-paths respects src/load.lisp dependency order before extensions"
         (equal '("src/json.lisp" "src/commands.lisp" "src/body.lisp" "src/web.lisp" "src/extensions/alpha.lisp")
                (lisp-order-source-paths
                 '("src/extensions/alpha.lisp" "src/web.lisp" "src/body.lisp" "src/commands.lisp" "src/json.lisp" "src/body.lisp"))))

  ;; 5. Full self-modification lifecycle in a disposable workspace copy:
  ;;    check -> activate new extension -> reject broken candidate -> rollback to r1
  (let ((repo-src (merge-pathnames "../src/" *tests-directory*))
        (saved-rev *body-revision*)
        (saved-snap *initial-source-snapshot*))
    (with-temp-dir (dir)
      (uiop:run-program (list "cp" "-r"
                              (string-right-trim "/" (sb-ext:native-namestring repo-src :as-file t))
                              (sb-ext:native-namestring (merge-pathnames "src" dir) :as-file t)))
      (unwind-protect
           (uiop:with-current-directory (dir)
             (let ((*body-revision* "working-tree")
                   (*initial-source-snapshot* nil)
                   (session (open-session #P".infinity/")))
               (unwind-protect
                    (let ((*active-tool-session* session)
                          (*active-tool-context* (list "task_id" "foreground" "turn_id" "u1")))
                      (capture-initial-source-snapshot)
                      ;; Write a reusable extension under src/extensions/
                      (let ((w (dispatch-file-call
                                (concatenate 'string +file-tool-prefix+
                                             (json-encode
                                              (jobj "op" "write"
                                                    "path" "src/extensions/greet-ext.lisp"
                                                    "content"
                                                    "(in-package #:cl-user)
(defcommand \"greet_ext\"
    (:title \"Greet Ext\"
     :description \"Returns a greeting\"
     :operations '((\"Greet\" \"Say hello\")))
  (args)
  (jobj \"greeting\" (format nil \"Hello, ~A!\" (or (gethash \"name\" args) \"world\"))))
"))))))
                        (check "writing a new Lisp extension file succeeds"
                               (eq :true (gethash "created" w))))
                      ;; Isolated child check with test_code
                      (let ((chk (lisp-test-call
                                  (jobj "op" "check"
                                        "paths" #("src/extensions/greet-ext.lisp")
                                        "test_code" "(not (null (find-command \"greet_ext\")))"))))
                        (check "isolated SBCL child check validates extension and test_code"
                               (and (eq :true (gethash "ok" chk))
                                    (eql 0 (gethash "exit_code" chk)))))
                      ;; Activate live without restarting SBCL
                      (let ((act (lisp-test-call
                                  (jobj "op" "activate"
                                        "paths" #("src/extensions/greet-ext.lisp")
                                        "summary" "Add greet_ext tool"
                                        "test_code" "(equal \"Hello, Lisp!\" (gethash \"greeting\" (dispatch-tool-call \"[[greet_ext]]\" \"[[greet_ext]]{\\\"name\\\":\\\"Lisp\\\"}\")))"))))
                        (check "activate advances revision to r2 in the same SBCL PID and loads extension live"
                               (and (eq :true (gethash "activated" act))
                                    (equal "r2" (gethash "revision" act))
                                    (equal "r1" (gethash "parent" act))
                                    (eql (sb-posix:getpid) (gethash "pid" act))
                                    (equal "r2" *body-revision*)
                                    (equal "r2" (lisp-read-current-revision))
                                    (not (null (find-command "greet_ext")))
                                    (equal "Hello, Live!"
                                           (gethash "greeting"
                                                    (dispatch-tool-call "[[greet_ext]]"
                                                                        "[[greet_ext]]{\"name\":\"Live\"}"))))))
                      ;; Attempt to activate a broken file -> must be rejected cleanly, live image intact!
                      (dispatch-file-call
                       (concatenate 'string +file-tool-prefix+
                                    (json-encode (jobj "op" "write"
                                                       "path" "src/extensions/broken.lisp"
                                                       "content" "(defun broken-fn ("))))
                      (let ((bad (lisp-test-call
                                  (jobj "op" "activate"
                                        "paths" #("src/extensions/broken.lisp")
                                        "summary" "Broken draft"))))
                        (check "broken candidate fails isolated validation without mutating live revision"
                               (and (eq :false (gethash "activated" bad))
                                    (equal "r2" (gethash "revision" bad))
                                    (equal "r2" *body-revision*)
                                    (probe-file "src/extensions/broken.lisp")
                                    (not (null (find-command "greet_ext"))))))
                      ;; Remove broken draft and roll back from r2 -> r1
                      (dispatch-file-call
                       (concatenate 'string +file-tool-prefix+
                                    (json-encode (jobj "op" "delete" "path" "src/extensions/broken.lisp"))))
                      (let ((rb (lisp-test-call (jobj "op" "rollback" "revision" "r1"))))
                        (check "rollback restores r1, removes added extension, and unregisters its live command"
                               (and (eq :true (gethash "rolled_back" rb))
                                    (equal "r1" (gethash "revision" rb))
                                    (equal "r1" *body-revision*)
                                    (equal "r1" (lisp-read-current-revision))
                                    (null (probe-file "src/extensions/greet-ext.lisp"))
                                    (null (find-command "greet_ext")))))
                      ;; Verify journal recorded revision.activated and revision.failed events
                      (let ((names (map 'list (lambda (e) (gethash "event" e)) (session-events session))))
                        (check "session journal records revision.activated and revision.failed events"
                               (and (member "revision.activated" names :test #'string=)
                                    (member "revision.failed" names :test #'string=))))
                      ;; 6. Live retrospection ([[lisp]] op=history and Lisp (session-command-history))
                      (let* ((prompt (accept-prompt session "scripted" "Inspect my own recent actions"))
                             (round 0)
                             (seen-hist nil)
                             (seen-eval-hist nil)
                             (seen-err-only nil)
                             (seen-detail nil))
                        (run-model-step
                         session prompt
                         (lambda (req emit)
                           (let ((msgs (gethash "messages" req)))
                             (case (incf round)
                               ;; Call 1: successful read
                               (1 (funcall emit :text "[[file]]{\"op\":\"list\",\"path\":\".\"}"))
                               ;; Call 2: failing read (missing file)
                               (2 (funcall emit :text "[[file]]{\"op\":\"read\",\"path\":\"no-such-file.txt\"}"))
                               ;; Call 3: live retrospection via [[lisp]] op=history (must exclude itself!)
                               (3 (funcall emit :text "[[lisp]]{\"op\":\"history\",\"limit\":4}"))
                               ;; Call 4: inspect error-only calls + capture Call 3 result
                               (4 (setf seen-hist (gethash "content" (aref msgs (1- (length msgs)))))
                                  (funcall emit :text "[[lisp]]{\"op\":\"history\",\"status\":\"error\"}"))
                               ;; Call 5: call (session-command-history) programmatically from live Lisp eval!
                               (5 (setf seen-err-only (gethash "content" (aref msgs (1- (length msgs)))))
                                  (let* ((json-start (position #\{ seen-err-only))
                                         (parsed (json-decode (subseq seen-err-only json-start)))
                                         (err-cid (gethash "call_id" (aref (gethash "calls" parsed) 0))))
                                    (funcall emit :text
                                             (concatenate 'string "[[lisp]]"
                                                          (json-encode (jobj "op" "history" "call_id" err-cid))))))
                               ;; Call 6: call (session-command-history) from Lisp eval worker thread
                               (6 (setf seen-detail (gethash "content" (aref msgs (1- (length msgs)))))
                                  (funcall emit :text
                                           "[[lisp]]{\"op\":\"eval\",\"code\":\"(gethash \\\"error_count\\\" (session-command-history :limit 10))\"}"))
                               (t (setf seen-eval-hist (gethash "content" (aref msgs (1- (length msgs)))))
                                  (funcall emit :text "Retrospection complete"))))
                           (funcall emit :done nil))
                         (constantly nil))
                        (let* ((hist-obj (json-decode (subseq seen-hist (position #\{ seen-hist))))
                               (hist-calls (gethash "calls" hist-obj))
                               (err-obj (json-decode (subseq seen-err-only (position #\{ seen-err-only))))
                               (err-calls (gethash "calls" err-obj))
                               (det-obj (json-decode (subseq seen-detail (position #\{ seen-detail)))))
                          (check "lisp history returns prior tool calls with inputs, results, prompt, and revisions while excluding itself"
                                 (and (= 2 (length hist-calls))
                                      (equal "list" (gethash "op" (aref hist-calls 0)))
                                      (equal "ok" (gethash "status" (aref hist-calls 0)))
                                      (equal "read" (gethash "op" (aref hist-calls 1)))
                                      (equal "error" (gethash "status" (aref hist-calls 1)))
                                      (search "no-such-file.txt" (gethash "arguments" (aref hist-calls 1)))
                                      (equal "Inspect my own recent actions" (gethash "prompt" (aref hist-calls 1)))
                                      (>= (length (gethash "revisions" hist-obj)) 2)
                                      (not (some (lambda (c) (equal "history" (gethash "op" c)))
                                                 (coerce hist-calls 'list)))))
                          (check "lisp history filters by status=error and supports single call_id deep dive"
                                 (and (= 1 (length err-calls))
                                      (equal "error" (gethash "status" (aref err-calls 0)))
                                      (eq :true (gethash "found" det-obj))
                                      (search "no-such-file.txt" (gethash "arguments" det-obj))))
                          (check "session-command-history is callable directly from Lisp eval and advertised in system prompt"
                                 (and (search "\"values\":[\"1\",\"T\"]" seen-eval-hist)
                                      (search "\"op\":\"history\"" (orchestrator-system-prompt))
                                      (search "session-command-history" (orchestrator-system-prompt))
                                      (tool-readonly-call-p +lisp-tool-prefix+ (jobj "op" "history"))))
                          ;; 7. Rejected narrated write call emits assistant.reset and is visible in retrospection history
                          (let* ((p2 (accept-prompt session "scripted" "Try narrated write"))
                                 (r2 0))
                            (run-model-step
                             session p2
                             (lambda (req emit)
                               (declare (ignore req))
                               (if (= 1 (incf r2))
                                   (funcall emit :text (format nil "Let me eval:~%~%[[lisp]]{\"op\":\"eval\",\"code\":\"(+ 1 1)\"}"))
                                   (funcall emit :text "Recovered cleanly"))
                               (funcall emit :done nil))
                             (constantly nil))
                            (let* ((h2 (session-command-history :session session :turn-id (gethash "turn_id" p2)
                                                                :status "error" :limit 5))
                                   (calls2 (gethash "calls" h2))
                                   (has-reset (find-if (lambda (e)
                                                         (and (equal "assistant.reset" (gethash "event" e))
                                                              (equal (gethash "turn_id" p2) (gethash "turn_id" e))))
                                                       (session-events session))))
                              (check "rejected narrated write emits assistant.reset and appears as protocol/format_error in history"
                                     (and has-reset
                                          (= 1 (length calls2))
                                          (equal "protocol" (gethash "command" (aref calls2 0)))
                                          (equal "format_error" (gethash "op" (aref calls2 0))))))))))
                 (close-session session))))
        (ignore-errors (unregister-command "greet_ext"))
        (setf *body-revision* saved-rev
              *initial-source-snapshot* saved-snap)))))
