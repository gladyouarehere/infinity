(in-package :cl-user)

(defun file-walk-test-write (dir name text)
  (let ((path (merge-pathnames name dir)))
    (with-open-file (out path :direction :output :if-exists :supersede)
      (write-string text out))
    path))

(defun file-walk-test-paths (result)
  (map 'list (lambda (entry) (gethash "path" entry)) (gethash "entries" result)))

(defun run-file-walk-tests ()
  (with-temp-dir (dir)
    (let ((root (namestring dir)))
      (file-walk-test-write dir "a.txt" "a")
      (file-walk-test-write dir "b.md" "b")
      (file-walk-test-write dir ".hidden" "hidden")
      (ensure-directories-exist (merge-pathnames "sub/" dir))
      (file-walk-test-write dir "sub/c.txt" "c")
      (sb-posix:symlink "a.txt" (namestring (merge-pathnames "link.txt" dir)))
      (let ((seen '()) (complete nil))
        (setf complete
              (walk-file-entries root nil (lambda (path kind) (push (list path kind) seen))))
        (setf seen (nreverse seen))
        (check "walker reports a complete walk" complete)
        (check "walker reports only visible immediate entries"
               (equal (mapcar #'first seen)
                      (list (namestring (merge-pathnames "a.txt" dir))
                            (namestring (merge-pathnames "b.md" dir))
                            (namestring (merge-pathnames "sub" dir)))))
        (check "walker reports entry kinds"
               (equal (mapcar #'second seen) '(:file :file :directory))))
      (let ((seen '()))
        (walk-file-entries root t (lambda (path kind) (push (list path kind) seen)))
        (check "walker descends into subdirectories"
               (equal (mapcar #'first (nreverse seen))
                      (list (namestring (merge-pathnames "a.txt" dir))
                            (namestring (merge-pathnames "b.md" dir))
                            (namestring (merge-pathnames "sub" dir))
                            (namestring (merge-pathnames "sub/c.txt" dir))))))
      (check "callback may exit the walker nonlocally"
             (eq :stopped
                 (block stop
                   (walk-file-entries root t
                                      (lambda (path kind)
                                        (declare (ignore path kind))
                                        (return-from stop :stopped)))
                   :continued)))
      (let ((result (file-list-tool root nil nil)))
        (check "file list returns visible entries"
               (equal (file-walk-test-paths result)
                      (list (namestring (merge-pathnames "a.txt" dir))
                            (namestring (merge-pathnames "b.md" dir))
                            (namestring (merge-pathnames "sub" dir)))))
        (check "file list reports entry types"
               (equal (map 'list (lambda (entry) (gethash "type" entry))
                           (gethash "entries" result))
                      '("file" "file" "directory")))
        (check "small file list is not truncated"
               (eq :false (gethash "truncated" result))))
      (let ((result (file-list-tool root "a" t)))
        (check "file list pattern matches basenames"
               (equal (file-walk-test-paths result)
                      (list (namestring (merge-pathnames "a.txt" dir))))))
      (let ((*file-list-limit* 2))
        (let ((result (file-list-tool root nil t)))
          (check "file list is bounded" (= 2 (length (gethash "entries" result))))
          (check "bounded file list is marked truncated"
                 (eq :true (gethash "truncated" result)))))
      (let ((*file-list-limit* 2))
        (let ((result (file-list-tool root "a" t)))
          (check "file list limit counts only matching entries"
                 (and (= 1 (length (gethash "entries" result)))
                      (eq :false (gethash "truncated" result))))))
      (let ((*file-list-limit* 0))
        (let ((result (file-list-tool root nil t)))
          (check "zero file list limit returns nothing and reports truncation"
                 (and (zerop (length (gethash "entries" result)))
                      (eq :true (gethash "truncated" result))))))
      (let ((*file-list-limit* 3))
        (let ((result (file-list-tool root nil t)))
          (check "file list truncates inside a subdirectory"
                 (and (= 3 (length (gethash "entries" result)))
                      (eq :true (gethash "truncated" result))))))
      (let ((*file-list-limit* 4))
        (let ((result (file-list-tool root nil t)))
          (check "file list at exactly the limit is not truncated"
                 (and (= 4 (length (gethash "entries" result)))
                      (eq :false (gethash "truncated" result))))))
      (check "listing a single file returns that file"
             (equal (file-walk-test-paths
                     (file-list-tool (merge-pathnames "a.txt" dir) nil nil))
                    (list (namestring (merge-pathnames "a.txt" dir)))))
      (check "listing a missing path returns an error object"
             (stringp (gethash "error" (file-list-tool (merge-pathnames "missing" dir) nil nil))))))
  (with-temp-dir (dir)
    (let ((root (namestring dir)))
      (file-walk-test-write dir "a.txt" "a")
      (file-walk-test-write dir "b.txt" "b")
      (let ((seen '()) (complete t))
        (setf complete
              (walk-file-entries root nil
                                 (lambda (path kind)
                                   (declare (ignore kind))
                                   (push path seen)
                                   (when (search "a.txt" path)
                                     (delete-file (namestring (merge-pathnames "b.txt" dir)))))))
        (check "walker skips an entry that vanishes mid-walk"
               (equal (nreverse seen)
                      (list (namestring (merge-pathnames "a.txt" dir)))))
        (check "walker reports an incomplete walk" (null complete)))))
  (unless (zerop (sb-posix:geteuid))
    (with-temp-dir (dir)
      (let ((root (namestring dir))
            (locked (merge-pathnames "locked/" dir)))
        (file-walk-test-write dir "top.txt" "needle")
        (ensure-directories-exist locked)
        (file-walk-test-write locked "inner.txt" "needle")
        (sb-posix:chmod (namestring locked) #o000)
        (unwind-protect
             (let ((listed (file-list-tool root nil t))
                   (grep (file-search-tool root "needle" t)))
               (check "listing skips an unreadable subdirectory"
                      (equal (file-walk-test-paths listed)
                             (list (namestring (merge-pathnames "locked" dir))
                                   (namestring (merge-pathnames "top.txt" dir)))))
               (check "listing a tree with an unreadable subdirectory reports no error"
                      (null (gethash "error" listed)))
               (check "listing marks an unreadable subdirectory as truncated"
                      (eq :true (gethash "truncated" listed)))
               (check "grep skips an unreadable subdirectory"
                      (equal (list (namestring (merge-pathnames "top.txt" dir)))
                             (loop for match across (gethash "matches" grep)
                                   collect (gethash "path" match))))
               (check "grep marks an unreadable subdirectory as truncated"
                      (eq :true (gethash "truncated" grep))))
          (sb-posix:chmod (namestring locked) #o755))))))
