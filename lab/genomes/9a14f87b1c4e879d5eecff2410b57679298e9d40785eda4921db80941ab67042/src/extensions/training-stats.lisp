;;;; training-stats.lisp -- reusable capability: summarize a training log into JSON.
;;;;
;;;; Log format: one event per line, e.g.
;;;;   2026-11-19T14:00:00Z INFO user=alice event=request
;;;; Usage (from the workspace root):
;;;;   (training-stats-write "logs/training.log" "training-stats.json")
;;;; Output: {"lines_total":N,"level_counts":{"INFO":n,"WARN":n,"ERROR":n},
;;;;          "error_users":{"user":n,...}}  (only users with ERROR lines)

(defun training-stats-from-log (path)
  "Return a hash table with lines_total, level_counts and error_users for the log at PATH."
  (let ((total 0) (info 0) (warn 0) (err 0)
        (users (make-hash-table :test 'equal))
        (error-users (make-hash-table :test 'equal)))
    (with-open-file (in path :direction :input :external-format :utf-8)
      (loop for line = (read-line in nil nil)
            while line
            do (let ((fields (infinity-split-whitespace line)))
                 (when fields
                   (incf total)
                   (let ((level (second fields))
                         (user nil))
                     (dolist (f fields)
                       (when (and (> (length f) 5) (string= "user=" f :end2 5))
                         (setf user (subseq f 5))))
                     (cond ((equal level "INFO") (incf info))
                           ((equal level "WARN") (incf warn))
                           ((equal level "ERROR")
                            (incf err)
                            (when user
                              (incf (gethash user users 0))))))))))
    (maphash (lambda (k v) (setf (gethash k error-users) v)) users)
    (let ((result (make-hash-table :test 'equal))
          (levels (make-hash-table :test 'equal)))
      (setf (gethash "INFO" levels) info
            (gethash "WARN" levels) warn
            (gethash "ERROR" levels) err)
      (setf (gethash "lines_total" result) total
            (gethash "level_counts" result) levels
            (gethash "error_users" result) error-users)
      result)))

(defun training-stats-write (&optional (log "logs/training.log") (out "training-stats.json"))
  "Compute stats for LOG and write them as JSON to OUT. Returns the JSON string."
  (let ((json (json-encode (training-stats-from-log log))))
    (with-open-file (o out :direction :output :if-exists :supersede
                           :if-does-not-exist :create :external-format :utf-8)
      (write-string json o)
      (terpri o))
    json))
