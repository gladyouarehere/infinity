(in-package #:cl-user)

;; An apply must be authorized by a preview seen under the same dynamic binding.
;; These helpers emulate agents that keep independent preview memories.
(defun file-edit-test-preview (path pattern replacement)
  (let ((*file-edit-preview* nil))
    (file-edit-tool path pattern replacement)
    *file-edit-preview*))

(defun file-edit-test-apply (path pattern replacement preview)
  (let ((*file-edit-preview* preview))
    (file-edit-tool path pattern replacement t)))

(defun file-edit-test-race (path edits)
  "Run EDITS as concurrent agents; none may apply before every preview is done.
Return one apply result per edit, in order."
  (let* ((count (length edits))
         (gate (sb-thread:make-semaphore :count 0))
         (ready (sb-thread:make-semaphore :count 0))
         (results (make-array count)))
    (let ((threads
            (loop for edit in edits for index from 0
                  collect (let ((edit edit) (index index))
                            (sb-thread:make-thread
                             (lambda ()
                               (let ((preview nil) (failure nil))
                                 (handler-case
                                     (let ((*file-edit-preview* nil))
                                       (file-edit-tool path (first edit) (second edit))
                                       (setf preview *file-edit-preview*))
                                   (error (condition) (setf failure condition)))
                                 (sb-thread:signal-semaphore ready)
                                 (if failure
                                     (setf (svref results index)
                                           (jobj "error" (princ-to-string failure)))
                                     (handler-case
                                         (let ((*file-edit-preview* preview))
                                           (unless (sb-thread:wait-on-semaphore gate :timeout 10)
                                             (error "Timed out waiting for the concurrent start gate."))
                                           (setf (svref results index)
                                                 (file-edit-tool path (first edit) (second edit) t)))
                                       (error (condition)
                                         (setf (svref results index)
                                               (jobj "error" (princ-to-string condition)))))))))))))
      (dotimes (i count)
        (check "concurrent agent completed its preview"
               (sb-thread:wait-on-semaphore ready :timeout 10)))
      (dotimes (i count) (sb-thread:signal-semaphore gate))
      (dolist (thread threads)
        (check "concurrent apply finished"
               (not (eq :timeout (sb-thread:join-thread thread :default :timeout :timeout 10)))))
      results)))

(defun run-file-edit-tests ()
  (with-temp-dir (dir)
    (let ((path (sb-ext:native-namestring (merge-pathnames "Makefile" dir))))
      (labels ((save (bytes &optional (file path))
                 (with-open-file (s file :direction :output :if-exists :supersede :element-type '(unsigned-byte 8))
                   (write-sequence bytes s)))
               (text (string &optional (file path))
                 (save (sb-ext:string-to-octets string :external-format :utf-8) file))
               (atomic-text (string)
                 ;; An editor-style save: a new sibling file renamed over the target.
                 (let ((tmp (merge-pathnames "atomic.tmp" dir)))
                   (text string (sb-ext:native-namestring tmp))
                   (sb-posix:rename (sb-ext:native-namestring tmp) path)))
               (bytes-of (file)
                 (with-open-file (s file :element-type '(unsigned-byte 8))
                   (let ((data (make-array (file-length s) :element-type '(unsigned-byte 8))))
                     (read-sequence data s) data)))
               (bytes () (bytes-of path))
               (temp-files () (directory (merge-pathnames ".file-edit-*" dir)))
               (preview (pattern replacement) (file-edit-tool path pattern replacement))
               (apply-edit (pattern replacement) (file-edit-tool path pattern replacement t))
               (edit (pattern replacement) (preview pattern replacement) (apply-edit pattern replacement))
               (intact (expected) (and (equalp (bytes) expected) (null (temp-files))))
               (results-json (result) (json-encode result)))
        (let ((*file-edit-preview* nil))
          (save #(97 97 13 10 97))
          (sb-posix:chmod path #o640)
          (let ((result (preview "a" "&")))
            (check "preview reports all matches without writing"
                   (and (= 3 (gethash "matches" result)) (= 2 (gethash "changed_lines" result))
                        (equalp (bytes) #(97 97 13 10 97))))
            (check "preview reports line endings and leaves no temporary"
                   (and (equal "crlf" (gethash "line_endings" result))
                        (eq :false (gethash "final_newline" result))
                        (null (temp-files)))))
          (let ((result (apply-edit "a" "&")))
            (check "apply uses literal replacement and preserves CRLF, EOF and permissions"
                   (and (equalp (bytes) #(38 38 13 10 38))
                        (= #o640 (logand #o777 (sb-posix:stat-mode (sb-posix:stat path))))))
            (check "an unchanged preview applies without rebase" (eq :false (gethash "rebased" result))))
          (save #(10 97 10))
          (edit "$" "!")
          (check "end anchor inserts on empty and nonempty lines" (equalp (bytes) #(33 10 97 33 10)))
          (let ((*file-edit-preview-lines* 1))
            (check "bounded preview signals omissions" (eq :true (gethash "truncated" (preview "!" "x")))))
          (check "apply without matches leaves the file and directory untouched"
                 (let ((result (progn (preview "zzz" "x") (apply-edit "zzz" "x"))))
                   (and (= 0 (gethash "matches" result))
                        (intact #(33 10 97 33 10)))))
          (save #(97 98 99 100 101 102 103 10))
          (let ((*file-edit-preview-chars* 4))
            (let ((result (preview "g" "h")))
              (check "preview flags truncation even when the marker keeps the length"
                     (and (eq :true (gethash "truncated" result))
                          (equal "abcd..." (gethash "after" (aref (gethash "changes" result) 0)))))))
          (save #(97 10))
          (preview "a" "abcdef")
          (let ((*file-edit-max-output-bytes* 2))
            (check "output limit aborts apply and removes its temporary"
                   (and (gethash "error" (apply-edit "a" "abcdef"))
                        (intact #(97 10)))))
          (save #(97 98 99))
          (preview "a" "b")
          (let ((*file-edit-max-line-bytes* 2))
            (check "line limit aborts apply and leaves the file intact"
                   (and (gethash "error" (apply-edit "a" "b"))
                        (intact #(97 98 99)))))
          (save #(97))
          (check "replacement line breaks are rejected before writing"
                 (and (gethash "error" (edit "a" (string #\Newline)))
                      (intact #(97))))
          (dolist (invalid '(#(97 10 255) #(97 10 0) #(97 10 97 13 10)))
            (save invalid)
            (check "late decoding or line ending error leaves original intact"
                   (let ((*file-edit-preview* nil))
                     (and (gethash "error" (edit "a" "x")) (intact invalid)))))
          (save #(97))
          (sb-posix:link path (merge-pathnames "alias" dir))
          (check "refuses to split hard links"
                 (and (gethash "error" (edit "a" "b")) (intact #(97))))
          (delete-file (merge-pathnames "alias" dir))
          (let* ((target (merge-pathnames "symlink-target" dir))
                 (link (sb-ext:native-namestring (merge-pathnames "symlink-link" dir))))
            (save #(97) target)
            (sb-posix:symlink "symlink-target" link)
            (file-edit-tool link "a" "b")
            (check "refuses to edit through a symlink and leaves the target intact"
                   (and (gethash "error" (file-edit-tool link "a" "b" t))
                        (sb-posix:s-islnk (sb-posix:stat-mode (sb-posix:lstat link)))
                        (equalp (bytes-of target) #(97)))))

          ;; Preview authorization.
          (text "alpha
")
          (let ((*file-edit-preview* nil))
            (check "apply without a preview is refused"
                   (and (gethash "error" (apply-edit "alpha" "x"))
                        (intact #(97 108 112 104 97 10)))))
          (let ((preview (file-edit-test-preview path "alpha" "x")))
            (check "apply requires the previewed replacement"
                   (and (gethash "error" (file-edit-test-apply path "alpha" "y" preview))
                        (intact #(97 108 112 104 97 10)))))
          (let ((preview (file-edit-test-preview path "alpha" "x")))
            (check "apply requires the previewed pattern"
                   (and (gethash "error" (file-edit-test-apply path "beta" "x" preview))
                        (intact #(97 108 112 104 97 10)))))
          (let ((preview (file-edit-test-preview path "alpha" "x"))
                (other (merge-pathnames "Other" dir)))
            (text "alpha
" other)
            (check "a preview of one file cannot authorize another"
                   (and (gethash "error" (file-edit-test-apply other "alpha" "x" preview))
                        (equalp (bytes-of other) #(97 108 112 104 97 10))
                        (null (temp-files)))))
          (let ((preview (file-edit-test-preview path "alpha" "x")))
            (check "a stale preview cannot be replayed after its edit"
                   (and (eq :true (gethash "applied" (file-edit-test-apply path "alpha" "x" preview)))
                        (gethash "error" (file-edit-test-apply path "alpha" "x" preview))
                        (intact #(120 10)))))

          (text "alpha
")
          (let ((*file-edit-preview* nil))
            (preview "alpha" "x")
            (preview "alpha" "y")
            (check "the latest preview replaces the earlier one"
                   (and (gethash "error" (apply-edit "alpha" "x"))
                        (intact #(97 108 112 104 97 10))))
            (check "the latest preview still authorizes its own edit"
                   (and (eq :true (gethash "applied" (apply-edit "alpha" "y")))
                        (intact #(121 10)))))
          (text "alpha
")
          (let ((*file-edit-preview* nil))
            (preview "alpha" "x")
            (check "a failed preview is reported"
                   (gethash "error" (preview "alpha" (string #\Newline))))
            (check "a failed preview clears the remembered preview"
                   (and (gethash "error" (apply-edit "alpha" "x"))
                        (intact #(97 108 112 104 97 10)))))

          ;; Rebase and conflict.
          (text "target
other
")
          (let ((preview (file-edit-test-preview path "target" "TARGET")))
            (text "target
changed
")
            (let ((result (file-edit-test-apply path "target" "TARGET" preview)))
              (check "an unrelated external edit is rebased"
                     (and (eq :true (gethash "applied" result))
                          (eq :true (gethash "rebased" result))
                          (equalp (bytes) (sb-ext:string-to-octets "TARGET
changed
" :external-format :utf-8))
                          (null (temp-files))))))
          (text "alpha
target
beta
")
          (let ((preview (file-edit-test-preview path "target" "TARGET")))
            (text "alpha
inserted
target
beta
")
            (let ((result (file-edit-test-apply path "target" "TARGET" preview)))
              (check "a shift with preserved neighbor context rebases"
                     (and (eq :true (gethash "applied" result))
                          (eq :true (gethash "rebased" result))
                          (equalp (bytes) (sb-ext:string-to-octets "alpha
inserted
TARGET
beta
" :external-format :utf-8))
                          (null (temp-files))))))
          (text "alpha
target
")
          (let ((preview (file-edit-test-preview path "target" "TARGET")))
            (text "alpha
x
y
z
target
")
            (let ((result (file-edit-test-apply path "target" "TARGET" preview)))
              (check "a shift without preserved neighbor context conflicts"
                     (and (gethash "error" result)
                          (eq :true (gethash "conflict" result))
                          (intact (sb-ext:string-to-octets "alpha
x
y
z
target
" :external-format :utf-8))))))
          (text "target
other
")
          (let ((preview (file-edit-test-preview path "target" "TARGET")))
            (atomic-text "target
rewritten
")
            (let ((result (file-edit-test-apply path "target" "TARGET" preview)))
              (check "an unrelated atomic external save is rebased"
                     (and (eq :true (gethash "applied" result))
                          (eq :true (gethash "rebased" result))
                          (equalp (bytes) (sb-ext:string-to-octets "TARGET
rewritten
" :external-format :utf-8))
                          (null (temp-files))))))
          (text "keep
target
")
          (let ((preview (file-edit-test-preview path "target" "TARGET")))
            (text "keep
replaced by human
")
            (let* ((result (file-edit-test-apply path "target" "TARGET" preview))
                   (detail (results-json result)))
              (check "a changed target conflicts and leaves the file untouched"
                     (and (gethash "error" result)
                          (eq :true (gethash "conflict" result))
                          (eq :false (gethash "applied" result))
                          (equalp (bytes) (sb-ext:string-to-octets "keep
replaced by human
" :external-format :utf-8))
                          (null (temp-files))))
              (check "conflict detail carries expected changes and a bounded current view"
                     (let ((expected (gethash "expected" result))
                           (current (gethash "current" result)))
                       (and (stringp (gethash "error" result))
                            (vectorp expected)
                            (plusp (length expected))
                            (equal "target" (gethash "before" (aref expected 0)))
                            (vectorp current)
                            (< (length detail) 65536))))))
          (text "target
")
          (let ((preview (file-edit-test-preview path "target" "x")))
            (text "targets
")
            (let ((result (file-edit-test-apply path "target" "x" preview)))
              (check "a changed passage with the same match count conflicts"
                     (and (gethash "error" result)
                          (eq :true (gethash "conflict" result))
                          (= 1 (length (gethash "expected" result)))
                          (= 1 (length (gethash "current" result)))
                          (equal "targets" (gethash "before" (aref (gethash "current" result) 0)))
                          (intact (sb-ext:string-to-octets "targets
" :external-format :utf-8))))))
          (text "target
")
          (let ((preview (file-edit-test-preview path "target" "x")))
            (text "target
target
")
            (let ((result (file-edit-test-apply path "target" "x" preview)))
              (check "an ambiguous target after an external edit conflicts"
                     (and (gethash "error" result)
                          (eq :true (gethash "conflict" result))
                          (= 1 (length (gethash "expected" result)))
                          (= 2 (length (gethash "current" result)))
                          (intact (sb-ext:string-to-octets "target
target
" :external-format :utf-8))))))
          (text "target
")
          (let ((preview (file-edit-test-preview path "target" "x")))
            (text "target
target
")
            (let ((*file-edit-preview-lines* 1))
              (let ((result (file-edit-test-apply path "target" "x" preview)))
                (check "conflict vectors honor the preview line bound"
                       (and (eq :true (gethash "conflict" result))
                            (= 1 (length (gethash "expected" result)))
                            (= 1 (length (gethash "current" result)))
                            (eq :true (gethash "truncated" result))
                            (intact (sb-ext:string-to-octets "target
target
" :external-format :utf-8)))))))

          ;; Independent agents, deterministic ordering.
          (text "alpha
beta
")
          (let ((first (file-edit-test-preview path "alpha" "ALPHA"))
                (second (file-edit-test-preview path "beta" "BETA")))
            (check "the first independent preview applies"
                   (eq :true (gethash "applied" (file-edit-test-apply path "alpha" "ALPHA" first))))
            (let ((result (file-edit-test-apply path "beta" "BETA" second)))
              (check "an independent preview rebases onto another agent's save"
                     (and (eq :true (gethash "applied" result))
                          (eq :true (gethash "rebased" result)))))
            (check "both independent edits survive the rename"
                   (intact (sb-ext:string-to-octets "ALPHA
BETA
" :external-format :utf-8))))
          (text "needle
")
          (let ((first (file-edit-test-preview path "needle" "FIRST"))
                (second (file-edit-test-preview path "needle" "SECOND")))
            (check "the first of two overlapping previews applies"
                   (eq :true (gethash "applied" (file-edit-test-apply path "needle" "FIRST" first))))
            (let* ((result (file-edit-test-apply path "needle" "SECOND" second))
                   (expected (gethash "expected" result)))
              (check "the stale overlapping preview conflicts"
                     (and (gethash "error" result)
                          (eq :true (gethash "conflict" result))
                          (intact #(70 73 82 83 84 10))))
              (check "overlap conflict reports expected and current passages"
                     (let ((current (gethash "current" result)))
                       (and (vectorp expected)
                            (plusp (length expected))
                            (equal "needle" (gethash "before" (aref expected 0)))
                            (vectorp current)
                            (plusp (length current))
                            (equal "FIRST" (gethash "before" (aref current 0))))))))

          ;; Real concurrent agents.
          (text "alpha
beta
")
          (let ((results (file-edit-test-race path '(("alpha" "ALPHA") ("beta" "BETA")))))
            (check "concurrent disjoint agents both apply"
                   (every (lambda (result) (eq :true (gethash "applied" result))) results))
            (check "a concurrent disjoint save rebases across a rename"
                   (some (lambda (result) (eq :true (gethash "rebased" result))) results))
            (check "concurrent disjoint edits keep both changes"
                   (intact (sb-ext:string-to-octets "ALPHA
BETA
" :external-format :utf-8))))
          (text "needle
")
          (let* ((results (file-edit-test-race path '(("needle" "FIRST") ("needle" "SECOND"))))
                 (winners (remove-if-not (lambda (result) (eq :true (gethash "applied" result))) results))
                 (losers (remove-if-not (lambda (result) (gethash "error" result)) results))
                 (winner-first (eq :true (gethash "applied" (aref results 0))))
                 (expected (sb-ext:string-to-octets (if winner-first "FIRST
" "SECOND
") :external-format :utf-8)))
            (check "exactly one concurrent overlapping edit wins"
                   (and (= 1 (length winners)) (= 1 (length losers))))
            (check "concurrent overlap loser reports expected and current passages"
                   (let* ((result (aref losers 0))
                          (expected (gethash "expected" result))
                          (current (gethash "current" result)))
                     (and (gethash "error" result)
                          (eq :true (gethash "conflict" result))
                          (eq :false (gethash "applied" result))
                          (vectorp expected)
                          (plusp (length expected))
                          (equal "needle" (gethash "before" (aref expected 0)))
                          (vectorp current)
                          (plusp (length current))
                          (equal (if winner-first "FIRST" "SECOND")
                                 (gethash "before" (aref current 0))))))
            (check "concurrent overlap leaves exactly the winner's file"
                   (intact expected))))))))
