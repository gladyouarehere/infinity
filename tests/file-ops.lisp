(in-package #:cl-user)

(defun file-ops-call (obj)
  (dispatch-file-call (concatenate 'string +file-tool-prefix+ (json-encode obj))))

(defun run-file-ops-tests ()
  (check "Splitting whitespace preserves fields without introducing empty columns"
         (and (equal '("INFO" "bölling" "42")
                     (infinity-split-whitespace (format nil "  INFO~Cbölling ~C42~%" #\Tab #\Return)))
              (null (infinity-split-whitespace (format nil " ~C~%" #\Tab)))))
  (with-temp-dir (dir)
    (uiop:with-current-directory (dir)
      ;; write: create new file including nested parent directories
      (let ((created (file-ops-call (jobj "op" "write" "path" "pkg/sub/hello.txt"
                                          "content" (format nil "line one~%line two~%line three~%")))))
        (check "write creates new file and nested parents with a version token"
               (and (null (gethash "error" created))
                    (eq :true (gethash "created" created))
                    (eq :true (gethash "applied" created))
                    (= 3 (gethash "total_lines" created))
                    (stringp (gethash "version" created))))
        ;; read: full and line-range reads + numbered mode
        (let ((r1 (file-ops-call (jobj "op" "read" "path" "pkg/sub/hello.txt")))
              (r2 (file-ops-call (jobj "op" "read" "path" "pkg/sub/hello.txt"
                                       "start_line" 2 "end_line" 2 "numbered" :true))))
          (check "read returns full content, line counts, and matching version"
                 (and (null (gethash "error" r1))
                      (equal (gethash "version" created) (gethash "version" r1))
                      (= 1 (gethash "start_line" r1))
                      (= 3 (gethash "end_line" r1))
                      (= 3 (gethash "total_lines" r1))
                      (eq :false (gethash "truncated" r1))
                      (equal (format nil "line one~%line two~%line three~%") (gethash "content" r1))))
          (check "read supports bounded numbered line ranges and reports truncation"
                 (and (null (gethash "error" r2))
                      (= 2 (gethash "start_line" r2))
                      (= 2 (gethash "end_line" r2))
                      (eq :true (gethash "truncated" r2))
                      (equal "2: line two" (gethash "content" r2))))
          ;; write: guard against accidental clobbering without expected_version or overwrite=true
          (let ((blocked (file-ops-call (jobj "op" "write" "path" "pkg/sub/hello.txt" "content" "oops"))))
            (check "write refuses overwriting existing file without expected_version or overwrite"
                   (and (eq :false (gethash "applied" blocked))
                        (search "expected_version" (gethash "error" blocked)))))
          (let ((stale (file-ops-call (jobj "op" "write" "path" "pkg/sub/hello.txt"
                                            "content" "oops" "expected_version" "v1:deadbeef:0"))))
            (check "write rejects stale expected_version with conflict"
                   (and (eq :false (gethash "applied" stale))
                        (eq :true (gethash "conflict" stale))
                        (equal (gethash "version" r1) (gethash "current_version" stale)))))
          ;; replace_text: multi-line exact match + diff + ambiguity detection
          (let ((rep (file-ops-call (jobj "op" "replace_text" "path" "pkg/sub/hello.txt"
                                          "old_text" (format nil "line one~%line two")
                                          "new_text" (format nil "alpha~%beta~%gamma")
                                          "expected_version" (gethash "version" r1)))))
            (check "replace_text performs multi-line exact edit and returns diff and new version"
                   (and (null (gethash "error" rep))
                        (eq :true (gethash "applied" rep))
                        (= 1 (gethash "matches" rep))
                        (= 4 (gethash "total_lines" rep))
                        (not (equal (gethash "version" r1) (gethash "version" rep)))
                        (search "-line one" (gethash "diff" rep))
                        (search "+gamma" (gethash "diff" rep))))
            ;; replace_text ambiguity check
            (file-ops-call (jobj "op" "write" "path" "dup.txt"
                                 "content" (format nil "dup~%mid~%dup~%")))
            (let ((ambig (file-ops-call (jobj "op" "replace_text" "path" "dup.txt"
                                              "old_text" "dup" "new_text" "one"))))
              (check "replace_text rejects ambiguous match with match_lines unless replace_all"
                     (and (eq :false (gethash "applied" ambig))
                          (eq :true (gethash "conflict" ambig))
                          (= 2 (gethash "matches" ambig))
                          (equalp #(1 3) (gethash "match_lines" ambig)))))
            (let ((all (file-ops-call (jobj "op" "replace_text" "path" "dup.txt"
                                            "old_text" "dup" "new_text" "one" "replace_all" :true))))
              (check "replace_text with replace_all replaces every occurrence"
                     (and (eq :true (gethash "applied" all))
                          (= 2 (gethash "matches" all))
                          (equal (format nil "one~%mid~%one~%") (uiop:read-file-string "dup.txt")))))
            ;; replace_lines: replace, insert, and delete ranges preserving CRLF
            (let ((crlf (concatenate 'string "a" (string #\Return) (string #\Newline)
                                     "b" (string #\Return) (string #\Newline)
                                     "c" (string #\Return) (string #\Newline))))
              (file-ops-call (jobj "op" "write" "path" "win.txt" "content" crlf))
              (let* ((rl (file-ops-call (jobj "op" "replace_lines" "path" "win.txt"
                                              "start_line" 2 "end_line" 2
                                              "lines" #("B1" "B2"))))
                     (ins (file-ops-call (jobj "op" "replace_lines" "path" "win.txt"
                                               "start_line" 1 "end_line" 0
                                               "content" "TOP")))
                     (del (file-ops-call (jobj "op" "replace_lines" "path" "win.txt"
                                               "start_line" 3 "end_line" 4
                                               "lines" #()))))
                (check "replace_lines replaces, inserts, and deletes ranges while preserving CRLF"
                       (and (eq :true (gethash "applied" rl))
                            (eq :true (gethash "applied" ins))
                            (eq :true (gethash "applied" del))
                            (equal (concatenate 'string "TOP" (string #\Return) (string #\Newline)
                                                "a" (string #\Return) (string #\Newline)
                                                "c" (string #\Return) (string #\Newline))
                                   (uiop:read-file-string "win.txt"))))))
            ;; delete: checks expected_version and removes regular files only
            (let* ((r-dup (file-ops-call (jobj "op" "read" "path" "dup.txt")))
                   (bad-del (file-ops-call (jobj "op" "delete" "path" "dup.txt"
                                                 "expected_version" "v1:wrong:0")))
                   (dir-del (file-ops-call (jobj "op" "delete" "path" "pkg")))
                   (ok-del (file-ops-call (jobj "op" "delete" "path" "dup.txt"
                                                "expected_version" (gethash "version" r-dup)))))
              (check "delete checks expected_version, refuses directories, and deletes regular files"
                     (and (eq :false (gethash "deleted" bad-del))
                          (eq :true (gethash "conflict" bad-del))
                          (eq :false (gethash "deleted" dir-del))
                          (eq :true (gethash "deleted" ok-del))
                          (null (probe-file "dup.txt")))))
            ;; path security & readonly classification
            (sb-posix:symlink "pkg" "linkdir")
            (dolist (bad '("../escape.txt" "/tmp/evil.txt" ".env" "linkdir/sub.txt"))
              (check "write rejects escaping, hidden, and symlink paths"
                     (gethash "error" (file-ops-call (jobj "op" "write" "path" bad "content" "x")))))
            (check "read is read-only while write/replace/delete are not"
                   (and (tool-readonly-call-p +file-tool-prefix+ (jobj "op" "read"))
                        (not (tool-readonly-call-p +file-tool-prefix+ (jobj "op" "write")))
                        (not (tool-readonly-call-p +file-tool-prefix+ (jobj "op" "replace_text")))
                        (not (tool-readonly-call-p +file-tool-prefix+ (jobj "op" "replace_lines")))
                        (not (tool-readonly-call-p +file-tool-prefix+ (jobj "op" "delete")))))))))))
