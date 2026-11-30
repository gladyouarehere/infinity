(in-package :cl-user)

(defun run-file-tools-tests ()
  (with-temp-dir (dir)
    (uiop:with-current-directory (dir)
      (with-open-file (out "note" :direction :output :if-does-not-exist :create)
        (write-line "needle in a haystack" out))
      (with-open-file (out "iso" :direction :output :if-does-not-exist :create)
        (write-line "alpha line" out))
      (sb-posix:symlink "note" "alias")
      (let ((round 0) (request (jobj "messages" #())))
        (check "split tool marker returns real search data to the model, not the display"
               (equal "found"
                      (with-output-to-string (out)
                        (call-with-file-tools
                         (lambda (req emit)
                           (if (= 1 (incf round))
                               (progn (funcall emit :text "[[fi")
                                      (funcall emit :text "le]]{\"op\":\"grep\",\"path\":\"note\",\"pattern\":\"needle\"}"))
                               (let ((content (gethash "content" (aref (gethash "messages" req) 1))))
                                 (check "file result contains matched source line" (search "needle in a haystack" content))
                                 (funcall emit :text "found")))
                           (funcall emit :done nil))
                         request (lambda (value) (write-string value out)))))))
      (let ((round 0) (request (jobj "messages" #())))
        (call-with-file-tools
         (lambda (req emit)
           (case (incf round)
             (1 (funcall emit :text
                         "[[file]]{\"op\":\"edit\",\"path\":\"note\",\"pattern\":\"needle\",\"replacement\":\"pin\"}"))
             (2 (let ((content (gethash "content" (aref (gethash "messages" req) 1))))
                  (check "preview result records no write" (search "\"applied\":false" content))
                  (funcall emit :text
                           "[[file]]{\"op\":\"edit\",\"path\":\"note\",\"pattern\":\"needle\",\"replacement\":\"pin\",\"apply\":true}")))
             (t (let ((content (gethash "content" (aref (gethash "messages" req) 3))))
                  (check "identical preview then apply writes the change" (search "\"applied\":true" content))
                  (funcall emit :text "done"))))
           (funcall emit :done nil))
         request #'identity)
        (check "preview-then-apply changed the file"
               (equal "pin in a haystack" (uiop:read-file-line "note"))))
      (let ((round 0) (request (jobj "messages" #())))
        (call-with-file-tools
         (lambda (req emit)
           (declare (ignore req))
           (when (= 1 (incf round))
             (funcall emit :text
                      "[[file]]{\"op\":\"edit\",\"path\":\"iso\",\"pattern\":\"alpha\",\"replacement\":\"beta\"}"))
           (funcall emit :done nil))
         request #'identity))
      (let ((round 0) (request (jobj "messages" #())))
        (call-with-file-tools
         (lambda (req emit)
           (if (= 1 (incf round))
               (funcall emit :text
                        "[[file]]{\"op\":\"edit\",\"path\":\"iso\",\"pattern\":\"alpha\",\"replacement\":\"beta\",\"apply\":true}")
               (let ((content (gethash "content" (aref (gethash "messages" req) 1))))
                 (check "apply does not reuse a preview from another invocation" (search "\"error\":" content))
                 (funcall emit :text "done")))
           (funcall emit :done nil))
         request #'identity)
        (check "rejected apply leaves the file untouched"
               (equal "alpha line" (uiop:read-file-line "iso"))))
      (check "apply without any preview is rejected"
             (let ((*file-edit-preview* nil))
               (gethash "error" (dispatch-file-call
                                 "[[file]]{\"op\":\"edit\",\"path\":\"iso\",\"pattern\":\"alpha\",\"replacement\":\"beta\",\"apply\":true}"))))
      (let ((round 0) (request (jobj "messages" #())))
        (call-with-file-tools
         (lambda (req emit)
           (case (incf round)
             (1 (funcall emit :text
                         "[[file]]{\"op\":\"edit\",\"path\":\"iso\",\"pattern\":\"alpha\",\"replacement\":\"beta\"}"))
             (2 (funcall emit :text
                         "[[file]]{\"op\":\"edit\",\"path\":\"iso\",\"pattern\":\"alpha\",\"replacement\":\"gamma\",\"apply\":true}"))
             (t (let ((content (gethash "content" (aref (gethash "messages" req) 3))))
                  (check "apply must repeat the exact previewed operation" (search "\"error\":" content))
                  (funcall emit :text "done"))))
           (funcall emit :done nil))
         request #'identity)
        (check "mismatched apply leaves the file untouched"
               (equal "alpha line" (uiop:read-file-line "iso"))))
      (let ((round 0) (resets 0))
        (call-with-file-tools
         (lambda (req emit)
           (case (incf round)
             (1 (funcall emit :text (format nil "I'll locate the config.~%~%[[fi"))
                (funcall emit :text (format nil "le]]~%{\"op\":\"edit\",\"path\":\"note\",\"pattern\":\"pin\",\"replacement\":\"red\"}")))
             (2 (check "prose-prefixed tool call gets a format correction"
                       (search "No tool was run" (gethash "content" (aref (gethash "messages" req) 1))))
                (funcall emit :text (format nil "Looking up the file.~%~%[[file]]{\"op\":\"list\",\"path\":\"note\"}")))
             (3 (check "narrated lookup returns a real tool result"
                       (search "entries" (gethash "content" (aref (gethash "messages" req) 3))))
                (funcall emit :text "Done")))
           (funcall emit :done nil))
         (jobj "messages" #()) #'identity nil (lambda () (incf resets)))
        (check "agent continues through the retry to completion" (= round 3))
        (check "narrated tool retries notify caller to reset output" (= resets 2)))
      (let ((round 0) (emitted (make-string-output-stream)))
        (call-with-file-tools
         (lambda (req emit)
           (if (= 1 (incf round))
               (progn (funcall emit :text (format nil "  ~%[[file]]{\"op\":\"list\",\"path\":null,\"pattern\":null}"))
                      (funcall emit :done nil))
               (progn (check "null optional path and pattern default cleanly on list"
                             (search "\"entries\":" (gethash "content" (aref (gethash "messages" req) 1))))
                      (funcall emit :text "clean")
                      (funcall emit :done nil))))
         (jobj "messages" #()) (lambda (v) (write-string v emitted)))
        (check "leading whitespace before a tool call never leaks to display"
               (equal "clean" (get-output-stream-string emitted))))
      (check "non-object JSON file call returns a clean error"
             (search "JSON object" (gethash "error" (dispatch-file-call "[[file]]123"))))
      (let ((round 0) (request (jobj "messages" #())))
        (call-with-file-tools
         (lambda (req emit)
           (if (= 1 (incf round))
               (funcall emit :text
                        (format nil "<tool_call>~%[[file]]{\"op\":\"write\",\"path\":\"wrapped\",\"content\":\"from wrapper\"}~%</tool_call>"))
               (progn
                 (check "XML-wrapped tool call returns a real result"
                        (search "\"applied\":true" (gethash "content" (aref (gethash "messages" req) 1))))
                 (funcall emit :text "done")))
           (funcall emit :done nil))
         request #'identity)
        (check "XML-wrapped write executes once" (equal "from wrapper" (uiop:read-file-line "wrapped"))))
      (check "default tool call limit supports multi-step coding and self-modification workflows"
             (>= *tool-call-limit* 96))
      (let ((*tool-call-limit* 96))
        (check "Results report tool_calls_left only once the budget runs low"
               (and (null (gethash "tool_calls_left" (tool-budget-note (jobj "ok" :true) 10)))
                    (eql 6 (gethash "tool_calls_left" (tool-budget-note (jobj "ok" :true) 90))))))
      (let ((*tool-call-limit* 12)
            (calls 0))
        (check "the thirteenth tool call is skipped, and a call in the summary round ends the turn"
               (and (handler-case
                        (call-with-file-tools
                         (lambda (req emit)
                           (declare (ignore req))
                           (funcall emit :text
                                    (if (= 13 (incf calls))
                                        "[[file]]{\"op\":\"edit\",\"path\":\"note\",\"pattern\":\"pin\",\"replacement\":\"lost\",\"apply\":true}"
                                        "[[file]]{\"op\":\"list\",\"path\":\"note\"}"))
                           (funcall emit :done nil)
                           (when (> calls 14) (error "Unexpected extra request")))
                         (jobj "messages" #()) #'identity)
                      (error (e) (search "call limit" (princ-to-string e))))
                    (= calls 14)
                    (equal "pin in a haystack" (uiop:read-file-line "note")))))
      (dolist (path '("/etc/passwd" "../note" ".env" "alias"))
        (check "workspace path escape rejected" (nth-value 1 (ignore-errors (workspace-tool-path path)))))
      ;; Complete structured-tool-specs schemas for git, lisp, and custom defcommand tools.
      (let* ((specs (structured-tool-specs))
             (git-spec (find "infinity_git" specs :key (lambda (s) (gethash "name" s)) :test #'equal))
             (lisp-spec (find "infinity_lisp" specs :key (lambda (s) (gethash "name" s)) :test #'equal))
             (git-props (gethash "properties" (gethash "inputSchema" git-spec)))
             (lisp-props (gethash "properties" (gethash "inputSchema" lisp-spec))))
        (check "infinity_git schema includes all git-build-argv parameters"
               (every (lambda (k) (nth-value 1 (gethash k git-props)))
                      '("op" "stat" "oneline" "all" "action" "remote" "branch" "set_upstream"
                        "create" "start_point" "path" "source" "start_line" "end_line")))
        (check "infinity_lisp schema includes all dispatch-lisp-call parameters"
               (every (lambda (k) (nth-value 1 (gethash k lisp-props)))
                      '("op" "summary" "test_code" "timeout" "apropos" "limit" "call_id" "turn_id"
                        "command" "status" "query" "kind" "include_source" "include_details"
                        "include_revisions" "revision"))))
      ;; Custom defcommand schemas (permissive fallback vs explicit :input-schema) and mid-turn refresh.
      (unwind-protect
           (progn
             (defcommand "custom_echo" (:description "Echo text." :scope :all) (args)
               (jobj "echo" (gethash "text" args "")))
             (defcommand "custom_typed"
                 (:description "Typed tool." :scope :all
                  :input-schema (jobj "type" "object"
                                      "properties" (jobj "n" (jobj "type" "integer"))
                                      "required" #("n")
                                      "additionalProperties" :false))
                 (args)
               (jobj "double" (* 2 (gethash "n" args 0))))
             (let* ((specs (structured-tool-specs))
                    (echo-spec (find "infinity_custom_echo" specs :key (lambda (s) (gethash "name" s)) :test #'equal))
                    (typed-spec (find "infinity_custom_typed" specs :key (lambda (s) (gethash "name" s)) :test #'equal)))
               (check "Custom defcommand without schema gets permissive object schema"
                      (and echo-spec
                           (eq :true (gethash "additionalProperties" (gethash "inputSchema" echo-spec)))))
               (check "Custom defcommand with :input-schema uses exact schema"
                      (and typed-spec
                           (nth-value 1 (gethash "n" (gethash "properties" (gethash "inputSchema" typed-spec)))))))
             (let ((*request-provider* "openrouter")
                   (round 0)
                   (saw-new-tool nil))
               (call-with-file-tools
                (lambda (req emit)
                  (case (incf round)
                    (1 (funcall emit :tool-calls
                                (vector (jobj "id" "c1" "type" "function"
                                              "function" (jobj "name" "infinity_custom_echo"
                                                               "arguments" "{\"text\":\"hi\"}"))))
                       (defcommand "custom_midturn" (:description "Added mid-turn." :scope :all) (args)
                         (declare (ignore args))
                         (jobj "ok" :true)))
                    (2 (setf saw-new-tool
                             (not (null (find "infinity_custom_midturn" (gethash "tools" req)
                                              :key (lambda (tdef) (gethash "name" (gethash "function" tdef)))
                                              :test #'equal))))
                       (funcall emit :text "done")))
                  (funcall emit :done nil))
                (jobj "model" "test/model" "messages" #())
                #'identity)
               (check "Newly registered defcommand appears in OpenRouter tools on the next round"
                      saw-new-tool)))
        (ignore-errors (unregister-command "custom_echo"))
        (ignore-errors (unregister-command "custom_typed"))
        (ignore-errors (unregister-command "custom_midturn")))
      ;; Top-level :null optional arguments are stripped cleanly.
      (multiple-value-bind (res failed)
          (invoke-native-tool-call "infinity_file"
                                       "{\"op\":\"list\",\"path\":null,\"pattern\":null,\"recursive\":null}")
        (check "native dispatch strips top-level null optional args"
               (and (not failed) (vectorp (gethash "entries" res)))))
      (multiple-value-bind (res failed)
          (structured-tool-call "infinity_gui"
                                (jobj "op" "status" "symbol" :null "package" :null "code" :null "timeout" :null))
        (check "structured-tool-call strips top-level null optional args for gui status"
               (and (not failed) (equal "gui" (gethash "scope" res)))))
      (let ((specs (structured-tool-specs)))
        (flet ((schema (name)
                 (gethash "inputSchema"
                          (find name specs :key (lambda (s) (gethash "name" s)) :test #'equal))))
          (check "Native eval and write require their payloads without history or operation fields"
                 (let ((eval (schema "infinity_lisp_eval")) (write (schema "infinity_file_write")))
                   (and (equalp #("code") (gethash "required" eval))
                        (not (gethash "turn_id" (gethash "properties" eval)))
                        (equalp #("path" "content") (gethash "required" write))
                        (not (gethash "op" (gethash "properties" write))))))))
      (multiple-value-bind (result failed)
          (invoke-native-tool-call "infinity_lisp_eval" (jobj "turn_id" "t1"))
        (check "Missing Lisp source names the required argument"
               (and failed (search "\"code\"" (gethash "error" result)))))
      (multiple-value-bind (result failed)
          (invoke-native-tool-call "infinity_file_write" (jobj "path" "payload.txt" "replace_all" :false))
        (check "Missing write content names the required argument without creating a file"
               (and failed (search "\"content\"" (gethash "error" result)) (not (probe-file "payload.txt")))))
      (multiple-value-bind (result failed)
          (invoke-native-tool-call "infinity_file_write" (jobj "path" "payload.txt" "content" 1))
        (check "Wrong-type write content cannot create a file"
               (and failed (search "string for \"content\"" (gethash "error" result))
                    (not (probe-file "payload.txt")))))
      (multiple-value-bind (result failed)
          (invoke-native-tool-call "infinity_file"
                                   (jobj "op" "write" "path" "payload.txt" "content" "not saved"))
        (check "Grouped native writes point to the focused tool without changing files"
               (and failed (search "infinity_file_write" (gethash "error" result))
                    (not (probe-file "payload.txt")))))
      (let ((session (open-session (merge-pathnames "journal/" dir))))
        (unwind-protect
             (let ((*active-tool-session* session))
               (structured-tool-call "infinity_file_write" (jobj "path" "payload.txt" "content" "prior contents"))
               (multiple-value-bind (result failed)
                   (structured-tool-call "infinity_file_write" (jobj "path" "payload.txt" "content" "" "overwrite" :true))
                 (let ((id (gethash "call_id" result)))
                   (check "The focused write accepts empty content and exposes the saved diff through history"
                          (and (not failed) (equal "" (uiop:read-file-string "payload.txt"))
                               id (not (gethash "diff" result))
                               (search "-prior contents"
                                       (gethash "diff" (session-command-history :call-id id)))))))
               (multiple-value-bind (result failed)
                   (invoke-native-tool-call "infinity_lisp_eval"
                                            (jobj "code" "(error \"trace-test\")" "package" :null))
                 (let ((id (gethash "call_id" result)))
                   (check "Eval keeps the error in the reply and retains the longer trace in history"
                          (and failed (search "trace-test" (gethash "error" result))
                               (= 3 (length (gethash "backtrace" result))) id
                               (> (length (gethash "backtrace"
                                                   (json-decode (gethash "result" (session-command-history :call-id id)))))
                                  3))))))
          (close-session session)))
      ;; Malformed JSON args and unknown/out-of-scope tool names return structured tool errors and recover.
      (let ((*request-provider* "openrouter")
            (*tool-execution-scope* :all)
            (round 0)
            (events '())
            (tool-contents '()))
        (let ((*evaluation-observer* (lambda (event) (push event events))))
          (call-with-file-tools
           (lambda (req emit)
             (case (incf round)
               (1 (funcall emit :tool-calls
                           (vector (jobj "id" "bad_json" "type" "function"
                                         "function" (jobj "name" "infinity_file" "arguments" "{broken"))
                                   (jobj "id" "bad_name" "type" "function"
                                         "function" (jobj "name" "infinity_lisp" "arguments" "{\"op\":\"status\"}")))))
               (2 (let ((msgs (gethash "messages" req)))
                    (setf tool-contents
                          (list (gethash "content" (aref msgs (- (length msgs) 2)))
                                (gethash "content" (aref msgs (- (length msgs) 1))))))
                  (funcall emit :text "recovered")))
             (funcall emit :done nil))
           (jobj "model" "test/model" "messages" #())
           #'identity))
        (check "Malformed JSON and out-of-scope native tool calls return structured errors and recover"
               (and (= round 2)
                    (search "\"error\":" (first tool-contents))
                    (search "\"error\":" (second tool-contents))))
        (check "Rejected native calls are counted as tool errors in benchmark traces"
               (equal '("error" "error")
                      (mapcar (lambda (event) (gethash "status" event)) events))))
      (let ((result (dispatch-file-call "[[file]]{\"op\":\"write\",\"path\":\"bad-args.txt\",\"colour\":\"x\"}")))
        (check "An invalid write names the accepted arguments without creating the file"
               (and (search "op, path, content" (gethash "error" result))
                    (not (probe-file "bad-args.txt")))))
      (let ((result (dispatch-file-call
                     "[[file]]{\"op\":\"write\",\"path\":\"sibling-args.txt\",\"content\":\"ok\",\"replace_all\":false,\"start_line\":1}")))
        (check "Arguments of sibling file operations are ignored and reported instead of failing the call"
               (and (eq :true (gethash "applied" result))
                    (equal '("replace_all" "start_line")
                           (sort (coerce (gethash "ignored_arguments" result) 'list) #'string<))
                    (equal "ok" (uiop:read-file-string "sibling-args.txt")))))
      ;; *tool-call-limit* enforced across batched native tool calls.
      (let ((*request-provider* "openrouter")
            (*tool-call-limit* 2)
            (limit-hit nil))
        (handler-case
            (call-with-file-tools
             (lambda (req emit)
               (declare (ignore req))
               (funcall emit :tool-calls
                        (vector (jobj "id" "b1" "type" "function"
                                      "function" (jobj "name" "infinity_file" "arguments" "{\"op\":\"list\"}"))
                                (jobj "id" "b2" "type" "function"
                                      "function" (jobj "name" "infinity_file" "arguments" "{\"op\":\"list\"}"))
                                (jobj "id" "b3" "type" "function"
                                      "function" (jobj "name" "infinity_file_write"
                                                       "arguments" "{\"path\":\"blocked.txt\",\"content\":\"no\"}"))))
               (funcall emit :done nil))
             (jobj "model" "test/model" "messages" #())
             #'identity)
          (error (e) (setf limit-hit (search "call limit" (princ-to-string e)))))
        (check "Tool call limit stops batched native tool calls before over-limit write"
               (and limit-hit (not (probe-file "blocked.txt")))))
      ;; Reaching the limit skips over-limit calls and asks once, without tools, for a summary.
      (let* ((*request-provider* "openrouter")
             (*tool-call-limit* 1)
             (seen '())
             (texts '())
             (statuses '())
             (*evaluation-observer* (lambda (event) (push (gethash "status" event) statuses))))
        (call-with-file-tools
         (lambda (req emit)
           (let ((msgs (gethash "messages" req)))
             (push (list (gethash "tool_choice" req)
                         (and (plusp (length msgs)) (gethash "content" (aref msgs (1- (length msgs))))))
                   seen))
           (if (= 1 (length seen))
               (funcall emit :tool-calls
                        (vector (jobj "id" "w1" "type" "function"
                                      "function" (jobj "name" "infinity_file" "arguments" "{\"op\":\"list\"}"))
                                (jobj "id" "w2" "type" "function"
                                      "function" (jobj "name" "infinity_file_write"
                                                       "arguments" "{\"path\":\"blocked2.txt\",\"content\":\"no\"}"))))
               (funcall emit :text "summary"))
           (funcall emit :done nil))
         (jobj "model" "test/model" "messages" #())
         (lambda (text) (push text texts)))
        (check "Hitting the tool call limit grants one tool-free round for a final summary"
               (and (equal '("summary") texts)
                    (equal "none" (first (first seen)))
                    (search "limit reached" (second (first seen)))
                    (equal '("error" "completed") statuses)
                    (not (probe-file "blocked2.txt")))))
      ;; file grep supports | alternation and (...) grouping across workspace files.
      (let* ((res1 (dispatch-file-call "[[file]]{\"op\":\"grep\",\"pattern\":\"alpha|pin\",\"path\":\".\",\"recursive\":false}"))
             (m1 (gethash "matches" res1))
             (res2 (dispatch-file-call "[[file]]{\"op\":\"grep\",\"pattern\":\"(alpha|pin) \",\"path\":\".\",\"recursive\":false}"))
             (m2 (gethash "matches" res2)))
        (check "file grep supports | alternation and (...) grouping"
               (and (vectorp m1) (>= (length m1) 2)
                    (vectorp m2) (>= (length m2) 2))))
      ;; Missing/unknown op on file returns actionable error listing valid ops.
      (let ((err (gethash "error" (dispatch-file-call "[[file]]{\"path\":\"note\"}"))))
        (check "Missing file op returns actionable list of valid ops"
               (and (stringp err) (search "read" err) (search "grep" err) (search "list" err))))
      (check "Missing op is inferred for unambiguous write and replace_text calls"
             (and (eq :true (gethash "applied" (dispatch-file-call "[[file]]{\"path\":\"inferred\",\"content\":\"one\\n\"}")))
                  (eq :true (gethash "applied" (dispatch-file-call "[[file]]{\"path\":\"inferred\",\"old_text\":\"one\",\"new_text\":\"two\"}")))
                  (equal (format nil "two~%") (uiop:read-file-string "inferred"))))
      (check "Lisp balance check ignores parens in strings, comments and character literals"
             (null (lisp-balance-problem (format nil "(defun a () \"(\" #\\( ; )~%  #| ) |# 'x)~%"))))
      (check "Lisp balance check names an unclosed form and the swallowed top-level form"
             (let ((problem (lisp-balance-problem (format nil "(defun a ()~%  (list 1)~%(defun b () 2)~%"))))
               (and (search "opened at line 1, column 1" problem)
                    (search "form at line 3, column 1" problem))))
      (check "Lisp balance check reports an extra close paren and an unterminated string"
             (and (search "Unmatched ) at line 2, column 4" (lisp-balance-problem (format nil "(a)~%(b))~%")))
                  (search "Unterminated string starting at line 1, column 4"
                          (lisp-balance-problem (format nil "(a \"oops)~%")))))
      (check "Writing an unbalanced .lisp file saves it and flags the problem"
             (let ((bad (dispatch-file-call "[[file]]{\"op\":\"write\",\"path\":\"bad.lisp\",\"content\":\"(defun a ()\\n\"}"))
                   (good (dispatch-file-call "[[file]]{\"op\":\"write\",\"path\":\"good.lisp\",\"content\":\"(defun a () 1)\\n\"}")))
               (and (eq :true (gethash "applied" bad))
                    (search "Unclosed" (gethash "lisp_balance" bad))
                    (eq :true (gethash "applied" good))
                    (not (nth-value 1 (gethash "lisp_balance" good))))))
      ;; Tool descriptions clarify image boundaries, thread safety, and executables scope.
      (let* ((specs (structured-tool-specs))
             (gui-desc (gethash "description" (find "infinity_gui" specs :key (lambda (s) (gethash "name" s)) :test #'equal)))
             (exe-desc (gethash "description" (find "infinity_executables" specs :key (lambda (s) (gethash "name" s)) :test #'equal))))
        (check "Desktop tool description preserves UI-thread guidance and executables excludes source files"
               (and (search "ON-DESKTOP-THREAD" gui-desc)
                    (search "CALL-ON-DESKTOP-THREAD" gui-desc)
                    (search "RELOAD-DESKTOP-FILE" gui-desc)
                    (search "*CHAT-VIEW*" gui-desc)
                    (search "desktop/view.lisp" gui-desc)
                    (search "NOT source files" exe-desc)))))))
