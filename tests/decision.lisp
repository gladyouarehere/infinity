(in-package :cl-user)

(defun run-decision-tests ()
  (with-temp-dir (dir)
    (uiop:with-current-directory (dir)
      (with-open-file (out "target.conf" :direction :output)
        (write-line "role=invoices" out))
      (flet ((simulate (route term)
               (let ((request (jobj "messages" (vector (jobj "role" "user" "content" "find invoices")))))
                 (initial-file-lookup
                  nil request
                  (lambda (key payload)
                    (declare (ignore key))
                    (check "decision candidates contain a term from the prompt"
                           (gethash "invoices" (gethash "criteria"
                                              (gethash "term" (gethash "questions" payload)))))
                    (jobj "answers" (jobj "route" (jobj "choice" route)
                                          "term" (jobj "choice" term)))))
                 (gethash "messages" request))))
        (let ((messages (simulate "grep" "invoices")))
          (check "decision-selected grep returns the matching file"
                 (search "target.conf" (gethash "content" (aref messages 2)))))
        (check "decision can defer without file access" (= 1 (length (simulate "defer" "find"))))
        (check "an invented term cannot trigger a lookup" (= 1 (length (simulate "grep" "absent"))))
        (check "decision cannot select a write" (= 1 (length (simulate "edit" "invoices"))))
        (let ((request (jobj "messages" (vector (jobj "role" "user" "content" "find invoices")))))
          (initial-file-lookup nil request (lambda (&rest ignored) (declare (ignore ignored)) (error "offline")))
          (check "unavailable decision provider leaves the agent request usable"
                 (= 1 (length (gethash "messages" request)))))))))
