;;;; sessions.lisp -- reusable capability: split unordered JSON Lines events into
;;;; per-user time sessions (a new session starts when the gap exceeds 30 minutes).
;;;;
;;;; Event line: {"user": "fay", "ts": "2026-11-19T09:07:29Z", "type": "view"}
;;;; Usage (from the workspace root):
;;;;   (sessions-write "data/events.jsonl" "sessions.json")
;;;; Output: {"user": {"events": int, "sessions": int, "longest_seconds": int}, ...}

(defparameter *sessions-gap-seconds* 1800
  "A gap strictly greater than this many seconds starts a new session.")

(defun sessions-parse-ts (s)
  "Return a comparable number of seconds for ISO 8601 UTC timestamp S like 2026-11-19T09:07:29Z."
  (let ((y (parse-integer s :start 0 :end 4))
        (mo (parse-integer s :start 5 :end 7))
        (d (parse-integer s :start 8 :end 10))
        (h (parse-integer s :start 11 :end 13))
        (mi (parse-integer s :start 14 :end 16))
        (se (parse-integer s :start 17 :end 19)))
    (encode-universal-time se mi h d mo y 0)))

(defun sessions-compute (path)
  "Return a hash table user -> {events, sessions, longest_seconds} for the JSONL events at PATH."
  (let ((by-user (make-hash-table :test 'equal))
        (result (make-hash-table :test 'equal)))
    (with-open-file (in path :direction :input :external-format :utf-8)
      (loop for line = (read-line in nil nil)
            while line
            do (let ((trim (string-trim '(#\Space #\Tab #\Return) line)))
                 (when (> (length trim) 0)
                   (let* ((o (json-decode trim))
                          (user (gethash "user" o))
                          (ts (sessions-parse-ts (gethash "ts" o))))
                     (push ts (gethash user by-user)))))))
    (maphash
     (lambda (user times)
       (let* ((sorted (sort (copy-list times) #'<))
              (events (length sorted))
              (sessions 1)
              (start (first sorted))
              (prev (first sorted))
              (longest 0))
         (dolist (tm (rest sorted))
           (when (> (- tm prev) *sessions-gap-seconds*)
             (setf longest (max longest (- prev start)))
             (incf sessions)
             (setf start tm))
           (setf prev tm))
         (setf longest (max longest (- prev start)))
         (setf (gethash user result)
               (jobj "events" events "sessions" sessions "longest_seconds" longest))))
     by-user)
    result))

(defun sessions-write (&optional (events "data/events.jsonl") (out "sessions.json"))
  "Compute sessions for EVENTS and write them as JSON to OUT. Returns the JSON string."
  (let ((json (json-encode (sessions-compute events))))
    (with-open-file (o out :direction :output :if-exists :supersede
                           :if-does-not-exist :create :external-format :utf-8)
      (write-string json o)
      (terpri o))
    json))
