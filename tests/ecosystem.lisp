(in-package #:cl-user)

(defun run-ecosystem-tests ()
  (let ((repo-src (merge-pathnames "../src/" *tests-directory*))
        (saved-rev *body-revision*)
        (saved-snap *initial-source-snapshot*))
    (with-temp-dir (dir)
      (uiop:run-program (list "cp" "-r"
                              (string-right-trim "/" (sb-ext:native-namestring repo-src :as-file t))
                              (sb-ext:native-namestring (merge-pathnames "src" dir) :as-file t)))
      (unwind-protect
           (uiop:with-current-directory (dir)
             (let* ((*body-revision* "working-tree")
                    (*initial-source-snapshot* nil)
                    (session (open-session #P".infinity/"))
                    (queue (make-prompt-queue))
                    (server (start-web-viewer session queue "some/model" :port 0))
                    (port (http-server-port server)))
               (unwind-protect
                    (let ((*active-tool-session* session)
                          (*active-tool-context* (list "task_id" "foreground" "turn_id" "u1")))
                      (capture-initial-source-snapshot)
                      (ecosystem-sync-extensions)
                      (let* ((marker "Do not fence or annotate the block.")
                             (before-prompt (orchestrator-system-prompt))
                             (static-end (+ (search marker before-prompt) (length marker))))
                        (check "empty ecosystem prompt omits ALWAYS reuse and keeps static prefix exact"
                               (let ((*ecosystem-entries* (make-hash-table :test #'equal))
                                     (*ecosystem-loaded-dir* (sb-posix:getcwd)))
                                 (let ((empty-prompt (orchestrator-system-prompt)))
                                   (and (not (search "ALWAYS reuse" empty-prompt))
                                        (search "do not search for them" empty-prompt)
                                        (string= empty-prompt before-prompt :end2 static-end)
                                        (= (length empty-prompt) static-end)))))
                        ;; 1. Live eval defines a plain Lisp function (not a [[command]]) -> tracked immediately!
                        (let ((ev1 (dispatch-lisp-call
                                    (concatenate 'string +lisp-tool-prefix+
                                                 (json-encode
                                                  (jobj "op" "eval"
                                                        "code"
                                                        "(defun eco-square (n) \"Return N squared.\" (* n n))"))))))
                          (check "live eval of a defun succeeds" (eq :true (gethash "ok" ev1))))
                        (let* ((grown-prompt (orchestrator-system-prompt))
                               (eco-pos (search "Your grown Lisp ecosystem" grown-prompt)))
                          (check "growing ecosystem appends at the end so static system prompt prefix stays cache-identical"
                                 (and eco-pos
                                      (> eco-pos static-end)
                                      (string= before-prompt grown-prompt :end1 static-end :end2 static-end)
                                      (not (search "ALWAYS reuse" grown-prompt))
                                      (search "already loaded in CL-USER" grown-prompt)))))
                      (let* ((snap1 (dispatch-lisp-call
                                     (concatenate 'string +lisp-tool-prefix+
                                                  (json-encode (jobj "op" "ecosystem" "include_source" :true)))))
                             (entries (gethash "entries" snap1))
                             (fn-entry (find "eco-square" entries
                                             :key (lambda (e) (gethash "name" e)) :test #'string=)))
                        (check "ecosystem tracks live-defined defun with docstring, arglist, source, and timestamp"
                               (and fn-entry
                                    (equal "function" (gethash "kind" fn-entry))
                                    (equal "(n)" (gethash "arglist" fn-entry))
                                    (equal "Return N squared." (gethash "doc" fn-entry))
                                    (eq :false (gethash "persisted" fn-entry))
                                    (integerp (gethash "created_at" fn-entry))
                                    (eql 0 (gethash "use_count" fn-entry))
                                    (search "defun eco-square" (gethash "source" fn-entry))))
                        (check "orchestrator-system-prompt dynamically advertises the agent's grown Lisp function"
                               (and (search "eco-square" (orchestrator-system-prompt))
                                    (search "Return N squared." (orchestrator-system-prompt))))
                        ;; 2. Calling the function in a later eval increments its reuse count and last_used_at,
                        ;;    while keeping orchestrator-system-prompt stable for prompt caching & warm workers.
                        (let ((prompt-before-use (orchestrator-system-prompt)))
                          (let ((ev2 (dispatch-lisp-call
                                      (concatenate 'string +lisp-tool-prefix+
                                                   (json-encode (jobj "op" "eval" "code" "(eco-square 9)"))))))
                            (check "calling the grown function returns 81"
                                   (and (eq :true (gethash "ok" ev2))
                                        (equalp #("81") (gethash "values" ev2)))))
                          (check "incrementing use_count does not churn orchestrator-system-prompt"
                                 (string= prompt-before-use (orchestrator-system-prompt))))
                        ;; Same-eval define + call counts as 1 use, while self-recursion does not self-count.
                        (dispatch-lisp-call
                         (concatenate 'string +lisp-tool-prefix+
                                      (json-encode (jobj "op" "eval"
                                                         "code" "(defun eco-rec (n) (if (<= n 0) 0 (eco-rec (1- n)))) (defun eco-cube (x) (* x x x)) (eco-cube 3)"))))
                        (let* ((snap-se (ecosystem-snapshot))
                               (rec-e (find "eco-rec" (gethash "entries" snap-se)
                                            :key (lambda (e) (gethash "name" e)) :test #'string=))
                               (cube-e (find "eco-cube" (gethash "entries" snap-se)
                                             :key (lambda (e) (gethash "name" e)) :test #'string=)))
                          (check "same-eval define-then-call counts usage while self-recursion does not"
                                 (and rec-e cube-e
                                      (eql 0 (gethash "use_count" rec-e))
                                      (eql 1 (gethash "use_count" cube-e)))))
                        ;; Unreadable form + block comment + in-package do not drop subsequent definitions.
                        (let ((defs (ecosystem-extract-definitions
                                     "#| block comment |#
(in-package :cl-user)
(defun bad-ref () (nonexistent-pkg-xyz:boom))
(defun after-bad-ref (a) \"Still parsed.\" a)")))
                          (check "ecosystem parser survives unreadable forms and block comments"
                                 (and (find "after-bad-ref" defs :key (lambda (d) (getf d :name)) :test #'string=)
                                      (equal "Still parsed."
                                             (getf (find "after-bad-ref" defs :key (lambda (d) (getf d :name)) :test #'string=) :doc)))))
                        ;; Writing an unactivated draft under src/extensions/ must NOT show as persisted before activate.
                        (dispatch-file-call
                         (concatenate 'string +file-tool-prefix+
                                      (json-encode (jobj "op" "write"
                                                         "path" "src/extensions/unactivated-draft.lisp"
                                                         "content" "(defun eco-draft-only () :draft)"))))
                        (let ((snap-draft (ecosystem-snapshot)))
                          (check "unactivated draft file is not prematurely marked persisted by ecosystem-snapshot"
                                 (null (find "eco-draft-only" (gethash "entries" snap-draft)
                                             :key (lambda (e) (gethash "name" e)) :test #'string=))))
                        (dispatch-file-call
                         (concatenate 'string +file-tool-prefix+
                                      (json-encode (jobj "op" "delete" "path" "src/extensions/unactivated-draft.lisp"))))
                        (let* ((snap2 (ecosystem-snapshot))
                               (used-entry (find "eco-square" (gethash "entries" snap2)
                                                 :key (lambda (e) (gethash "name" e)) :test #'string=)))
                          (check "reusing eco-square increments use_count and records last_used_at"
                                 (and used-entry
                                      (eql 1 (gethash "use_count" used-entry))
                                      (integerp (gethash "last_used_at" used-entry))))
                          ;; 3. Persist the function + a macro + a custom command into src/extensions/ and activate
                          (dispatch-file-call
                           (concatenate 'string +file-tool-prefix+
                                        (json-encode
                                         (jobj "op" "write"
                                               "path" "src/extensions/math-helpers.lisp"
                                               "content"
                                               "(in-package #:cl-user)
(defun eco-square (n)
  \"Return N squared.\"
  (* n n))

(defmacro with-eco-double (var form &body body)
  \"Bind VAR to twice FORM.\"
  `(let ((,var (* 2 ,form))) ,@body))

(defcommand \"eco_math\"
    (:title \"Eco Math\"
     :description \"Compute squares via eco-square\")
  (args)
  (jobj \"sq\" (eco-square (gethash \"n\" args))))
"))))
                          (let ((act (dispatch-lisp-call
                                      (concatenate 'string +lisp-tool-prefix+
                                                   (json-encode (jobj "op" "activate"
                                                                      "paths" #("src/extensions/math-helpers.lisp")
                                                                      "summary" "Persist math helpers"))))))
                            (check "activating math-helpers extension succeeds live"
                                   (eq :true (gethash "activated" act))))
                          ;; Invoke custom command -> tracks command usage too!
                          (dispatch-tool-call "[[eco_math]]" "[[eco_math]]{\"n\":6}")
                          ;; 4. Simulate cold restart by clearing in-memory cache and reloading from disk
                          (sb-thread:with-mutex (*ecosystem-lock*)
                            (clrhash *ecosystem-entries*)
                            (setf *ecosystem-events* '()
                                  *ecosystem-loaded-dir* nil))
                          (let* ((snap3 (ecosystem-snapshot))
                                 (entries3 (gethash "entries" snap3))
                                 (sq3 (find "eco-square" entries3
                                            :key (lambda (e) (gethash "name" e)) :test #'string=))
                                 (mac3 (find "with-eco-double" entries3
                                             :key (lambda (e) (gethash "name" e)) :test #'string=))
                                 (cmd3 (find "eco_math" entries3
                                             :key (lambda (e) (gethash "name" e)) :test #'string=)))
                            (check "cold reload preserves created_at, persisted status, use_count, macro, and command"
                                   (and sq3 mac3 cmd3
                                        (eq :true (gethash "persisted" sq3))
                                        (equal "src/extensions/math-helpers.lisp" (gethash "file" sq3))
                                        (eql (gethash "created_at" fn-entry) (gethash "created_at" sq3))
                                        (eql 1 (gethash "use_count" sq3))
                                        (equal "macro" (gethash "kind" mac3))
                                        (eq :true (gethash "persisted" mac3))
                                        (equal "command" (gethash "kind" cmd3))
                                        (eql 1 (gethash "use_count" cmd3))
                                        (plusp (length (gethash "events" snap3))))))
                          ;; 5. HTTP GET /api/ecosystem returns filtered and full snapshots
                          (let* ((http-all (http-test-request port "/api/ecosystem"))
                                 (http-filt (http-test-request port "/api/ecosystem?query=square&kind=function"))
                                 (filt-json (http-response-json http-filt))
                                 (filt-entries (and (hash-table-p filt-json) (gethash "entries" filt-json))))
                            (check "GET /api/ecosystem serves full and filtered ecosystem snapshots"
                                   (and (search "HTTP/1.1 200 OK" http-all)
                                        (search "eco-square" http-all)
                                        (search "with-eco-double" http-all)
                                        (search "eco_math" http-all)
                                        (search "HTTP/1.1 200 OK" http-filt)
                                        (vectorp filt-entries)
                                        (= 1 (length filt-entries))
                                        (equal "eco-square" (gethash "name" (aref filt-entries 0))))))
                          ;; 6. ecosystem.updated event was recorded in session journal without creating chat rows
                          (check "ecosystem.updated streams as a public SSE event without cluttering chat rows"
                                 (and (find "ecosystem.updated" (session-events session)
                                            :key (lambda (e) (gethash "event" e)) :test #'string=)
                                      (not (find "ecosystem.updated" (web-visible-events session)
                                                 :key (lambda (e) (gethash "event" e)) :test #'string=))))
                          ;; 7. Rollback removes persisted extension entries cleanly and unbinds live symbols
                          (dispatch-lisp-call
                           (concatenate 'string +lisp-tool-prefix+
                                        (json-encode (jobj "op" "rollback" "revision" "r1"))))
                          (let ((after-rb (ecosystem-snapshot)))
                            (check "rollback removes rolled-back persisted extension definitions and unbinds them from RAM"
                                   (and (null (find "eco-square" (gethash "entries" after-rb)
                                                    :key (lambda (e) (gethash "name" e)) :test #'string=))
                                        (null (find "eco_math" (gethash "entries" after-rb)
                                                    :key (lambda (e) (gethash "name" e)) :test #'string=))
                                        (not (fboundp 'eco-square))
                                        (not (macro-function 'with-eco-double))))))))
                 (stop-http-server server)
                 (close-session session))))
        (ignore-errors (unregister-command "eco_math"))
        (ignore-errors (fmakunbound 'eco-square))
        (ignore-errors (fmakunbound 'with-eco-double))
        (ignore-errors (fmakunbound 'eco-rec))
        (ignore-errors (fmakunbound 'eco-cube))
        (setf *body-revision* saved-rev
              *initial-source-snapshot* saved-snap)
        (sb-thread:with-mutex (*ecosystem-lock*)
          (clrhash *ecosystem-entries*)
          (setf *ecosystem-events* '()
                *ecosystem-loaded-dir* nil))))))
