(in-package #:cl-user)

(defun run-journal-tests ()
  (flet ((refused (thunk)
           (handler-case (progn (funcall thunk) nil) (error () t)))
         (bytes-on-disk (path)
           (with-open-file (in path :element-type '(unsigned-byte 8))
             (let ((bytes (make-array (file-length in) :element-type '(unsigned-byte 8))))
               (read-sequence bytes in)
               bytes))))
    (with-temp-dir (dir)
      (let ((path (merge-pathnames "journal.jsonl" dir))
            (text (format nil "line one~%雪")) id)
        (let ((writer (open-session dir)))
          (unwind-protect
               (progn
                 (setf id (session-id writer))
                 (check "journal: a second writer cannot open the same directory"
                        (refused (lambda () (close-session (open-session dir)))))
                 (check "journal: event metadata cannot be overridden"
                        (refused (lambda () (record-event writer "prompt" "id" 99))))
                 (let ((event (record-event writer "prompt" "text" text)))
                   (check "journal: append returns a versioned record with its assigned cursor"
                          (and (= (session-cursor writer) 2 (gethash "id" event))
                               (= (gethash "version" event) 1) (integerp (gethash "timestamp" event))
                               (equal id (gethash "session_id" event)) (equal "prompt" (gethash "event" event))
                               (equal text (gethash "text" event)))))
                 (record-event writer "request.started" "request_id" "r1"))
            (close-session writer)))
        ;; The interrupted write ends even before its UTF-8 character is complete.
        (with-open-file (out path :direction :output :if-exists :append :element-type '(unsigned-byte 8))
          (write-sequence #(123 34 120 34 58 34 240 159) out))
        (let ((writer (open-session dir)))
          (unwind-protect
               (let ((events (session-events writer)))
                 (check "journal: cold replay preserves identity, order and payload; no work restarts"
                        (and (equal id (session-id writer)) (= 3 (session-cursor writer))
                             (equal '(1 2 3) (map 'list (lambda (e) (gethash "id" e)) events))
                             (equal '("session.opened" "prompt" "request.started")
                                    (map 'list (lambda (e) (gethash "event" e)) events))
                             (equal text (gethash "text" (elt events 1)))))
                 (record-event writer "prompt" "text" "after recovery"))
            (close-session writer)))
        (let ((writer (open-session dir)))
          (unwind-protect
               (check "journal: recovered tail is physically removed before the next append"
                      (and (= 4 (session-cursor writer))
                           (equal "after recovery" (gethash "text" (elt (session-events writer) 3)))))
            (close-session writer)))))
    (dolist (case '(("journal: malformed interior line blocks recovery" "{" t)
                    ("journal: malformed newline-terminated final line blocks recovery" "{" nil)
                    ("journal: valid JSON with invalid metadata blocks recovery" "{}" nil)))
      (destructuring-bind (label bad-line interior) case
        (with-temp-dir (dir)
          (let* ((path (merge-pathnames "journal.jsonl" dir))
                 (session (open-session dir)) (id (session-id session)))
            (close-session session)
            (with-open-file (out path :direction :output :if-exists :append :external-format :utf-8)
              (write-line bad-line out)
              (when interior
                (write-line (json-encode (jobj "event" "prompt" "id" 2 "session_id" id
                                               "version" 1 "timestamp" 0)) out)))
            (let ((before (bytes-on-disk path)))
              (check label (and (refused (lambda () (close-session (open-session dir))))
                                (probe-file path) (equalp before (bytes-on-disk path)))))))))))
