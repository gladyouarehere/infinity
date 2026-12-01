(in-package #:cl-user)

(defun lisp-test-call (obj)
  (dispatch-lisp-call (concatenate 'string +lisp-tool-prefix+ (json-encode obj))))

(defvar *test-live-load-fail* nil)

(defun run-lisp-runtime-tests ()
  ;; 1. Status & introspection in the live image
  (let ((st (lisp-test-call (jobj "op" "status"))))
    (check "lisp status reports live PID, cwd, implementation, revision, and registered commands"
           (and (integerp (gethash "pid" st))
                (eql (sb-posix:getpid) (gethash "pid" st))
                (equal (sb-posix:getcwd) (gethash "cwd" st))
                (search "SBCL" (gethash "lisp_implementation" st))
                (vectorp (gethash "commands" st))
                (plusp (length (gethash "commands" st))))))
  (check "lisp status reports provider usage totals since boot"
         (hash-table-p (gethash "usage" (lisp-test-call (jobj "op" "status")))))
  (check "an eval timeout above the limit is clamped instead of failing the call"
         (eq :true (gethash "ok" (lisp-test-call (jobj "op" "eval" "code" "(+ 1 2)" "timeout" 100000)))))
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
        (brk (lisp-test-call (jobj "op" "eval" "code" "(break \"debugger-test\")")))
        (input (lisp-test-call (jobj "op" "eval" "code" "(read-line *terminal-io* nil :eof)")))
        (to (lisp-test-call (jobj "op" "eval" "code" "(loop)" "timeout" 1))))
    (check "lisp eval returns multiple values, stdout, and live PID"
           (and (eq :true (gethash "ok" ok))
                (equal "hi-out" (gethash "stdout" ok))
                (equalp #("42" ":OK") (gethash "values" ok))
                (eql (sb-posix:getpid) (gethash "pid" ok))))
    (check "lisp eval catches runtime errors cleanly with backtrace"
           (and (eq :false (gethash "ok" err))
                (search "boom-test" (gethash "error" err))
                (plusp (length (gethash "backtrace" err)))))
    (check "lisp eval reports debugger entries and keeps terminal input private"
           (and (eq :false (gethash "ok" brk))
                (search "debugger-test" (gethash "error" brk))
                (plusp (length (gethash "backtrace" brk)))
                (equalp #(":EOF" "T") (gethash "values" input))))
    (check "lisp eval enforces timeout on runaway infinite loops"
           (and (eq :false (gethash "ok" to))
                (eq :true (gethash "timed_out" to)))))
  ;; Replay observed missing-package / UIOP eval failures so fixes remain single-step recoverable.
  (let ((uiop-pkg-hint (lisp-eval-error-hint
                        (jobj "ok" :false
                              "error_type" "SB-INT:SIMPLE-READER-PACKAGE-ERROR"
                              "error" "Package UIOP does not exist.")))
        (uiop-fn (lisp-test-call (jobj "op" "eval" "code" "(uiop-read \"missing.json\")")))
        (inf-pkg (lisp-test-call (jobj "op" "eval" "code" "(infinity:foo)")))
        (other-pkg (lisp-test-call (jobj "op" "eval" "code" "(no-such-pkg-xyz:foo)")))
        (json-pkg-hint (lisp-eval-error-hint
                        (jobj "ok" :false
                              "error_type" "SB-INT:SIMPLE-READER-PACKAGE-ERROR"
                              "error" "Symbol \"ENCODE\" not found in the INFINITY-JSON package."))))
    (check "lisp eval answers UIOP, INFINITY, and unknown package errors with the facts behind them"
           (and (stringp uiop-pkg-hint)
                (search "not loaded" uiop-pkg-hint)
                (eq :false (gethash "ok" uiop-fn))
                (search "ASDF and UIOP are not loaded" (gethash "hint" uiop-fn))
                (eq :false (gethash "ok" inf-pkg))
                (search "CL-USER" (gethash "hint" inf-pkg))
                (eq :false (gethash "ok" other-pkg))
                (search "CL-USER" (gethash "hint" other-pkg))))
    (let ((exit (lisp-test-call (jobj "op" "eval" "code" "(sb-ext:exit :code 3)")))
          (abort (lisp-test-call (jobj "op" "eval" "code" "(sb-ext:exit :abort t)")))
          (quit (lisp-test-call (jobj "op" "eval" "code" "(sb-ext:quit)"))))
      (check "exit and quit inside evaluated code signal instead of ending the process"
             (every (lambda (result)
                      (and (eq :false (gethash "ok" result))
                           (search "PROCESS-EXIT-BLOCKED" (gethash "error_type" result))))
                    (list exit abort quit))))
    (check "a real INFINITY-JSON package error is not told that no INFINITY package exists"
           (not (search "not a package named INFINITY" (or json-pkg-hint "")))))
  (let* ((log (make-string-output-stream))
         (thread (sb-thread:make-thread (lambda ()
                                          (let ((*error-output* log))
                                            (error "worker-failure-test")))
                                        :name "worker-failure-test")))
    (check "an unhandled worker error aborts the worker and leaves the script running"
           (and (eq :aborted (sb-thread:join-thread thread :default :aborted))
                (search "worker-failure-test" (get-output-stream-string log)))))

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
         (equal '("src/json.lisp" "src/live-dev.lisp" "src/commands.lisp" "src/body.lisp" "src/web.lisp"
                  "src/extensions/alpha.lisp")
                (lisp-order-source-paths
                 '("src/extensions/alpha.lisp" "src/web.lisp" "src/body.lisp" "src/commands.lisp"
                   "src/live-dev.lisp" "src/json.lisp" "src/body.lisp"))))

  ;; 4b. Declarative extension dependencies: parsing, topological order, cycles, missing deps
  (check "lisp-parse-extension-dependencies parses stem, filename, relpath, and multiple args"
         (equal '("src/extensions/net-ports.lisp" "src/extensions/fmt.lisp" "src/extensions/util.lisp")
                (lisp-parse-extension-dependencies
                 "(in-package #:cl-user)
                  (infinity-depends-on \"net-ports\" \"fmt.lisp\" \"src/extensions/util.lisp\" \"net-ports\")")))
  (let ((bmap (make-hash-table :test #'equal)))
    (setf (gethash "src/extensions/aaa-user.lisp" bmap)
          (sb-ext:string-to-octets "(infinity-depends-on \"zzz-base\") (defun aaa-fn () 1)" :external-format :utf-8)
          (gethash "src/extensions/mmm-mid.lisp" bmap)
          (sb-ext:string-to-octets "(infinity-depends-on \"zzz-base\") (defun mmm-fn () 2)" :external-format :utf-8)
          (gethash "src/extensions/zzz-base.lisp" bmap)
          (sb-ext:string-to-octets "(defun zzz-fn () 0)" :external-format :utf-8))
    (check "lisp-order-source-paths orders extensions topologically with alphabetical tie-breaking"
           (equal '("src/extensions/zzz-base.lisp"
                    "src/extensions/aaa-user.lisp"
                    "src/extensions/mmm-mid.lisp")
                  (lisp-order-source-paths
                   '("src/extensions/aaa-user.lisp" "src/extensions/mmm-mid.lisp" "src/extensions/zzz-base.lisp")
                   :byte-map bmap))))
  (let ((bmap (make-hash-table :test #'equal)))
    (setf (gethash "src/extensions/a.lisp" bmap)
          (sb-ext:string-to-octets "(infinity-depends-on \"b\")" :external-format :utf-8)
          (gethash "src/extensions/b.lisp" bmap)
          (sb-ext:string-to-octets "(infinity-depends-on \"a\")" :external-format :utf-8))
    (check "lisp-order-extension-paths rejects circular extension dependencies"
           (nth-value 1 (ignore-errors
                          (lisp-order-extension-paths '("src/extensions/a.lisp" "src/extensions/b.lisp")
                                                      :byte-map bmap :strict t)))))
  (let ((bmap (make-hash-table :test #'equal)))
    (setf (gethash "src/extensions/self.lisp" bmap)
          (sb-ext:string-to-octets "(infinity-depends-on \"self\")" :external-format :utf-8))
    (check "lisp-order-extension-paths rejects self-dependency"
           (nth-value 1 (ignore-errors
                          (lisp-order-extension-paths '("src/extensions/self.lisp")
                                                      :byte-map bmap :strict t)))))
  (let ((bmap (make-hash-table :test #'equal)))
    (setf (gethash "src/extensions/orphan.lisp" bmap)
          (sb-ext:string-to-octets "(infinity-depends-on \"does-not-exist\")" :external-format :utf-8))
    (check "lisp-order-extension-paths rejects missing extension dependencies in strict mode"
           (nth-value 1 (ignore-errors
                          (lisp-order-extension-paths '("src/extensions/orphan.lisp")
                                                      :byte-map bmap :strict t)))))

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
                                      (search "op=history" (orchestrator-system-prompt))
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
                                          (equal "format_error" (gethash "op" (aref calls2 0)))))))))
                 (close-session session))))
        (ignore-errors (unregister-command "greet_ext"))
        (setf *body-revision* saved-rev
              *initial-source-snapshot* saved-snap))))

  ;; 8. Cross-restart monotonic call_id + legacy repeated call_id replay + mid-turn delta revision
  (with-temp-dir (dir)
    (let ((s1 (open-session dir)))
      (unwind-protect
           (let ((*active-tool-session* s1)
                 (*active-tool-context* (list "task_id" "foreground" "turn_id" "u1")))
             (let ((cid1 (next-tool-call-id))
                   (cid2 (next-tool-call-id)))
               (record-tool-started cid1 "file" "list" "." "{}")
               (record-tool-finished cid1 "file" "list" "." "ok" 1 (jobj "entries" #()))
               (record-tool-started cid2 "file" "read" "a" "{}")
               (record-tool-finished cid2 "file" "read" "a" "ok" 1 (jobj "content" "hi"))
               (check "initial session allocates sequential c1, c2 call IDs"
                      (and (equal "c1" cid1) (equal "c2" cid2)))))
        (close-session s1)))
    ;; Reopen same session (cold restart) -> next call_id must advance to c3, never colliding.
    (let ((s2 (open-session dir)))
      (unwind-protect
           (let ((*active-tool-session* s2)
                 (*active-tool-context* (list "task_id" "foreground" "turn_id" "u20")))
             (check "cold restart advances session call_id sequence past prior calls"
                    (equal "c3" (next-tool-call-id))))
        (close-session s2)))
    ;; Legacy journal replay where two turns reuse c1 and c2
    (with-temp-dir (legacy-dir)
      (let ((s (open-session legacy-dir)))
        (unwind-protect
             (progn
               (record-event s "prompt.accepted" "task_id" "foreground" "turn_id" "u10"
                             "revision" "r1" "provider" "openrouter" "model" "m" "text" "First turn")
               (record-event s "command.started" "call_id" "c1" "command" "file" "op" "list"
                             "summary" "t1-c1" "arguments" "{\"n\":1}" "status" "running"
                             "revision" "r1" "task_id" "foreground" "turn_id" "u10")
               (record-event s "command.finished" "call_id" "c1" "command" "file" "op" "list"
                             "summary" "t1-c1" "status" "ok" "elapsed_ms" 5 "result" "{\"turn\":1}"
                             "revision" "r1" "task_id" "foreground" "turn_id" "u10")
               (record-event s "command.started" "call_id" "c2" "command" "lisp" "op" "eval"
                             "summary" "t1-c2" "arguments" "{\"n\":2}" "status" "running"
                             "revision" "r1" "task_id" "foreground" "turn_id" "u10")
               (record-event s "command.finished" "call_id" "c2" "command" "lisp" "op" "eval"
                             "summary" "t1-c2" "status" "ok" "elapsed_ms" 6 "result" "{\"turn\":1}"
                             "revision" "r1" "task_id" "foreground" "turn_id" "u10")
               (record-event s "prompt.accepted" "task_id" "foreground" "turn_id" "u20"
                             "revision" "r2" "provider" "openrouter" "model" "m" "text" "Second turn")
               (record-event s "command.started" "call_id" "c1" "command" "lisp" "op" "eval"
                             "summary" "t2-c1" "arguments" "{\"n\":3}" "status" "running"
                             "revision" "r2" "task_id" "foreground" "turn_id" "u20")
               (record-event s "command.finished" "call_id" "c1" "command" "lisp" "op" "eval"
                             "summary" "t2-c1" "status" "ok" "elapsed_ms" 7 "result" "{\"turn\":2}"
                             "revision" "r2" "task_id" "foreground" "turn_id" "u20")
               (record-event s "command.started" "call_id" "c2" "command" "file" "op" "read"
                             "summary" "t2-c2" "arguments" "{\"n\":4}" "status" "running"
                             "revision" "r2" "task_id" "foreground" "turn_id" "u20")
               (record-event s "command.finished" "call_id" "c2" "command" "file" "op" "read"
                             "summary" "t2-c2" "status" "ok" "elapsed_ms" 8 "result" "{\"turn\":2}"
                             "revision" "r2" "task_id" "foreground" "turn_id" "u20")
               (let* ((all (session-command-history :session s :limit 10))
                      (u10 (session-command-history :session s :turn-id "u10" :limit 10))
                      (d1 (session-command-history :session s :call-id "c1" :turn-id "u10"))
                      (d2 (session-command-history :session s :call-id "c1" :turn-id "u20")))
                 (check "session-command-history preserves all calls when legacy turns reuse call_ids"
                        (and (= 4 (gethash "total_calls" all))
                             (= 2 (length (gethash "calls" u10)))
                             (equal "t1-c1" (gethash "summary" (aref (gethash "calls" u10) 0)))
                             (equal "t1-c2" (gethash "summary" (aref (gethash "calls" u10) 1)))
                             (eq :true (gethash "found" d1))
                             (equal "t1-c1" (gethash "summary" d1))
                             (eq :true (gethash "found" d2))
                             (equal "t2-c1" (gethash "summary" d2))))))
          (close-session s)))))

  ;; 9. Candidate isolation, unselected drafts, renamed defs, partial live failure,
  ;;    interrupted revision recovery, and boot.lisp --revision cold-boot recovery
  (let ((repo-root (merge-pathnames "../" *tests-directory*))
        (saved-rev *body-revision*)
        (saved-snap *initial-source-snapshot*)
        (saved-boot *infinity-boot-revision*))
    (with-temp-dir (dir)
      (uiop:run-program (list "cp" "-r"
                              (string-right-trim "/" (sb-ext:native-namestring (merge-pathnames "src/" repo-root) :as-file t))
                              (sb-ext:native-namestring (merge-pathnames "src" dir) :as-file t)))
      (uiop:run-program (list "cp" "-r"
                              (string-right-trim "/" (sb-ext:native-namestring (merge-pathnames "web/" repo-root) :as-file t))
                              (sb-ext:native-namestring (merge-pathnames "web" dir) :as-file t)))
      (uiop:run-program (list "cp"
                              (sb-ext:native-namestring (merge-pathnames "boot.lisp" repo-root) :as-file t)
                              (sb-ext:native-namestring (merge-pathnames "boot.lisp" dir) :as-file t)))
      ;; Start from a clean src/extensions/ regardless of local workspace extensions.
      (let ((ext-dir (merge-pathnames "src/extensions/" dir)))
        (when (probe-file ext-dir)
          (uiop:delete-directory-tree ext-dir :validate t)))
      (unwind-protect
           (uiop:with-current-directory (dir)
             (let ((*body-revision* "working-tree")
                   (*initial-source-snapshot* nil)
                   (*infinity-boot-revision* nil)
                   (session (open-session #P".infinity/")))
               (unwind-protect
                    (let ((*active-tool-session* session)
                          (*active-tool-context* (list "task_id" "foreground" "turn_id" "u1")))
                      (capture-initial-source-snapshot)
                      (ecosystem-sync-extensions)
                      ;; Write selected good.lisp + unselected valid other-draft.lisp + broken broken-draft.lisp
                      (dispatch-file-call
                       (concatenate 'string +file-tool-prefix+
                                    (json-encode (jobj "op" "write" "path" "src/extensions/good.lisp"
                                                       "content" "(in-package #:cl-user)
(defun iso-good-v1 () :v1)
"))))
                      (dispatch-file-call
                       (concatenate 'string +file-tool-prefix+
                                    (json-encode (jobj "op" "write" "path" "src/extensions/other-draft.lisp"
                                                       "content" "(in-package #:cl-user)
(defun iso-unselected-draft () :draft)
"))))
                      (dispatch-file-call
                       (concatenate 'string +file-tool-prefix+
                                    (json-encode (jobj "op" "write" "path" "src/extensions/broken-draft.lisp"
                                                       "content" "(defun iso-broken-draft ("))))
                      (let ((chk (lisp-test-call (jobj "op" "check" "paths" #("src/extensions/good.lisp")
                                                       "test_code" "(and (fboundp 'iso-good-v1) (not (fboundp 'iso-unselected-draft)))")))
                            (act (lisp-test-call (jobj "op" "activate" "paths" #("src/extensions/good.lisp")
                                                       "summary" "Activate good only"))))
                        (let* ((m2 (lisp-read-manifest "r2"))
                               (m2-files (coerce (gethash "files" m2) 'list))
                               (eco (ecosystem-snapshot))
                               (entries (gethash "entries" eco)))
                          (let ((path (gethash "source_file" (lisp-inspect-symbol "iso-good-v1"))))
                            (check "inspecting a live extension identifies its readable workspace source"
                                   (and (equal path "src/extensions/good.lisp")
                                        (gethash "version" (file-read-tool path)))))
                          (check "selected-path check and activate ignore unselected valid and broken drafts"
                                 (and (eq :true (gethash "ok" chk))
                                      (eq :true (gethash "activated" act))
                                      (equal "r2" (gethash "revision" act))
                                      (member "src/extensions/good.lisp" m2-files :test #'string=)
                                      (not (member "src/extensions/other-draft.lisp" m2-files :test #'string=))
                                      (not (member "src/extensions/broken-draft.lisp" m2-files :test #'string=))
                                      (fboundp 'iso-good-v1)
                                      (not (fboundp 'iso-unselected-draft))
                                      (find "iso-good-v1" entries :key (lambda (e) (gethash "name" e)) :test #'string=)
                                      (null (find "iso-unselected-draft" entries :key (lambda (e) (gethash "name" e)) :test #'string=))))))
                      ;; A draft can also have the same name as an activated extension.
                      (let ((broken "(defun iso-good-incomplete ("))
                        (with-open-file (out "src/extensions/good.lisp" :direction :output :if-exists :supersede)
                          (write-string broken out))
                      (multiple-value-bind (cold-out cold-err cold-code)
                          (uiop:run-program
                           '("sbcl" "--noinform" "--non-interactive" "--disable-debugger"
                             "--eval" "(load #P\"src/load.lisp\")"
                             "--eval" "(assert (and (fboundp 'iso-good-v1) (not (fboundp 'iso-unselected-draft))))"
                             "--eval" "(format t \"COLD_OK~%\")")
                           :output :string :error-output :string :ignore-error-status t)
                        (declare (ignore cold-err))
                        (check "cold boot uses frozen active extensions even with a broken draft at the same path"
                               (and (eql 0 cold-code)
                                    (search "COLD_OK" cold-out)
                                    (equal broken (uiop:read-file-string "src/extensions/good.lisp"))))))
                      ;; Mid-turn activate updates revision on subsequent assistant.delta events
                      (let* ((prompt (accept-prompt session "scripted" "Activate mid-turn"))
                             (round 0))
                        (dispatch-file-call
                         (concatenate 'string +file-tool-prefix+
                                      (json-encode (jobj "op" "write" "path" "src/extensions/good.lisp"
                                                         "overwrite" :true
                                                         "content" "(in-package #:cl-user)
(defun iso-good-v2 () :v2)
(defun excerpt (text limit) (declare (ignore text limit)) :overridden)
(defvar *test-live-load-fail* nil)
(when *test-live-load-fail* (error \"simulated rollback failure\"))
"))))
                        (run-model-step
                         session prompt
                         (lambda (req emit)
                           (declare (ignore req))
                           (if (= 1 (incf round))
                               (funcall emit :text "[[lisp]]{\"op\":\"activate\",\"paths\":[\"src/extensions/good.lisp\"],\"summary\":\"Rename to v2\"}")
                               (funcall emit :text "Activated r3!"))
                           (funcall emit :done nil))
                         (constantly nil))
                        (let ((delta (find-if (lambda (e)
                                                (and (equal "assistant.delta" (gethash "event" e))
                                                     (equal (gethash "turn_id" prompt) (gethash "turn_id" e))))
                                              (session-events session))))
                          (check "mid-turn activate updates revision on subsequent assistant.delta events"
                                 (and delta (equal "r3" (gethash "revision" delta))))))
                      ;; Renamed/removed definition iso-good-v1 was unbound on r3, and rollback r3->r2 restores it and unbinds v2
                      (check "renamed extension definition is unbound from RAM and removed from Growth on activate"
                             (and (fboundp 'iso-good-v2)
                                  (not (fboundp 'iso-good-v1))
                                  (null (find "iso-good-v1" (gethash "entries" (ecosystem-snapshot))
                                              :key (lambda (e) (gethash "name" e)) :test #'string=))))
                      (let* ((draft-path "src/json.lisp")
                             (draft-bytes (sb-ext:string-to-octets "; preserve this draft" :external-format :utf-8)))
                        (lisp-write-raw-octets draft-path draft-bytes)
                        ;; The working extension already matches r2 while RAM still runs r3.
                        (lisp-write-raw-octets "src/extensions/good.lisp"
                                               (gethash "src/extensions/good.lisp" (lisp-read-revision-byte-map "r2")))
                        (let* ((rb (lisp-test-call (jobj "op" "rollback" "revision" "r2")))
                               (drafts (gethash "drafts_saved" rb)))
                          (check "rollback uses live revision differences and restores a shadowed core function"
                               (and (eq :true (gethash "rolled_back" rb))
                                    (equal "r2" *body-revision*)
                                    (fboundp 'iso-good-v1)
                                    (not (fboundp 'iso-good-v2))
                                    (equal "abc" (excerpt "abc" 10))))
                          (check "rollback preserves a working draft in its reported backup"
                                 (and (= 1 (length drafts))
                                      (equal draft-path (gethash "path" (aref drafts 0)))
                                      (equalp draft-bytes
                                              (lisp-read-raw-octets (gethash "backup" (aref drafts 0))))))))
                      (let* ((before (lisp-read-raw-octets "src/extensions/good.lisp"))
                             (*test-live-load-fail* t)
                             (rb (lisp-test-call (jobj "op" "rollback" "revision" "r3"))))
                        (check "failed live rollback preserves previous bindings, working files, and CURRENT"
                               (and (eq :false (gethash "rolled_back" rb))
                                    (equal "r2" *body-revision*)
                                    (equal "r2" (lisp-read-current-revision))
                                    (equalp before (lisp-read-raw-octets "src/extensions/good.lisp"))
                                    (equal "abc" (excerpt "abc" 10))
                                    (fboundp 'iso-good-v1)
                                    (not (fboundp 'iso-good-v2)))))
                      (let ((before (lisp-read-raw-octets "src/extensions/good.lisp"))
                            (publish (fdefinition 'lisp-write-current-revision)))
                        (unwind-protect
                             (progn
                               (setf (fdefinition 'lisp-write-current-revision)
                                     (lambda (revision)
                                       (declare (ignore revision))
                                       (error "simulated CURRENT write failure")))
                               (let ((rb (lisp-test-call (jobj "op" "rollback" "revision" "r3"))))
                                 (check "a failed CURRENT write undoes live and working-file rollback"
                                        (and (eq :false (gethash "rolled_back" rb))
                                             (search "simulated CURRENT write failure" (gethash "error" rb))
                                             (equal "r2" *body-revision*)
                                             (equal "r2" (lisp-read-current-revision))
                                             (equalp before (lisp-read-raw-octets "src/extensions/good.lisp"))
                                             (fboundp 'iso-good-v1)
                                             (not (fboundp 'iso-good-v2))))))
                          (setf (fdefinition 'lisp-write-current-revision) publish)))
                      ;; Partial live failure: child passes, parent live load fails on second file -> first file cleaned up
                      (dispatch-file-call
                       (concatenate 'string +file-tool-prefix+
                                    (json-encode (jobj "op" "write" "path" "src/extensions/partial-a.lisp"
                                                       "content" "(in-package #:cl-user)
(defun partial-live-fn () :ok)
(defun excerpt (text limit) (declare (ignore text limit)) :overridden)
(defcommand \"partial_live_cmd\" (:title \"Partial\" :description \"test\") (args) (declare (ignore args)) (jobj \"ok\" :true))
"))))
                      (dispatch-file-call
                       (concatenate 'string +file-tool-prefix+
                                    (json-encode (jobj "op" "write" "path" "src/extensions/partial-b.lisp"
                                                       "content" "(in-package #:cl-user)
(defvar *test-live-load-fail* nil)
(when *test-live-load-fail* (error \"simulated live failure\"))
"))))
                      (let ((*test-live-load-fail* t)
                            (original (fdefinition 'excerpt)))
                        (let ((res (lisp-test-call
                                    (jobj "op" "activate"
                                          "paths" #("src/extensions/partial-a.lisp" "src/extensions/partial-b.lisp")
                                          "summary" "Partial live failure test"))))
                          (check "partial live failure cleans up already-loaded definitions and keeps revision unchanged"
                                 (and (eq :false (gethash "activated" res))
                                      (search "simulated live failure" (gethash "error" res))
                                      (equal "r2" *body-revision*)
                                      (equal "r2" (lisp-read-current-revision))
                                      (eq original (fdefinition 'excerpt))
                                      (not (fboundp 'partial-live-fn))
                                      (null (find-command "partial_live_cmd"))))))
                      (let ((path "src/extensions/broken-loop.lisp")
                            (original (fdefinition 'run-model-step)))
                        (lisp-write-raw-octets
                         path (sb-ext:string-to-octets
                               "(in-package #:cl-user)
(defun infinity-core-smoke-test () t)
(defun run-model-step (session prompt transport display-chunk)
  (declare (ignore session prompt transport display-chunk))
  (error \"simulated broken agent loop\"))
" :external-format :utf-8))
                        (let ((checked (lisp-test-call (jobj "op" "check" "paths" (vector path))))
                              (activated (lisp-test-call (jobj "op" "activate" "paths" (vector path)))))
                          (check "a candidate cannot accidentally replace the running validator's turn check"
                                 (and (eq :false (gethash "ok" checked))
                                      (search "simulated broken agent loop" (gethash "stderr" checked))
                                      (eq :false (gethash "activated" activated))
                                      (search "simulated broken agent loop" (gethash "error" activated))
                                      (equal "r2" *body-revision*)
                                      (equal "r2" (lisp-read-current-revision))
                                      (eq original (fdefinition 'run-model-step))))))
                      ;; Interrupted partial revision dir r99 (no manifest.json) is ignored and next activate uses r100
                      (sb-posix:mkdir ".infinity/revisions/r99" #o755)
                      (check "interrupted partial revision without manifest is ignored by lisp-list-revisions"
                             (and (not (member "r99" (lisp-list-revisions) :test #'string=))
                                  (equal "r100" (lisp-next-revision-id)))))
                 (close-session session))
               ;; boot.lisp --revision r1 recovers cleanly even when working-tree src/body.lisp is broken
               ;; (run after closing parent session so the child can lock .infinity/journal.jsonl)
               (let ((broken-body "(defun broken-body-on-disk ("))
                 (with-open-file (out "src/body.lisp" :direction :output :if-exists :supersede :external-format :utf-8)
                   (write-string broken-body out))
                 (multiple-value-bind (boot-out boot-err boot-code)
                     (uiop:run-program
                      '("env" "INFINITY_PORT=0" "INFINITY_PROVIDER=openrouter" "OPENROUTER_API_KEY=test-key"
                        "sbcl" "--script" "boot.lisp" "--revision" "r1")
                      :input #P"/dev/null" :output :string :error-output :string :ignore-error-status t)
                   (declare (ignore boot-err))
                   (check "boot.lisp --revision r1 boots saved revision while preserving broken working edits and CURRENT"
                          (and (eql 0 boot-code)
                               (search "recovery mode: booting saved revision r1" boot-out)
                               (search "revision: r1" boot-out)
                               (equal broken-body (uiop:read-file-string "src/body.lisp"))
                               (equal "r2" (lisp-read-current-revision))))))
               (let* ((map (lisp-read-revision-byte-map "r2"))
                      (core (concatenate '(vector (unsigned-byte 8))
                                         (gethash "src/body.lisp" map)
                                         (sb-ext:string-to-octets (format nil "~%; External core edit~%"))))
                      (draft "(defun unfinished-extension ("))
                 (lisp-write-raw-octets "src/body.lisp" core)
                 (lisp-write-raw-octets "src/extensions/good.lisp" (sb-ext:string-to-octets draft))
                 (multiple-value-bind (boot-out boot-err boot-code)
                     (uiop:run-program
                      '("env" "INFINITY_PORT=0" "INFINITY_PROVIDER=openrouter" "OPENROUTER_API_KEY=test-key"
                        "sbcl" "--script" "boot.lisp")
                      :input #P"/dev/null" :output :string :error-output :string :ignore-error-status t)
                   (declare (ignore boot-err))
                   (let ((next (lisp-read-revision-byte-map "r100")))
                     (check "normal boot records external core changes and retains the frozen extension bytes"
                            (and (eql 0 boot-code)
                                 (search "revision: r100" boot-out)
                                 (equal "r100" (lisp-read-current-revision))
                                 next
                                 (equalp core (gethash "src/body.lisp" next))
                                 (equalp (gethash "src/extensions/good.lisp" map)
                                         (gethash "src/extensions/good.lisp" next))
                                 (equal draft (uiop:read-file-string "src/extensions/good.lisp")))))))))
        (ignore-errors (fmakunbound 'iso-good-v1))
        (ignore-errors (fmakunbound 'iso-good-v2))
        (ignore-errors (fmakunbound 'iso-unselected-draft))
        (ignore-errors (fmakunbound 'partial-live-fn))
        (ignore-errors (unregister-command "partial_live_cmd"))
        (setf *body-revision* saved-rev
              *initial-source-snapshot* saved-snap
              *infinity-boot-revision* saved-boot)
        (sb-thread:with-mutex (*ecosystem-lock*)
          (clrhash *ecosystem-entries*)
          (setf *ecosystem-events* '()
                *ecosystem-loaded-dir* nil)))))

  ;; 7. End-to-end extension dependency check, activate, cold boot, and failure rejection
  (let ((repo-src (merge-pathnames "../src/" *tests-directory*))
        (saved-rev *body-revision*)
        (saved-snap *initial-source-snapshot*)
        (saved-boot *infinity-boot-revision*))
    (with-temp-dir (dir)
      (uiop:run-program (list "cp" "-r"
                              (string-right-trim "/" (sb-ext:native-namestring repo-src :as-file t))
                              (sb-ext:native-namestring (merge-pathnames "src" dir) :as-file t)))
      ;; Ensure clean src/extensions/ inside the disposable workspace
      (let ((ext-dir (merge-pathnames "src/extensions/" dir)))
        (when (probe-file ext-dir)
          (uiop:delete-directory-tree ext-dir :validate t))
        (ensure-directories-exist ext-dir))
      (unwind-protect
           (uiop:with-current-directory (dir)
             (let ((*body-revision* "working-tree")
                   (*initial-source-snapshot* nil)
                   (*infinity-boot-revision* nil)
                   (session (open-session #P".infinity/")))
               (unwind-protect
                    (let ((*active-tool-session* session)
                          (*active-tool-context* (list "task_id" "foreground" "turn_id" "u-dep")))
                      (capture-initial-source-snapshot)
                      (let ((path "src/extensions/codec-collision.lisp"))
                        (lisp-write-raw-octets
                         path (sb-ext:string-to-octets
                               "(in-package #:cl-user)
(defun json-encode (value) (declare (ignore value)) \"{}\")"))
                        (let ((result (lisp-test-call (jobj "op" "activate" "paths" (vector path)))))
                          (check "Activation rejects redefining the protocol JSON codec from CL-USER"
                                 (and (eq :false (gethash "activated" result))
                                      (search "lock" (gethash "error" result) :test #'char-equal)
                                      (equal "[true,false,null]" (json-encode #(:true :false :null))))))
                        (delete-file path))
                      ;; zzz-macro.lisp defines a compile-time macro; aaa-user.lisp sorts before it alphabetically
                      ;; and relies on (infinity-depends-on "zzz-macro") for compile/load order.
                      (lisp-write-raw-octets
                       "src/extensions/zzz-macro.lisp"
                       (sb-ext:string-to-octets
                        "(in-package #:cl-user)
(defmacro zzz-add-ten (x) `(+ 10 ,x))
" :external-format :utf-8))
                      (lisp-write-raw-octets
                       "src/extensions/aaa-user.lisp"
                       (sb-ext:string-to-octets
                        "(in-package #:cl-user)
(infinity-depends-on \"zzz-macro\")
(defun aaa-use-zzz (n) (zzz-add-ten n))
" :external-format :utf-8))
                      (let ((chk (lisp-test-call
                                  (jobj "op" "check"
                                        "paths" #("src/extensions/aaa-user.lisp" "src/extensions/zzz-macro.lisp")
                                        "test_code" "(= 17 (aaa-use-zzz 7))"))))
                        (check "check validates reverse-alphabetical extension macro dependency"
                               (and (eq :true (gethash "ok" chk))
                                    (equal '("src/extensions/zzz-macro.lisp" "src/extensions/aaa-user.lisp")
                                           (coerce (gethash "paths" chk) 'list)))))
                      (let ((act (lisp-test-call
                                  (jobj "op" "activate"
                                        "paths" #("src/extensions/aaa-user.lisp" "src/extensions/zzz-macro.lisp")
                                        "summary" "Reverse-alphabetical macro dependency"
                                        "test_code" "(= 17 (aaa-use-zzz 7))"))))
                        (check "activate loads reverse-alphabetical extension dependency in topological order"
                               (and (eq :true (gethash "activated" act))
                                    (fboundp 'aaa-use-zzz)
                                    (= 25 (funcall 'aaa-use-zzz 15)))))
                      ;; Cold boot in a fresh SBCL process must also load zzz-macro before aaa-user
                      (multiple-value-bind (out err code)
                          (uiop:run-program
                           '("sbcl" "--script" "/dev/stdin")
                           :input (make-string-input-stream
                                   "(in-package :cl-user)
                                    (load #P\"src/load.lisp\" :external-format :utf-8 :verbose nil :print nil)
                                    (assert (= 42 (aaa-use-zzz 32)))
                                    (format t \"COLD_DEP_OK~%\")")
                           :output :string :error-output :string :ignore-error-status t)
                        (declare (ignore err))
                        (check "cold boot loads frozen extensions in topological dependency order"
                               (and (eql 0 code) (search "COLD_DEP_OK" out))))
                      ;; Missing dependency must fail check and activate cleanly
                      (lisp-write-raw-octets
                       "src/extensions/broken-missing.lisp"
                       (sb-ext:string-to-octets
                        "(in-package #:cl-user)
(infinity-depends-on \"nonexistent-dep\")
(defun broken-missing-fn () 1)
" :external-format :utf-8))
                      (let ((chk (lisp-test-call
                                  (jobj "op" "check" "paths" #("src/extensions/broken-missing.lisp"))))
                            (act (lisp-test-call
                                  (jobj "op" "activate" "paths" #("src/extensions/broken-missing.lisp")))))
                        (check "check rejects extension with missing dependency"
                               (and (eq :false (gethash "ok" chk))
                                    (search "not present" (or (gethash "stderr" chk) ""))))
                        (check "activate rejects extension with missing dependency"
                               (and (eq :false (gethash "activated" act))
                                    (search "not present" (or (gethash "error" act) "")))))
                      ;; Circular dependency must fail check and activate cleanly
                      (lisp-write-raw-octets
                       "src/extensions/cyc-a.lisp"
                       (sb-ext:string-to-octets
                        "(in-package #:cl-user) (infinity-depends-on \"cyc-b\")" :external-format :utf-8))
                      (lisp-write-raw-octets
                       "src/extensions/cyc-b.lisp"
                       (sb-ext:string-to-octets
                        "(in-package #:cl-user) (infinity-depends-on \"cyc-a\")" :external-format :utf-8))
                      (let ((chk (lisp-test-call
                                  (jobj "op" "check"
                                        "paths" #("src/extensions/cyc-a.lisp" "src/extensions/cyc-b.lisp"))))
                            (act (lisp-test-call
                                  (jobj "op" "activate"
                                        "paths" #("src/extensions/cyc-a.lisp" "src/extensions/cyc-b.lisp")))))
                        (check "check rejects circular extension dependencies"
                               (and (eq :false (gethash "ok" chk))
                                    (search "Circular" (or (gethash "stderr" chk) ""))))
                        (check "activate rejects circular extension dependencies"
                               (and (eq :false (gethash "activated" act))
                                    (search "Circular" (or (gethash "error" act) ""))))))
                 (close-session session))))
        (ignore-errors (fmakunbound 'aaa-use-zzz))
        (ignore-errors (fmakunbound 'zzz-add-ten))
        (ignore-errors (fmakunbound 'broken-missing-fn))
        (setf *body-revision* saved-rev
              *initial-source-snapshot* saved-snap
              *infinity-boot-revision* saved-boot)
        (sb-thread:with-mutex (*ecosystem-lock*)
          (clrhash *ecosystem-entries*)
          (setf *ecosystem-events* '()
                *ecosystem-loaded-dir* nil)))))))
