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
             (>= *tool-call-limit* 40))
      (let ((*tool-call-limit* 12)
            (calls 0))
        (check "the thirteenth tool call fails before applying its edit"
               (and (handler-case
                        (call-with-file-tools
                         (lambda (req emit)
                           (declare (ignore req))
                           (funcall emit :text
                                    (if (= 13 (incf calls))
                                        "[[file]]{\"op\":\"edit\",\"path\":\"note\",\"pattern\":\"pin\",\"replacement\":\"lost\",\"apply\":true}"
                                        "[[file]]{\"op\":\"list\",\"path\":\"note\"}"))
                           (funcall emit :done nil)
                           (when (> calls 13) (error "Unexpected extra request")))
                         (jobj "messages" #()) #'identity)
                      (error (e) (search "call limit" (princ-to-string e))))
                    (= calls 13)
                    (equal "pin in a haystack" (uiop:read-file-line "note")))))
      (dolist (path '("/etc/passwd" "../note" ".env" "alias"))
        (check "workspace path escape rejected" (nth-value 1 (ignore-errors (workspace-tool-path path))))))))
