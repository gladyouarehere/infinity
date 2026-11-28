(in-package :cl-user)
(eval-when (:compile-toplevel :load-toplevel :execute)
  (require :sb-posix))

;; Bounds keep an agent-visible result small even for a hostile workspace.
(defparameter +file-search-max-matches+ 200)
(defparameter +file-search-max-files+ 200)
(defparameter +file-search-max-file-bytes+ 1048576)
(defparameter +file-search-max-line-chars+ 1000)
(defparameter +file-search-max-errors+ 20)

(defun file-search-directory-p (path)
  (handler-case
      (sb-posix:s-isdir (sb-posix:stat-mode (sb-posix:lstat path)))
    (error () nil)))

(defun file-search-tool (path pattern recursive)
  "Line-oriented grep over one file or a directory tree.
PATH is a relative workspace path already validated by the caller.
Returns a JSON object with PATH, PATTERN, MATCHES, TRUNCATED and ERRORS."
  (let ((matcher (compile-file-pattern pattern))
        (matches '())
        (errors '())
        (count 0) (files 0)
        (truncated nil))
    (labels ((note-error (file message)
               (if (< (length errors) +file-search-max-errors+)
                   (push (jobj "path" file "error" message) errors)
                   (setf truncated t)))
             (scan-line (file text start end number)
               (let* ((line (subseq text start end))
                      (limit +file-search-max-line-chars+)
                      (shown nil))
                 (loop with pos = 0 while (<= pos (length line)) do
                   (multiple-value-bind (from to) (funcall matcher line pos)
                     (unless from (return))
                     (when (= count +file-search-max-matches+)
                       (setf truncated t) (throw 'search-complete nil))
                     (unless shown
                       (setf shown (subseq line 0 (min limit (length line))))
                       (when (> (length line) limit) (setf truncated t)))
                     (push (jobj "path" file "line" number "column" (1+ from)
                                 "text" shown "match" (subseq line from (min to (+ from limit)))) matches)
                     (incf count)
                     (setf pos (max to (1+ from)))))))
             (scan-file (name)
               (when (= files +file-search-max-files+)
                 (setf truncated t) (throw 'search-complete nil))
               (incf files)
               (let ((text
                       (handler-case
                           (with-open-file (in (sb-ext:parse-native-namestring name) :element-type '(unsigned-byte 8))
                             (let ((n (file-length in)))
                               (when (> n +file-search-max-file-bytes+)
                                 (setf truncated t) (note-error name "file too large") (return-from scan-file))
                               (let* ((bytes (make-array n :element-type '(unsigned-byte 8)))
                                      (end (read-sequence bytes in)))
                                 (when (find 0 bytes :end end)
                                   (note-error name "binary file") (return-from scan-file))
                                 (sb-ext:octets-to-string bytes :end end :external-format :utf-8))))
                         (error (e) (note-error name (format nil "invalid UTF-8 or unreadable file: ~A" e))
                                    (return-from scan-file)))))
                 (loop for start = 0 then (1+ newline) while (< start (length text))
                       for newline = (position #\Newline text :start start)
                       for end = (or newline (length text)) for number from 1
                       do (scan-line name text start
                                     (if (and newline (> end start) (char= #\Return (char text (1- end))))
                                         (1- end) end) number)
                       unless newline return nil))))
      (let ((name (if (stringp path) path (namestring path))))
        (catch 'search-complete
          (if (file-search-directory-p name)
              (unless (walk-file-entries name recursive
                                         (lambda (entry kind)
                                           (when (eq kind :file) (scan-file entry))))
                (setf truncated t))
              (scan-file name)))
        (jobj "path" name
              "pattern" pattern
              "matches" (coerce (nreverse matches) 'vector)
              "truncated" (if truncated :true :false)
              "errors" (coerce (nreverse errors) 'vector))))))
