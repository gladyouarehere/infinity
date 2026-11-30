(in-package #:cl-user)

(eval-when (:compile-toplevel :load-toplevel :execute)
  (require :sb-posix))

;;; Core workspace file primitives: read, write, replace_text, replace_lines, delete.
;;; Shares serialization mutexes, limits, and UTF-8 rules with file-edit.lisp.

;; Large windows let a model read a whole file in one call; each extra call resends the conversation.
(defparameter *file-read-default-lines* 400)
(defparameter *file-read-max-lines* 1000)
(defparameter *file-read-max-chars* 65536)
(defparameter *file-diff-max-chars* 8000)

(defun infinity-split-whitespace (text)
  "Return the nonempty fields of TEXT separated by ASCII whitespace."
  (flet ((separator-p (character)
           (member (char-code character) '(9 10 11 12 13 32))))
    (loop with end = 0
          for start = (position-if-not #'separator-p text :start end)
          while start
          do (setf end (or (position-if #'separator-p text :start start) (length text)))
          collect (subseq text start end))))

(defun file-content-version (bytes)
  "Deterministic content version token (64-bit FNV-1a digest + byte length)."
  (let ((hash #xcbf29ce484222325)
        (prime #x100000001b3)
        (mask #xffffffffffffffff))
    (loop for b across bytes do
      (setf hash (logand (* (logxor hash b) prime) mask)))
    (format nil "v1:~16,'0x:~D" hash (length bytes))))

(defun workspace-write-path (name)
  "Validate a relative workspace path for creating or replacing a regular file.
Allows non-existent parent directories and target leaf, while rejecting absolute,
hidden, empty, traversal, and symlink components."
  (unless (and (stringp name) (plusp (length name)) (not (find (code-char 0) name)))
    (error "Expected a relative path"))
  (when (string= name ".")
    (error "Expected a file path, not '.'"))
  (let ((missing-ancestor nil))
    (loop for start = 0 then (1+ slash)
          for slash = (position #\/ name :start start)
          for end = (or slash (length name))
          do (when (or (= start end) (char= #\. (char name start)))
               (error "Absolute, hidden, empty and dot components are not allowed"))
             (unless missing-ancestor
               (let* ((prefix (subseq name 0 end))
                      (st (handler-case (sb-posix:lstat prefix)
                            (sb-posix:syscall-error (c)
                              (if (= (sb-posix:syscall-errno c) sb-posix:enoent)
                                  nil
                                  (error c))))))
                 (cond
                   ((null st) (setf missing-ancestor t))
                   (slash
                    (unless (sb-posix:s-isdir (sb-posix:stat-mode st))
                      (error "Expected a real directory for parent ~A" prefix)))
                   (t
                    (unless (sb-posix:s-isreg (sb-posix:stat-mode st))
                      (error "Expected a regular file for ~A" prefix))))))
          unless slash return name)))

(defun workspace-directory-path (name)
  "Validate a relative workspace directory path ('.' or existing real directory)."
  (if (string= name ".")
      "."
      (let* ((validated (workspace-tool-path name))
             (st (sb-posix:lstat validated)))
        (unless (sb-posix:s-isdir (sb-posix:stat-mode st))
          (error "Expected a workspace directory for ~A" name))
        validated)))

(defun file-read-utf8-bytes (namestring)
  "Read a regular UTF-8 file strictly. Return (values text bytes stat)."
  (let ((st (sb-posix:lstat namestring)))
    (unless (sb-posix:s-isreg (sb-posix:stat-mode st))
      (error "Expected a regular file."))
    (with-open-file (in (sb-ext:parse-native-namestring namestring)
                        :direction :input :element-type '(unsigned-byte 8))
      (let ((size (file-length in)))
        (when (> size *file-edit-max-input-bytes*)
          (error "File exceeds the input size limit."))
        (let* ((bytes (make-array size :element-type '(unsigned-byte 8)))
               (count (read-sequence bytes in)))
          (when (< count size)
            (setf bytes (subseq bytes 0 count)))
          (when (find 0 bytes)
            (error "Refusing to read or edit a binary file."))
          (let ((text (handler-case
                          (sb-ext:octets-to-string bytes :external-format :utf-8)
                        (error (c) (error "File is not valid UTF-8: ~A" c)))))
            (unless (equalp bytes (sb-ext:string-to-octets text :external-format :utf-8))
              (error "File is not valid UTF-8."))
            (values text bytes st)))))))

(defun file-split-lines (text &key (allow-mixed t))
  "Split TEXT into (values lines-vector eol final-newline).
EOL is :lf, :crlf, :mixed, or :none."
  (let ((lines (make-array 16 :adjustable t :fill-pointer 0))
        (len (length text))
        (start 0)
        (eol nil)
        (final-newline nil))
    (flet ((note-eol (style)
             (cond ((null eol) (setf eol style))
                   ((eq eol style) nil)
                   (allow-mixed (setf eol :mixed))
                   (t (error "Mixed line endings in file.")))))
      (loop for i from 0 below len
            for ch = (char text i)
            do (cond
                 ((char= ch #\Newline)
                  (let ((cr (and (> i start) (char= (char text (1- i)) #\Return))))
                    (note-eol (if cr :crlf :lf))
                    (vector-push-extend (subseq text start (if cr (1- i) i)) lines)
                    (setf start (1+ i)
                          final-newline t)))
                 ((char= ch #\Return)
                  (unless (and (< (1+ i) len) (char= (char text (1+ i)) #\Newline))
                    (error "Unsupported bare carriage return in file.")))))
      (when (< start len)
        (vector-push-extend (subseq text start len) lines)
        (setf final-newline nil)))
    (values lines (or eol :none) final-newline)))

(defun file-join-lines (lines eol final-newline)
  "Rejoin LINES vector using EOL (:crlf or :lf) and optional trailing newline."
  (let ((sep (if (eq eol :crlf) (coerce '(#\Return #\Newline) 'string) (string #\Newline)))
        (count (length lines)))
    (with-output-to-string (out)
      (loop for i from 0 below count do
        (write-string (aref lines i) out)
        (when (or (< (1+ i) count) final-newline)
          (write-string sep out))))))

(defun file-unified-diff (path before-text after-text &key (context 3) (max-chars *file-diff-max-chars*))
  "Compute a compact, bounded unified diff between BEFORE-TEXT and AFTER-TEXT."
  (when (string= before-text after-text)
    (return-from file-unified-diff ""))
  (multiple-value-bind (old-lines) (file-split-lines before-text :allow-mixed t)
    (multiple-value-bind (new-lines) (file-split-lines after-text :allow-mixed t)
      (let* ((n (length old-lines))
             (m (length new-lines))
             (prefix 0)
             (suffix 0))
        (loop while (and (< prefix n) (< prefix m)
                         (string= (aref old-lines prefix) (aref new-lines prefix)))
              do (incf prefix))
        (loop while (and (< (+ prefix suffix) n) (< (+ prefix suffix) m)
                         (string= (aref old-lines (- n 1 suffix))
                                  (aref new-lines (- m 1 suffix))))
              do (incf suffix))
        (let* ((old-start (max 0 (- prefix context)))
               (old-end (min n (+ (- n suffix) context)))
               (new-start (max 0 (- prefix context)))
               (new-end (min m (+ (- m suffix) context)))
               (old-mid-end (- n suffix))
               (new-mid-end (- m suffix))
               (diff
                 (with-output-to-string (out)
                   (format out "--- a/~A~%+++ b/~A~%" path path)
                   (format out "@@ -~D,~D +~D,~D @@~%"
                           (1+ old-start) (- old-end old-start)
                           (1+ new-start) (- new-end new-start))
                   (loop for i from old-start below prefix do
                     (format out " ~A~%" (aref old-lines i)))
                   (loop for i from prefix below old-mid-end do
                     (format out "-~A~%" (aref old-lines i)))
                   (loop for i from prefix below new-mid-end do
                     (format out "+~A~%" (aref new-lines i)))
                   (loop for i from old-mid-end below old-end do
                     (format out " ~A~%" (aref old-lines i))))))
          (if (> (length diff) max-chars)
              (concatenate 'string (subseq diff 0 max-chars) (format nil "~%... (diff truncated)~%"))
              diff))))))

(defun file-ensure-parent-dirs (namestring)
  "Create any missing parent directories of a validated relative workspace path."
  (loop for pos = (position #\/ namestring) then (position #\/ namestring :start (1+ pos))
        while pos
        for dir = (subseq namestring 0 pos)
        do (handler-case (sb-posix:lstat dir)
             (sb-posix:syscall-error (c)
               (if (= (sb-posix:syscall-errno c) sb-posix:enoent)
                   (sb-posix:mkdir dir #o755)
                   (error c))))))

(defun file-atomic-write-bytes (namestring bytes &key (mode #o644))
  "Atomically replace or create NAMESTRING with BYTES using mkstemp + rename(2)."
  (when (> (length bytes) *file-edit-max-output-bytes*)
    (error "Output exceeds the size limit."))
  (file-ensure-parent-dirs namestring)
  (let ((template (concatenate 'string (file-edit-native-prefix namestring) ".file-write-XXXXXX"))
        (tmp nil))
    (multiple-value-bind (fd tmp-name) (sb-posix:mkstemp template)
      (setf tmp tmp-name)
      (unwind-protect
           (progn
             (sb-posix:close fd)
             (with-open-file (out (sb-ext:parse-native-namestring tmp)
                                  :direction :output :element-type '(unsigned-byte 8)
                                  :if-exists :overwrite :if-does-not-exist :error)
               (write-sequence bytes out))
             (sb-posix:chmod tmp mode)
             (note-agent-lisp-write namestring)
             (sb-posix:rename tmp namestring)
             (note-agent-lisp-write namestring)
             (setf tmp nil))
        (when tmp (ignore-errors (sb-posix:unlink tmp)))))))

(defun file-read-tool (path &key (start-line 1) end-line (numbered nil))
  "Read a bounded UTF-8 line range from PATH and return content + stable version token."
  (handler-case
      (progn
        (unless (and (integerp start-line) (>= start-line 1))
          (error "start_line must be a positive integer."))
        (when end-line
          (unless (and (integerp end-line) (>= end-line start-line))
            (error "end_line must be an integer >= start_line.")))
        (let ((namestring (if (stringp path) path (namestring path))))
          (multiple-value-bind (text bytes stat) (file-read-utf8-bytes namestring)
            (declare (ignore stat))
            (multiple-value-bind (lines eol final-newline) (file-split-lines text :allow-mixed t)
              (let* ((total (length lines))
                     (version (file-content-version bytes)))
                (when (zerop total)
                  (return-from file-read-tool
                    (jobj "path" namestring
                          "start_line" 0
                          "end_line" 0
                          "total_lines" 0
                          "line_endings" (string-downcase (symbol-name eol))
                          "final_newline" (if final-newline :true :false)
                          "version" version
                          "truncated" :false
                          "content" "")))
                (when (> start-line total)
                  (error "start_line ~D exceeds file length (~D lines)." start-line total))
                (let* ((requested-end (min total (or end-line (+ start-line *file-read-default-lines* -1))))
                       (capped-end (min requested-end (+ start-line *file-read-max-lines* -1)))
                       (out (make-string-output-stream))
                       (chars 0)
                       (actual-end (1- start-line))
                       (truncated nil))
                  (loop for lineno from start-line to capped-end
                        for raw = (aref lines (1- lineno))
                        for formatted = (if numbered (format nil "~D: ~A" lineno raw) raw)
                        for extra = (+ (length formatted) (if (> lineno start-line) 1 0))
                        do (when (and (> lineno start-line) (> (+ chars extra) *file-read-max-chars*))
                             (setf truncated t)
                             (return))
                           (when (> lineno start-line)
                             (write-char #\Newline out)
                             (incf chars))
                           (if (> (length formatted) *file-read-max-chars*)
                               (progn
                                 (write-string formatted out :end *file-read-max-chars*)
                                 (incf chars *file-read-max-chars*)
                                 (setf actual-end lineno
                                       truncated t)
                                 (return))
                               (progn
                                 (write-string formatted out)
                                 (incf chars (length formatted))
                                 (setf actual-end lineno))))
                  (when (and (not numbered) (not truncated) (= actual-end total) final-newline)
                    (write-char #\Newline out))
                  (when (< actual-end total)
                    (setf truncated t))
                  (jobj "path" namestring
                        "start_line" start-line
                        "end_line" actual-end
                        "total_lines" total
                        "line_endings" (string-downcase (symbol-name eol))
                        "final_newline" (if final-newline :true :false)
                        "version" version
                        "truncated" (if truncated :true :false)
                        "content" (get-output-stream-string out))))))))
    (error (c)
      (jobj "path" (if (stringp path) path (namestring path))
            "error" (princ-to-string c)))))

(defun file-write-tool (path content &key expected-version overwrite)
  "Create a new UTF-8 file or atomically replace an existing one."
  (handler-case
      (progn
        (unless (stringp content)
          (error "content must be a string."))
        (when (find #\Null content)
          (error "Refusing to write NUL bytes to a text file."))
        (let* ((namestring (if (stringp path) path (namestring path)))
               (new-bytes (sb-ext:string-to-octets content :external-format :utf-8))
               (new-version (file-content-version new-bytes))
               (mutex (file-edit-file-mutex (file-edit-canonical-name namestring))))
          (when (> (length new-bytes) *file-edit-max-output-bytes*)
            (error "Content exceeds the output size limit."))
          (sb-thread:with-mutex (mutex)
            (let ((existing (handler-case (sb-posix:lstat namestring)
                              (sb-posix:syscall-error (c)
                                (if (= (sb-posix:syscall-errno c) sb-posix:enoent)
                                    nil
                                    (error c))))))
              (if (null existing)
                  (progn
                    (when expected-version
                      (return-from file-write-tool
                        (jobj "path" namestring "applied" :false "conflict" :true
                              "error" "File does not exist; expected_version cannot match.")))
                    (file-atomic-write-bytes namestring new-bytes :mode #o644)
                    (multiple-value-bind (lines) (file-split-lines content :allow-mixed t)
                      (jobj "path" namestring
                            "created" :true
                            "applied" :true
                            "bytes" (length new-bytes)
                            "total_lines" (length lines)
                            "version" new-version)))
                  (progn
                    (unless (sb-posix:s-isreg (sb-posix:stat-mode existing))
                      (error "Refusing to overwrite a non-regular file."))
                    (when (> (sb-posix:stat-nlink existing) 1)
                      (error "Refusing to overwrite a file with multiple hard links."))
                    (multiple-value-bind (old-text old-bytes old-stat)
                        (file-read-utf8-bytes namestring)
                      (let ((old-version (file-content-version old-bytes))
                            (mode (logand (sb-posix:stat-mode old-stat) #o777)))
                        (cond
                          (expected-version
                           (unless (string= expected-version old-version)
                             (return-from file-write-tool
                               (jobj "path" namestring "applied" :false "conflict" :true
                                     "current_version" old-version
                                     "error" "File version changed on disk; re-read before writing."))))
                          ((not overwrite)
                           (error "File already exists; pass expected_version (from read) or overwrite=true to replace it.")))
                        (file-atomic-write-bytes namestring new-bytes :mode mode)
                        (multiple-value-bind (lines) (file-split-lines content :allow-mixed t)
                          (jobj "path" namestring
                                "created" :false
                                "applied" :true
                                "bytes" (length new-bytes)
                                "total_lines" (length lines)
                                "version" new-version
                                "diff" (file-unified-diff namestring old-text content)))))))))))
    (error (c)
      (jobj "path" (if (stringp path) path (namestring path))
            "applied" :false
            "error" (princ-to-string c)))))

(defun file-text-line-at (text index)
  (1+ (count #\Newline text :end index)))

(defun file-replace-text-tool (path old-text new-text &key expected-version replace-all)
  "Replace exact literal OLD-TEXT with NEW-TEXT in PATH (supports multi-line edits).
Requires a unique occurrence unless REPLACE-ALL is true."
  (handler-case
      (progn
        (unless (and (stringp old-text) (plusp (length old-text)))
          (error "old_text must be a nonempty string."))
        (unless (stringp new-text)
          (error "new_text must be a string."))
        (when (or (find #\Null old-text) (find #\Null new-text))
          (error "old_text and new_text must not contain NUL bytes."))
        (let* ((namestring (if (stringp path) path (namestring path)))
               (mutex (file-edit-file-mutex (file-edit-canonical-name namestring))))
          (sb-thread:with-mutex (mutex)
            (multiple-value-bind (text bytes stat) (file-read-utf8-bytes namestring)
              (when (> (sb-posix:stat-nlink stat) 1)
                (error "Refusing to edit a file with multiple hard links."))
              (let ((current-version (file-content-version bytes))
                    (mode (logand (sb-posix:stat-mode stat) #o777)))
                (when (and expected-version (not (string= expected-version current-version)))
                  (return-from file-replace-text-tool
                    (jobj "path" namestring "applied" :false "conflict" :true
                          "current_version" current-version
                          "error" "File version changed on disk; re-read before editing.")))
                (let ((positions '())
                      (step (length old-text)))
                  (loop for pos = (search old-text text :start2 0)
                          then (search old-text text :start2 (+ pos step))
                        while pos
                        do (push pos positions))
                  (setf positions (nreverse positions))
                  (let ((count (length positions)))
                    (when (zerop count)
                      (return-from file-replace-text-tool
                        (jobj "path" namestring "applied" :false "matches" 0
                              "current_version" current-version
                              "error" "old_text was not found in the file.")))
                    (when (and (> count 1) (not replace-all))
                      (return-from file-replace-text-tool
                        (jobj "path" namestring "applied" :false "conflict" :true
                              "matches" count
                              "match_lines" (coerce (mapcar (lambda (p) (file-text-line-at text p))
                                                            positions)
                                                    'vector)
                              "current_version" current-version
                              "error" (format nil "old_text matched ~D times; provide more surrounding context or pass replace_all=true."
                                              count))))
                    (let* ((updated
                             (with-output-to-string (out)
                               (let ((cursor 0))
                                 (dolist (pos positions)
                                   (write-string text out :start cursor :end pos)
                                   (write-string new-text out)
                                   (setf cursor (+ pos step)))
                                 (write-string text out :start cursor))))
                           (new-bytes (sb-ext:string-to-octets updated :external-format :utf-8))
                           (new-version (file-content-version new-bytes)))
                      (file-atomic-write-bytes namestring new-bytes :mode mode)
                      (multiple-value-bind (lines) (file-split-lines updated :allow-mixed t)
                        (jobj "path" namestring
                              "applied" :true
                              "matches" count
                              "total_lines" (length lines)
                              "version" new-version
                              "diff" (file-unified-diff namestring text updated)))))))))))
    (error (c)
      (jobj "path" (if (stringp path) path (namestring path))
            "applied" :false
            "error" (princ-to-string c)))))

(defun file-replacement-lines-list (replacement)
  "Normalize REPLACEMENT (string or vector of strings) into a list of line strings."
  (cond
    ((stringp replacement)
     (when (find #\Null replacement)
       (error "Replacement must not contain NUL bytes."))
     (if (zerop (length replacement))
         '()
         (multiple-value-bind (lines) (file-split-lines replacement :allow-mixed t)
           (coerce lines 'list))))
    ((and (vectorp replacement) (not (stringp replacement)))
     (loop for item across replacement
           do (unless (stringp item)
                (error "Each element of lines must be a string."))
              (when (find-if (lambda (ch) (member ch '(#\Null #\Newline #\Return))) item)
                (error "Each line element must not contain NUL or line breaks."))
           collect item))
    (t (error "Expected string content or an array of line strings."))))

(defun file-replace-lines-tool (path start-line end-line replacement &key expected-version)
  "Replace 1-based inclusive line range [START-LINE, END-LINE] in PATH.
Pass END-LINE = (1- START-LINE) to insert before START-LINE; pass empty content/lines to delete."
  (handler-case
      (progn
        (unless (and (integerp start-line) (>= start-line 1))
          (error "start_line must be a positive integer."))
        (unless (and (integerp end-line) (>= end-line (1- start-line)))
          (error "end_line must be an integer >= start_line - 1."))
        (let* ((new-lines (file-replacement-lines-list replacement))
               (namestring (if (stringp path) path (namestring path)))
               (mutex (file-edit-file-mutex (file-edit-canonical-name namestring))))
          (sb-thread:with-mutex (mutex)
            (multiple-value-bind (text bytes stat) (file-read-utf8-bytes namestring)
              (when (> (sb-posix:stat-nlink stat) 1)
                (error "Refusing to edit a file with multiple hard links."))
              (let ((current-version (file-content-version bytes))
                    (mode (logand (sb-posix:stat-mode stat) #o777)))
                (when (and expected-version (not (string= expected-version current-version)))
                  (return-from file-replace-lines-tool
                    (jobj "path" namestring "applied" :false "conflict" :true
                          "current_version" current-version
                          "error" "File version changed on disk; re-read before editing.")))
                (multiple-value-bind (lines eol final-newline)
                    (file-split-lines text :allow-mixed nil)
                  (let ((total (length lines)))
                    (when (> start-line (1+ total))
                      (error "start_line ~D is past end of file (~D lines)." start-line total))
                    (when (> end-line total)
                      (error "end_line ~D exceeds file length (~D lines)." end-line total))
                    (let* ((before-list (loop for i from 0 below (1- start-line) collect (aref lines i)))
                           (after-list (loop for i from end-line below total collect (aref lines i)))
                           (combined (coerce (append before-list new-lines after-list) 'vector))
                           (out-eol (if (eq eol :crlf) :crlf :lf))
                           (out-final (if (zerop (length combined))
                                          nil
                                          (if (zerop total) t final-newline)))
                           (updated (file-join-lines combined out-eol out-final))
                           (new-bytes (sb-ext:string-to-octets updated :external-format :utf-8))
                           (new-version (file-content-version new-bytes)))
                      (file-atomic-write-bytes namestring new-bytes :mode mode)
                      (jobj "path" namestring
                            "applied" :true
                            "start_line" start-line
                            "end_line" end-line
                            "total_lines" (length combined)
                            "version" new-version
                            "diff" (file-unified-diff namestring text updated))))))))))
    (error (c)
      (jobj "path" (if (stringp path) path (namestring path))
            "applied" :false
            "error" (princ-to-string c)))))

(defun file-delete-tool (path &key expected-version)
  "Delete a regular file inside the workspace."
  (handler-case
      (let* ((namestring (if (stringp path) path (namestring path)))
             (mutex (file-edit-file-mutex (file-edit-canonical-name namestring))))
        (sb-thread:with-mutex (mutex)
          (let ((st (sb-posix:lstat namestring)))
            (unless (sb-posix:s-isreg (sb-posix:stat-mode st))
              (error "Refusing to delete a non-regular file or directory."))
            (when expected-version
              (multiple-value-bind (text bytes) (file-read-utf8-bytes namestring)
                (declare (ignore text))
                (let ((current-version (file-content-version bytes)))
                  (unless (string= expected-version current-version)
                    (return-from file-delete-tool
                      (jobj "path" namestring "deleted" :false "conflict" :true
                            "current_version" current-version
                            "error" "File version changed on disk; re-read before deleting."))))))
            (note-agent-lisp-write namestring)
            (sb-posix:unlink namestring)
            (note-agent-lisp-write namestring)
            (jobj "path" namestring "deleted" :true))))
    (error (c)
      (jobj "path" (if (stringp path) path (namestring path))
            "deleted" :false
            "error" (princ-to-string c)))))

(defun lisp-balance-problem (text)
  "Describe the first unbalanced parenthesis or unterminated string in Lisp source TEXT, or NIL.
Skips strings, |symbols|, ; and #| |# comments, and #\\ character literals."
  (let ((stack '()) (swallowed nil) (line 1) (col 1) (i 0) (n (length text)))
    (labels ((peek (k) (and (< (+ i k) n) (char text (+ i k))))
             (step1 ()
               (if (char= (char text i) #\Newline) (setf line (1+ line) col 1) (incf col))
               (incf i))
             (skip-delimited (close what)
               (let ((start-line line) (start-col col))
                 (step1)
                 (loop while (and (< i n) (char/= (char text i) close))
                       do (when (char= (char text i) #\\) (step1))
                          (when (< i n) (step1)))
                 (if (< i n)
                     (step1)
                     (return-from lisp-balance-problem
                       (format nil "Unterminated ~A starting at line ~D, column ~D." what start-line start-col))))))
      (loop while (< i n) do
        (let ((ch (char text i)))
          (cond
            ((char= ch #\;)
             (loop while (and (< i n) (char/= (char text i) #\Newline)) do (step1)))
            ((and (char= ch #\#) (eql (peek 1) #\|))
             (step1) (step1)
             (let ((depth 1))
               (loop while (and (< i n) (plusp depth))
                     do (cond ((and (char= (char text i) #\|) (eql (peek 1) #\#)) (decf depth) (step1) (step1))
                              ((and (char= (char text i) #\#) (eql (peek 1) #\|)) (incf depth) (step1) (step1))
                              (t (step1))))))
            ((and (char= ch #\#) (eql (peek 1) #\\))
             (step1) (step1)
             (when (< i n) (step1))
             (loop while (and (< i n) (alphanumericp (char text i))) do (step1)))
            ((char= ch #\") (skip-delimited #\" "string"))
            ((char= ch #\|) (skip-delimited #\| "|symbol|"))
            ((char= ch #\\) (step1) (when (< i n) (step1)))
            ((char= ch #\()
             ;; Top-level forms start in column 1, so one opening there while another is open was swallowed.
             (when (and stack (= col 1) (null swallowed)) (setf swallowed line))
             (push (cons line col) stack)
             (step1))
            ((char= ch #\))
             (unless stack
               (return-from lisp-balance-problem
                 (format nil "Unmatched ) at line ~D, column ~D." line col)))
             (pop stack)
             (unless stack (setf swallowed nil))
             (step1))
            (t (step1))))))
    (when stack
      (destructuring-bind (open-line . open-col) (car (last stack))
        (format nil "Unclosed ( opened at line ~D, column ~D~@[; the form at line ~D, column 1 is still inside it, so it probably lacks a ) just before that line~]."
                open-line open-col swallowed)))))
