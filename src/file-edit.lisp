(in-package #:cl-user)

;; POSIX primitives are used for exact native paths, mkstemp and rename(2).
(eval-when (:compile-toplevel :load-toplevel :execute)
  (require :sb-posix))

(defparameter *file-edit-preview-lines* 50)
(defparameter *file-edit-preview-chars* 400)
(defparameter *file-edit-max-line-bytes* 8388608)
(defparameter *file-edit-max-input-bytes* 67108864)
(defparameter *file-edit-max-output-bytes* 134217728)
(defparameter +file-edit-lf+ #(10))
(defparameter +file-edit-crlf+ #(13 10))
(defparameter *file-edit-preview* nil
  "Latest successful preview in the current tool loop; nil when no preview is usable.")

(defvar *file-edit-mutexes* (make-hash-table :test #'equal))
(defvar *file-edit-mutex-table-lock* (sb-thread:make-mutex :name "file edit mutex table"))

(defstruct (file-edit-preview (:constructor make-file-edit-preview))
  namestring pattern replacement matches changed changes exact source truncated)

(defstruct (file-edit-log (:constructor make-file-edit-log (limit)))
  limit
  (changes '())
  (exact '())
  (truncated nil))

(define-condition file-edit-conflict (error)
  ((message :initarg :message :reader file-edit-conflict-message)
   (expected :initarg :expected :reader file-edit-conflict-expected)
   (current :initarg :current :reader file-edit-conflict-current)
   (truncated :initarg :truncated :reader file-edit-conflict-truncated))
  (:report (lambda (condition stream)
             (write-string (file-edit-conflict-message condition) stream))))

(defun file-edit-same-bytes-p (first second)
  "Compare vectors by their fill-pointer lengths and elements."
  (and (= (length first) (length second))
       (loop for index from 0 below (length first)
             always (= (aref first index) (aref second index)))))

(defun file-edit-same-source-p (namestring bytes)
  "True when the file currently contains exactly BYTES."
  (with-open-file (in (sb-ext:parse-native-namestring namestring)
                      :direction :input :element-type '(unsigned-byte 8))
    (let ((position 0) (size (length bytes))
          (buffer (make-array 65536 :element-type '(unsigned-byte 8))))
      (loop
        (let ((count (read-sequence buffer in)))
          (cond ((zerop count) (return (= position size)))
                ((> (+ position count) size) (return nil)))
          (unless (loop for index from 0 below count
                        always (= (aref buffer index) (aref bytes (+ position index))))
            (return nil))
          (incf position count))))))

(defun file-edit-same-stat (first second)
  (and (= (sb-posix:stat-dev first) (sb-posix:stat-dev second))
       (= (sb-posix:stat-ino first) (sb-posix:stat-ino second))
       (= (sb-posix:stat-mode first) (sb-posix:stat-mode second))
       (= (sb-posix:stat-nlink first) (sb-posix:stat-nlink second))
       (= (sb-posix:stat-size first) (sb-posix:stat-size second))
       (= (sb-posix:stat-mtime first) (sb-posix:stat-mtime second))
       (= (sb-posix:stat-ctime first) (sb-posix:stat-ctime second))))

(defun file-edit-error (path control &rest arguments)
  (jobj "path" path "error" (apply #'format nil control arguments)
        "applied" :false "matches" 0 "changed_lines" 0
        "changes" #() "truncated" :false))

(defun file-edit-decode-line (bytes)
  "Decode one UTF-8 line strictly; NUL marks a binary file."
  (let ((text (handler-case (sb-ext:octets-to-string bytes :external-format :utf-8)
                (error (condition) (error "File is not valid UTF-8: ~A" condition)))))
    (when (find #\Null text)
      (error "Refusing to edit a binary file."))
    ;; A decoder may substitute a replacement character instead of failing.
    (unless (equalp bytes (sb-ext:string-to-octets text :external-format :utf-8))
      (error "File is not valid UTF-8."))
    text))

(defun file-edit-substitute-line (matcher line replacement &optional (remaining *file-edit-max-output-bytes*))
  "Return (values new-line match-count). Zero-width matches still advance."
  (let ((position 0) (count 0) (size (length line)) (out (make-string-output-stream)))
    (loop do
      (multiple-value-bind (start end) (funcall matcher line position)
        (cond ((or (null start) (null end))
               (write-string line out :start position)
               (return))
              ((or (< start position) (> end (length line)) (< end start))
               (error "Pattern matcher returned an invalid range."))
              (t
               (incf size (- (length replacement) (- end start)))
               (when (> size remaining) (error "Expanded edit exceeds the output size limit."))
               (when (> start position)
                 (write-string line out :start position :end start))
               (write-string replacement out)
               (incf count)
               (if (> end start)
                   (progn (setf position end) (when (= end (length line)) (return)))
                   ;; Emit one original character so ^, $ and empty matches cannot stall.
                   (let ((next (max start position)))
                     (if (< next (length line))
                         (progn (write-char (char line next) out)
                                (setf position (1+ next)))
                         (return))))))))
    (values (get-output-stream-string out) count)))

(defun file-edit-truncated (text)
  "Return the preview text and whether anything was cut."
  (if (<= (length text) *file-edit-preview-chars*)
      (values text nil)
      (values (concatenate 'string (subseq text 0 *file-edit-preview-chars*) "...") t)))

(defun file-edit-change (line before after count)
  (multiple-value-bind (short-before before-cut) (file-edit-truncated before)
    (multiple-value-bind (short-after after-cut) (file-edit-truncated after)
      (jobj "line" line "before" short-before "after" short-after
            "matches" count
            "truncated" (if (or before-cut after-cut) :true :false)))))

(defun file-edit-log-add (log line before after count)
  (push (list line before after count) (file-edit-log-exact log))
  (if (< (length (file-edit-log-changes log)) (file-edit-log-limit log))
      (let ((change (file-edit-change line before after count)))
        (push change (file-edit-log-changes log))
        (when (eq :true (gethash "truncated" change))
          (setf (file-edit-log-truncated log) t)))
      (setf (file-edit-log-truncated log) t)))

(defun file-edit-log-vector (log)
  (coerce (reverse (file-edit-log-changes log)) 'vector))

(defun file-edit-log-exact-changes (log)
  (reverse (file-edit-log-exact log)))

(defun file-edit-scan (namestring matcher replacement output log)
  "Stream one native file line by line. OUTPUT, when non-nil, receives exact bytes.
Return (values matches changed-lines eol final-newline output-bytes source-bytes)."
  (let ((line (make-array 256 :element-type '(unsigned-byte 8) :adjustable t :fill-pointer 0))
        (eol nil) (final-newline nil) (lineno 0) (matches 0)
        (changed 0) (written 0) (input-bytes 0)
        (source (make-array 256 :element-type '(unsigned-byte 8)
                                :adjustable t :fill-pointer 0)))
    (labels ((note-ending (style)
               (when (and eol (not (eq eol style)))
                 (error "Mixed line endings in file."))
               (setf eol style))
             (emit (bytes)
               (incf written (length bytes))
               (when (> written *file-edit-max-output-bytes*)
                 (error "Expanded edit exceeds the output size limit."))
               (when output (write-sequence bytes output)))
             (flush (ending)
               (incf lineno)
               (let* ((text (file-edit-decode-line line)))
                 (multiple-value-bind (new count)
                     (file-edit-substitute-line matcher text replacement (- *file-edit-max-output-bytes* written))
                   (when (plusp count)
                     (incf matches count)
                     (incf changed)
                     (file-edit-log-add log lineno text new count))
                   (emit (sb-ext:string-to-octets new :external-format :utf-8))
                   (when ending
                     (emit (if (eq ending :crlf) +file-edit-crlf+ +file-edit-lf+)))))
               (setf (fill-pointer line) 0
                     final-newline (not (null ending)))))
      (with-open-file (in (sb-ext:parse-native-namestring namestring)
                          :direction :input :element-type '(unsigned-byte 8))
        (loop for byte = (read-byte in nil nil) while byte do
          (incf input-bytes)
          (when (> input-bytes *file-edit-max-input-bytes*)
            (error "File exceeds the input size limit."))
          (vector-push-extend byte source)
          (cond ((= byte 10)
                 (note-ending :lf)
                 (flush :lf))
                ((= byte 13)
                 (let ((next (read-byte in nil nil)))
                   (unless (and next (= next 10))
                     (error "Unsupported bare carriage return in file."))
                   (incf input-bytes)
                   (when (> input-bytes *file-edit-max-input-bytes*)
                     (error "File exceeds the input size limit."))
                   (vector-push-extend next source)
                   (note-ending :crlf)
                   (flush :crlf)))
                (t
                 (when (>= (fill-pointer line) *file-edit-max-line-bytes*)
                   (error "Line exceeds the size limit."))
                 (vector-push-extend byte line)))))
      ;; A final line without a newline still needs its bytes written.
      (when (plusp (fill-pointer line)) (flush nil))
      (values matches changed (or eol :none) final-newline written source))))

(defun file-edit-native-prefix (namestring)
  "Directory prefix of a native namestring, preserving special filenames."
  (let ((slash (position #\/ namestring :from-end t)))
    (if slash (subseq namestring 0 (1+ slash)) "")))

(defun file-edit-canonical-name (namestring)
  "Stable pathname for serialization; our own rename does not change it."
  (let ((parsed (sb-ext:parse-native-namestring namestring)))
    (handler-case
        (sb-ext:native-namestring (truename parsed))
      (error ()
        (sb-ext:native-namestring parsed)))))

(defun file-edit-file-mutex (key)
  (sb-thread:with-mutex (*file-edit-mutex-table-lock*)
    (or (gethash key *file-edit-mutexes*)
        (setf (gethash key *file-edit-mutexes*)
              (sb-thread:make-mutex :name (format nil "file edit ~A" key))))))

(defparameter *file-edit-conflict-context-lines* 3)

(defun file-edit-same-changes-p (expected current)
  (and (= (length expected) (length current))
       (loop for first in expected
             for second in current
             always (equal (cdr first) (cdr second)))))

(defun file-edit-selected-lines (bytes wanted)
  "Decode only the 1-based line numbers present in WANTED."
  (let ((result (make-hash-table :test #'eql))
        (start 0) (lineno 0) (size (length bytes)))
    (labels ((take-line (end)
               (incf lineno)
               (when (gethash lineno wanted)
                 (setf (gethash lineno result)
                       (file-edit-decode-line (subseq bytes start end))))))
      (loop for index from 0 below size do
        (when (= (aref bytes index) 10)
          (let ((end (if (and (> index start)
                              (= (aref bytes (1- index)) 13))
                         (1- index) index)))
            (take-line end)
            (setf start (1+ index)))))
      (when (< start size) (take-line size)))
    result))

(defun file-edit-anchor-ok-p (expected current expected-line current-line)
  "A shifted target needs at least one preserved line on each existing side."
  (or (= expected-line current-line)
      (let ((needs-before nil) (found-before nil)
            (needs-after nil) (found-after nil))
        (loop for offset from 1 to 2 do
          (let ((line (- expected-line offset)))
            (when (> line 0)
              (multiple-value-bind (text present) (gethash line expected)
                (when present
                  (setf needs-before t)
                  (loop for candidate from (max 1 (- current-line 2))
                          below current-line
                        do (multiple-value-bind (other other-present)
                               (gethash candidate current)
                             (when (and other-present (string= text other))
                               (setf found-before t))))))))
          (let ((line (+ expected-line offset)))
            (multiple-value-bind (text present) (gethash line expected)
              (when present
                (setf needs-after t)
                (loop for candidate from (1+ current-line)
                        to (+ current-line 2)
                      do (multiple-value-bind (other other-present)
                             (gethash candidate current)
                           (when (and other-present (string= text other))
                             (setf found-after t))))))))
        (and (or (not needs-before) found-before)
             (or (not needs-after) found-after)))))

(defun file-edit-context-p (preview-source current-source expected current)
  (let ((wanted (make-hash-table :test #'eql)))
    (dolist (record expected)
      (loop for line from (max 1 (- (first record) 2)) to (+ (first record) 2)
            do (setf (gethash line wanted) t)))
    (dolist (record current)
      (loop for line from (max 1 (- (first record) 2)) to (+ (first record) 2)
            do (setf (gethash line wanted) t)))
    (let ((expected-lines (file-edit-selected-lines preview-source wanted))
          (current-lines (file-edit-selected-lines current-source wanted)))
      (loop for expected-record in expected
            for current-record in current
            always (file-edit-anchor-ok-p expected-lines current-lines
                                          (first expected-record)
                                          (first current-record))))))

(defun file-edit-rebase-p (preview current-source current-exact)
  (let ((expected (file-edit-preview-exact preview)))
    (and (file-edit-same-changes-p expected current-exact)
         (or (file-edit-same-bytes-p current-source (file-edit-preview-source preview))
             (file-edit-context-p (file-edit-preview-source preview)
                                  current-source expected current-exact)))))

(defun file-edit-current-passage (namestring target)
  "Return (values bounded actual lines around 1-based TARGET, truncated-p)."
  (handler-case
      (with-open-file (in (sb-ext:parse-native-namestring namestring)
                          :direction :input :element-type '(unsigned-byte 8))
        (let* ((line (make-array 256 :element-type '(unsigned-byte 8)
                                     :adjustable t :fill-pointer 0))
               (from (max 1 (- target *file-edit-conflict-context-lines*)))
               (to (+ target *file-edit-conflict-context-lines*))
               (lineno 0) (result '()) (truncated (> from 1)))
          (labels ((flush ()
                     (incf lineno)
                     (when (and (>= lineno from) (<= lineno to))
                       (let ((text (file-edit-decode-line line)))
                         (push (file-edit-change lineno text text 0) result)))
                     (setf (fill-pointer line) 0)))
            (loop for byte = (read-byte in nil nil) while byte do
              (cond ((= byte 10) (flush))
                    ((= byte 13)
                     (let ((next (read-byte in nil nil)))
                       (unless (and next (= next 10))
                         (error "Unsupported bare carriage return in file."))
                       (flush)))
                    (t
                     (when (>= (fill-pointer line) *file-edit-max-line-bytes*)
                       (error "Line exceeds the size limit."))
                     (vector-push-extend byte line)))
              (when (> lineno to)
                (setf truncated t)
                (return)))
            (when (plusp (fill-pointer line))
              (flush)
              (when (> lineno to) (setf truncated t))))
          (values (coerce (nreverse result) 'vector) truncated)))
    (error () (values #() nil))))

(defun file-edit-preview-context-line (preview)
  (let ((exact (file-edit-preview-exact preview)))
    (if exact (or (first (first exact)) 1) 1)))

(defun file-edit-conflict-result (path condition)
  (jobj "path" path
        "error" (file-edit-conflict-message condition)
        "applied" :false "matches" 0 "changed_lines" 0
        "changes" #() "conflict" :true
        "truncated" (if (file-edit-conflict-truncated condition) :true :false)
        "expected" (file-edit-conflict-expected condition)
        "current" (file-edit-conflict-current condition)))

(defun file-edit-result (namestring log matches changed eol final &key applied rebased)
  (apply #'jobj
         (append (list "path" namestring
                       "applied" (if applied :true :false)
                       "matches" matches
                       "changed_lines" changed
                       "line_endings" (string-downcase (symbol-name eol))
                       "final_newline" (if final :true :false)
                       "changes" (file-edit-log-vector log)
                       "truncated" (if (file-edit-log-truncated log) :true :false))
                 (when applied
                   (list "rebased" (if rebased :true :false))))))

(defun file-edit-preview-operation-p (preview namestring pattern replacement)
  (and preview
       (equal (file-edit-preview-namestring preview) namestring)
       (equal (file-edit-preview-pattern preview) pattern)
       (equal (file-edit-preview-replacement preview) replacement)))

(defun file-edit-signal-conflict (namestring preview log control &rest arguments)
  (let ((expected (file-edit-preview-changes preview))
        (current (file-edit-log-vector log))
        (truncated (or (file-edit-preview-truncated preview)
                       (file-edit-log-truncated log))))
    (when (zerop (length current))
      (multiple-value-bind (passage passage-truncated)
          (file-edit-current-passage namestring (file-edit-preview-context-line preview))
        (setf current passage
              truncated (or truncated passage-truncated))))
    (error 'file-edit-conflict
           :message (apply #'format nil control arguments)
           :expected expected
           :current current
           :truncated truncated)))

(defun file-edit-preview-file (namestring matcher replacement log)
  "Scan without writing, then prove the file did not change during the read."
  (let ((before (sb-posix:lstat namestring)))
    ;; A rename would replace a symlink itself and a FIFO/device would block or fail.
    (unless (sb-posix:s-isreg (sb-posix:stat-mode before))
      (error "Refusing to edit a non-regular file."))
    (when (> (sb-posix:stat-nlink before) 1)
      (error "Refusing to edit a file with multiple hard links."))
    (multiple-value-bind (matches changed eol final written source)
        (file-edit-scan namestring matcher replacement nil log)
      (declare (ignore written))
      (let ((after (sb-posix:lstat namestring)))
        (unless (and (file-edit-same-stat before after)
                     (file-edit-same-source-p namestring source))
          (error "File changed while it was being previewed; no preview was recorded.")))
      (values matches changed eol final source))))

(defun file-edit-apply-locked (namestring preview matcher replacement log)
  (let ((before (sb-posix:lstat namestring)))
    (unless (sb-posix:s-isreg (sb-posix:stat-mode before))
      (error "Refusing to edit a non-regular file."))
    (when (> (sb-posix:stat-nlink before) 1)
      (error "Refusing to edit a file with multiple hard links."))
    (let ((mode (logand (sb-posix:stat-mode before) #o777))
          (template (concatenate 'string (file-edit-native-prefix namestring)
                                 ".file-edit-XXXXXX"))
          (tmp nil))
      (multiple-value-bind (fd tmp-name) (sb-posix:mkstemp template)
        (setf tmp tmp-name)
        (unwind-protect
             (progn
               (sb-posix:close fd)
               (let ((matches 0) (changed 0) (eol :none) (final nil) (written 0)
                     (source nil))
                 (with-open-file (out (sb-ext:parse-native-namestring tmp)
                                      :direction :output :element-type '(unsigned-byte 8)
                                      :if-exists :overwrite :if-does-not-exist :error)
                   (setf (values matches changed eol final written source)
                         (file-edit-scan namestring matcher replacement out log)))
                 (let ((after (sb-posix:lstat namestring)))
                   ;; Exact source bytes also catch a same-size write inside one timestamp second.
                   (unless (and (file-edit-same-stat before after)
                                (file-edit-same-source-p namestring source))
                     (file-edit-signal-conflict
                      namestring preview log
                      "File changed while it was being read; no edit was applied.")))
                 (unless (and (= matches (file-edit-preview-matches preview))
                              (= changed (file-edit-preview-changed preview))
                              (file-edit-rebase-p preview source
                                                  (file-edit-log-exact-changes log)))
                   (file-edit-signal-conflict
                    namestring preview log
                    "Previewed targets changed on disk; no edit was applied."))
                 (let ((rebased (not (file-edit-same-bytes-p source
                                                             (file-edit-preview-source preview)))))
                   (if (zerop matches)
                       (progn (sb-posix:unlink tmp) (setf tmp nil))
                       (progn
                         (sb-posix:chmod tmp mode)
                         (note-agent-lisp-write namestring)
                         ;; Native rename(2) is atomic and does no pathname merging.
                         (sb-posix:rename tmp namestring)
                         (note-agent-lisp-write namestring)
                         (setf tmp nil)))
                   (values matches changed eol final rebased))))
          ;; Only a path returned by mkstemp is ever removed here.
          (when tmp (ignore-errors (sb-posix:unlink tmp))))))))

(defun file-edit-apply (namestring preview matcher replacement log)
  "Serialize one target, then replace it atomically via a restrictive sibling temporary."
  (let ((mutex (file-edit-file-mutex (file-edit-canonical-name namestring))))
    (sb-thread:with-mutex (mutex)
      (file-edit-apply-locked namestring preview matcher replacement log))))

(defun file-edit-tool (path pattern replacement &optional (apply-p nil))
  "Globally replace regex PATTERN with literal REPLACEMENT, one line at a time.
With APPLY-P false (the default) only a bounded preview is returned."
  (handler-case
      (progn
        ;; A failed preview attempt must not leave an older preview applicable.
        (unless apply-p (setf *file-edit-preview* nil))
        (unless (and (stringp pattern) (plusp (length pattern)))
          (error "Pattern must be a nonempty string."))
        (unless (stringp replacement)
          (error "Replacement must be a string."))
        (when (find-if (lambda (ch) (member ch '(#\Null #\Newline #\Return))) replacement)
          (error "Replacement must not contain NUL or line breaks."))
        (let* ((matcher (compile-file-pattern pattern))
               (namestring (if (stringp path) path (namestring path)))
               (log (make-file-edit-log *file-edit-preview-lines*)))
          (if apply-p
              (let ((preview *file-edit-preview*))
                (unless (file-edit-preview-operation-p preview namestring pattern replacement)
                  (error "Apply requires the most recent preview of the same path, pattern and replacement."))
                (multiple-value-bind (matches changed eol final rebased)
                    (file-edit-apply namestring preview matcher replacement log)
                  (setf *file-edit-preview* nil)
                  (file-edit-result namestring log matches changed eol final
                                    :applied t :rebased rebased)))
              (progn
                (multiple-value-bind (matches changed eol final source)
                    (file-edit-preview-file namestring matcher replacement log)
                  (setf *file-edit-preview*
                        (make-file-edit-preview
                         :namestring namestring :pattern pattern :replacement replacement
                         :matches matches :changed changed
                         :changes (file-edit-log-vector log)
                         :exact (file-edit-log-exact-changes log)
                         :source source
                         :truncated (file-edit-log-truncated log)))
                  (file-edit-result namestring log matches changed eol final))))))
    (file-edit-conflict (condition)
      (setf *file-edit-preview* nil)
      (file-edit-conflict-result (if (stringp path) path (namestring path)) condition))
    (error (condition)
      (file-edit-error (if (stringp path) path (namestring path)) "~A" condition))))
