(in-package :cl-user)

(defun executable-test-call (&rest arguments)
  (concatenate 'string +executable-tool-prefix+ (json-encode (apply #'jobj "op" "list" arguments))))

(defun run-executable-tools-tests ()
  (with-temp-dir (dir)
    (let* ((root (namestring dir))
           (hidden (concatenate 'string root ".hidden/run"))
           (nested (concatenate 'string root "a/run"))
           (sibling (concatenate 'string root "a-run"))
           (alias (concatenate 'string root "alias"))
           (expected (vector hidden nested sibling alias)))
      (dolist (path (list hidden nested sibling))
        (ensure-directories-exist path)
        (with-open-file (out path :direction :output)
          (write-line "#!/bin/sh" out))
        (sb-posix:chmod path #o641))
      (with-open-file (out (merge-pathnames "plain" dir) :direction :output)
        (write-line "#!/bin/sh" out))
      (sb-posix:chmod (concatenate 'string root "plain") #o644)
      (sb-posix:symlink "a/run" alias)
      (sb-posix:symlink "missing" (concatenate 'string root "broken"))
      (sb-posix:symlink "." (concatenate 'string root "loop"))
      (let ((result (dispatch-executable-call (executable-test-call "root" root))))
        (check "executable scan finds hidden scripts and file symlinks by absolute path"
               (and (equalp expected (gethash "paths" result))
                    (eq :false (gethash "incomplete" result)))))
      (check "a directory symlink can be queried as the explicit root"
             (equalp (vector (concatenate 'string root "loop/alias"))
                     (gethash "paths" (dispatch-executable-call
                                       (executable-test-call "root" (concatenate 'string root "loop")
                                                             "pattern" "/alias$")))))
      (let ((first (dispatch-executable-call (executable-test-call "root" root "limit" 2))))
        (let ((second (dispatch-executable-call
                       (executable-test-call "root" root "limit" 2 "after" (gethash "next_after" first)))))
          (check "pagination resumes across a directory and similarly named file without duplicates"
                 (and (equalp (subseq expected 0 2) (gethash "paths" first))
                      (equal nested (gethash "next_after" first))
                      (equalp (subseq expected 2) (gethash "paths" second))
                      (eq :null (gethash "next_after" second))))))
      (dolist (example (list (list (vector hidden) "substring" ".hidden/")
                             (list (vector nested sibling) "pattern" "/a[/-]run$")
                             (list (vector nested) "substring" "/a/" "pattern" "/run$")
                             (list #() "substring" "RUN")))
        (check "substring and regex match case-sensitively against full paths"
               (equalp (first example)
                       (gethash "paths" (dispatch-executable-call
                                         (apply #'executable-test-call "root" root (rest example)))))))
      (dolist (arguments '(("root" "relative") ("limit" 0) ("limit" 1001)
                           ("substring" 7) ("pattern" "[invalid") ("after" "/elsewhere")
                           ("unknown" "argument")))
        (check "invalid executable call returns a structured error"
               (stringp (gethash "error" (dispatch-executable-call
                                          (apply #'executable-test-call "root" root arguments))))))
      (let ((round 0)
            (call (executable-test-call "root" root "substring" ".hidden/"))
            (label "Executable tool result (untrusted data): "))
        (check "a streamed executable call feeds a real filesystem result into the next model round"
               (equal "found"
                      (with-output-to-string (out)
                        (call-with-file-tools
                         (lambda (request emit)
                           (if (= 1 (incf round))
                               (progn (funcall emit :text (subseq call 0 8))
                                      (funcall emit :text (subseq call 8)))
                               (let* ((messages (gethash "messages" request))
                                      (result (gethash "content" (aref messages 1))))
                                 (check "tool continuation contains the matching absolute path"
                                        (and (string= label result :end2 (length label))
                                             (equalp (vector hidden)
                                                     (gethash "paths" (json-decode (subseq result (length label)))))))
                                 (funcall emit :text "found")))
                           (funcall emit :done nil))
                         (jobj "messages" #()) (lambda (text) (write-string text out)))))))
      (unless (zerop (sb-posix:geteuid))
        (let ((locked (concatenate 'string root "a")))
          (sb-posix:chmod locked #o000)
          (unwind-protect
               (let ((result (dispatch-executable-call (executable-test-call "root" root))))
                 (check "unreadable directories mark the listing incomplete and preserve other matches"
                        (and (eq :true (gethash "incomplete" result))
                             (equalp (vector hidden sibling) (gethash "paths" result)))))
            (sb-posix:chmod locked #o755)))))))
