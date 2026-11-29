(in-package :cl-user)

(defun file-search-test-file (dir name text)
  (let ((path (merge-pathnames name dir)))
    (with-open-file (out path :direction :output :if-exists :supersede
                              :external-format :utf-8)
      (write-string text out))
    (namestring path)))

(defun run-file-search-tests ()
  (with-temp-dir (dir)
    (let ((file (file-search-test-file dir "a.txt"
                                       (format nil "alpha one~%beta alpha two~%third line~%alpha alpha~%")))
          (numbers (file-search-test-file dir "numbers.txt" "v12 and v345~%")))
      (let ((result (file-search-tool file "alpha" nil)))
        (check "grep returns one match per matching line in file order"
               (equal '(1 2 4)
                      (loop for m across (gethash "matches" result)
                            collect (gethash "line" m))))
        (check "grep reports the one-based column of the first match on each line"
               (equal '(1 6 1)
                      (loop for m across (gethash "matches" result)
                            collect (gethash "column" m))))
        (check "grep reports the matched text"
               (equal '("alpha" "alpha" "alpha")
                      (loop for m across (gethash "matches" result)
                            collect (gethash "match" m))))
        (check "grep reports the containing line"
               (equal "beta alpha two"
                      (gethash "text" (aref (gethash "matches" result) 1))))
        (check "grep result is bounded and not truncated"
               (and (equal :false (gethash "truncated" result))
                    (zerop (length (gethash "errors" result)))
                    (stringp (json-encode result)))))
      (let ((result (file-search-tool numbers "[0-9]+" nil)))
        (check "grep uses the shared regex compiler"
               (equal '("12")
                      (loop for m across (gethash "matches" result)
                            collect (gethash "match" m)))))
      (let ((result (file-search-tool file "^beta" nil)))
        (check "grep honours anchors"
               (and (= 1 (length (gethash "matches" result)))
                    (= 2 (gethash "line" (aref (gethash "matches" result) 0))))))
      (let* ((+file-search-max-matches+ 1)
            (result (file-search-tool file "alpha" nil)))
        (check "grep caps matches and reports truncation"
               (and (= 1 (length (gethash "matches" result)))
                    (equal :true (gethash "truncated" result)))))
      (let* ((+file-search-max-line-chars+ 5)
            (result (file-search-tool file "alpha" nil)))
        (check "grep caps displayed line length"
               (and (equal :true (gethash "truncated" result))
                    (every (lambda (m) (= 5 (length (gethash "text" m))))
                           (gethash "matches" result)))))
      (let* ((+file-search-max-file-bytes+ 4)
            (result (file-search-tool file "alpha" nil)))
        (check "grep skips oversized files with an error"
               (and (zerop (length (gethash "matches" result)))
                    (equal :true (gethash "truncated" result))
                    (search "too large"
                            (gethash "error" (aref (gethash "errors" result) 0)))))))
    (with-temp-dir (dir)
      (ensure-directories-exist (merge-pathnames "sub/deep/" dir))
      (ensure-directories-exist (merge-pathnames ".secret/" dir))
      (let ((top (file-search-test-file dir "top.txt" "needle here~%"))
            (nested (file-search-test-file dir "sub/deep/nested.txt" "needle there~%"))
            (hidden (file-search-test-file dir ".secret/hidden.txt" "needle hidden~%"))
            (link (merge-pathnames "link.txt" dir)))
        (declare (ignore nested))
        (sb-posix:symlink top (namestring link))
        (let ((result (file-search-tool (namestring dir) "needle" t)))
          (check "recursive grep finds nested files"
                 (= 2 (length (gethash "matches" result))))
          (check "recursive grep skips hidden files and symlinks"
                 (let ((paths (loop for m across (gethash "matches" result)
                                    collect (gethash "path" m))))
                   (and (notany (lambda (p) (search ".secret" p)) paths)
                        (notany (lambda (p) (search "link.txt" p)) paths))))
          (check "recursive grep reports file paths"
                 (every (lambda (m)
                          (and (stringp (gethash "path" m))
                               (member (gethash "match" m) '("needle") :test #'equal)))
                        (gethash "matches" result))))
        (let ((result (file-search-tool (namestring dir) "needle" nil)))
          (check "non-recursive grep stays in the top directory"
                 (and (= 1 (length (gethash "matches" result)))
                      (equal top (gethash "path" (aref (gethash "matches" result) 0))))))
        (check "grep reports a missing path without signaling"
               (plusp (length (gethash "errors"
                                       (file-search-tool (namestring (merge-pathnames "gone.txt" dir))
                                                         "needle" nil)))))))
    (with-temp-dir (dir)
      (let ((binary (merge-pathnames "binary.bin" dir))
            (invalid (merge-pathnames "invalid.txt" dir)))
        (with-open-file (out binary :direction :output :if-exists :supersede
                                    :element-type '(unsigned-byte 8))
          (write-sequence (make-array 7 :element-type '(unsigned-byte 8)
                                       :initial-contents '(110 101 101 100 108 101 0)) out))
        (with-open-file (out invalid :direction :output :if-exists :supersede
                                     :element-type '(unsigned-byte 8))
          (write-sequence (make-array 8 :element-type '(unsigned-byte 8)
                                       :initial-contents '(110 101 101 100 108 101 255 10)) out))
        (let ((result (file-search-tool (namestring dir) "needle" t)))
          (check "grep skips binary files and reports why"
                 (and (zerop (length (gethash "matches" result)))
                      (search "binary"
                              (gethash "error" (aref (gethash "errors" result) 0))))))
        (let ((result (file-search-tool (namestring invalid) "needle" nil)))
          (check "grep skips invalid UTF-8 and reports why"
                 (and (zerop (length (gethash "matches" result)))
                      (search "invalid UTF-8"
                              (gethash "error" (aref (gethash "errors" result) 0))))))))
    (with-temp-dir (dir)
      (let* ((raw (concatenate 'string (namestring dir) "back\\slash[1]*.txt"))
             (path (sb-ext:parse-native-namestring raw)))
        (with-open-file (out path :direction :output :if-exists :supersede
                                  :external-format :utf-8)
          (write-string "needle in odd name~%" out))
        (let ((result (file-search-tool (namestring dir) "needle" t)))
          (check "walker keeps literal backslash and glob characters in a filename"
                 (and (= 1 (length (gethash "matches" result)))
                      (equal raw (gethash "path" (aref (gethash "matches" result) 0))))))
        (let ((result (file-search-tool raw "needle" nil)))
          (check "direct grep opens a native namestring literally"
                 (and (= 1 (length (gethash "matches" result)))
                      (equal raw (gethash "path" (aref (gethash "matches" result) 0)))))))))
  (with-temp-dir (dir)
    (file-search-test-file dir "a.txt" "needle a~%")
    (file-search-test-file dir "b.txt" "needle b~%")
    (let* ((+file-search-max-files+ 1)
           (result (file-search-tool (namestring dir) "needle" t)))
      (check "grep caps the number of scanned files"
             (and (= 1 (length (gethash "matches" result)))
                  (equal :true (gethash "truncated" result)))))
    (let* ((+file-search-max-files+ 2)
           (result (file-search-tool (namestring dir) "needle" t)))
      (check "grep at exactly the file cap is not truncated"
             (and (= 2 (length (gethash "matches" result)))
                  (equal :false (gethash "truncated" result)))))
    (let* ((+file-search-max-matches+ 2)
           (result (file-search-tool (namestring dir) "needle" t)))
      (check "grep at exactly the match cap is not truncated"
             (and (= 2 (length (gethash "matches" result)))
                  (equal :false (gethash "truncated" result))))))
  (with-temp-dir (dir)
    (file-search-test-file dir "a.txt" "needle a~%")
    (ensure-directories-exist (merge-pathnames "sub/" dir))
    (file-search-test-file dir "sub/b.txt" "needle b~%")
    (let* ((+file-search-max-matches+ 1)
           (result (file-search-tool (namestring dir) "needle" t)))
      (check "grep stops at the match cap inside a subdirectory"
             (and (= 1 (length (gethash "matches" result)))
                  (equal :true (gethash "truncated" result))))))
  (with-temp-dir (dir)
    (dotimes (index 4)
      (with-open-file (out (merge-pathnames (format nil "bin~D.bin" index) dir)
                           :direction :output :if-exists :supersede
                           :element-type '(unsigned-byte 8))
        (write-sequence (make-array 3 :element-type '(unsigned-byte 8)
                                     :initial-contents '(110 101 0)) out)))
    (let* ((+file-search-max-errors+ 2)
           (result (file-search-tool (namestring dir) "needle" t)))
      (check "grep caps reported errors and marks truncation"
             (and (= 2 (length (gethash "errors" result)))
                  (equal :true (gethash "truncated" result)))))
    (let* ((+file-search-max-errors+ 4)
           (result (file-search-tool (namestring dir) "needle" t)))
      (check "grep at exactly the error cap is not truncated"
             (and (= 4 (length (gethash "errors" result)))
                  (equal :false (gethash "truncated" result))))))
  (with-temp-dir (dir)
    (let ((file (file-search-test-file dir "crlf.txt"
                                       (format nil "one~C~Ctwo needle~C~C"
                                               #\Return #\Newline #\Return #\Newline))))
      (let ((result (file-search-tool file "needle" nil)))
        (check "grep strips carriage returns from CRLF lines"
               (and (= 1 (length (gethash "matches" result)))
                    (equal "two needle"
                           (gethash "text" (aref (gethash "matches" result) 0)))
                    (= 5 (gethash "column" (aref (gethash "matches" result) 0)))))))))
