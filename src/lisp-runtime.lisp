(in-package #:cl-user)

(eval-when (:compile-toplevel :load-toplevel :execute)
  (require :sb-posix)
  (require :sb-introspect))

;;; Live SBCL Image Bridge & Self-Mutation Engine ([[lisp]]).
;;; Lets the agent inspect, evaluate, compile-check in an isolated SBCL child,
;;; activate permanent live source changes without restarting SBCL, and roll back.

(defparameter +lisp-tool-prefix+ "[[lisp]]")
(defparameter *lisp-eval-default-timeout* 10)
(defparameter *lisp-eval-max-timeout* 60)
(defparameter *lisp-child-default-timeout* 30)
(defparameter *lisp-child-max-timeout* 120)
(defparameter *lisp-eval-max-output-chars* 16384)
(defparameter *lisp-revisions-dir* ".infinity/revisions")

(defvar *lisp-image-lock* (sb-thread:make-mutex :name "lisp image activation"))
(defvar *initial-source-snapshot* nil)
(defvar *infinity-boot-revision* nil)
(defvar *lisp-stage-seq* 0)

(defun lisp-extension-relpath-p (path)
  (and (stringp path)
       (>= (length path) 15)
       (string= "src/extensions/" path :end2 15)))

(defparameter +lisp-tool-help+
  "To connect to, retrospect on, and grow your live SBCL Lisp image, send only [[lisp]] followed by one JSON object and stop. Ops: status (inspect PID, active revision, registered commands, extensions, saved revisions), history (live retrospection over past and current-turn tool calls, inputs, results, errors, timings, diffs, and revisions; optional limit default 15 max 100, call_id for full single-call detail, turn_id, command, status=ok|error|running|interrupted, include_details boolean, include_revisions boolean; also callable in Lisp as (session-command-history)), ecosystem (optional query, kind, limit, include_source; browse/search all functions, macros, structs, and custom tools you have built, with creation times and reuse counts), inspect (symbol + optional package, or apropos substring, or command name), eval (code string, optional package default CL-USER, timeout 1-60s; evaluates forms live in the running SBCL image and returns values/stdout/stderr/warnings/backtrace; automatically tracks new definitions and reuse of existing functions), check (optional paths array under src/, optional test_code, timeout; compiles and smoke-tests in an isolated fresh SBCL child without mutating the live image), activate (optional paths array under src/ or src/extensions/, optional summary, test_code, timeout; validates in a fresh SBCL child, snapshots a numbered revision with diffs, compiles and loads changes live into the running SBCL image without restarting, and updates the UI), rollback (optional revision ID like r1, default parent; restores files and live image safely). Persist reusable functions, macros, helpers, and tools under src/extensions/<topic>.lisp and call activate. ")

;;; --- Revision storage and baseline snapshot ---

(defun lisp-list-dir-files (dir)
  (let ((files '()))
    (let ((dp (ignore-errors (sb-posix:opendir dir))))
      (when dp
        (unwind-protect
             (loop for entry = (sb-posix:readdir dp)
                   until (sb-alien:null-alien entry)
                   for name = (sb-posix:dirent-name entry)
                   when (and (> (length name) 5)
                             (char/= #\. (char name 0))
                             (string= ".lisp" name :start2 (- (length name) 5)))
                     do (let* ((rel (concatenate 'string dir "/" name))
                               (st (ignore-errors (sb-posix:lstat rel))))
                          (when (and st (sb-posix:s-isreg (sb-posix:stat-mode st)))
                            (push rel files))))
          (sb-posix:closedir dp))))
    (sort files #'string<)))

(defun lisp-tracked-source-files ()
  "Return sorted workspace-relative paths of all tracked Lisp files under src/ and src/extensions/."
  (append (lisp-list-dir-files "src")
          (lisp-list-dir-files "src/extensions")))

(defun lisp-read-raw-octets (path)
  (with-open-file (in (sb-ext:parse-native-namestring path)
                      :direction :input :element-type '(unsigned-byte 8))
    (let* ((size (file-length in))
           (buf (make-array size :element-type '(unsigned-byte 8)))
           (n (read-sequence buf in)))
      (if (< n size) (subseq buf 0 n) buf))))

(defun lisp-write-raw-octets (path bytes &key (mode #o644))
  (let* ((native (sb-ext:native-namestring path :as-file t))
         (slash (position #\/ native :from-end t))
         (dir (if slash (subseq native 0 (1+ slash)) "")))
    (when (plusp (length dir))
      (ensure-directories-exist (sb-ext:parse-native-namestring dir)))
    (let ((tmp nil))
      (multiple-value-bind (fd tmp-name)
          (sb-posix:mkstemp (concatenate 'string dir ".rev-tmp-XXXXXX"))
        (setf tmp tmp-name)
        (unwind-protect
             (progn
               (sb-posix:close fd)
               (with-open-file (out (sb-ext:parse-native-namestring tmp)
                                    :direction :output :element-type '(unsigned-byte 8)
                                    :if-exists :overwrite :if-does-not-exist :error)
                 (write-sequence bytes out))
               (sb-posix:chmod tmp mode)
               (sb-posix:rename tmp native)
               (setf tmp nil))
          (when tmp (ignore-errors (sb-posix:unlink tmp))))))))

(defun capture-initial-source-snapshot ()
  "Cache initial src/*.lisp bytes in memory on boot so r1 captures the true pre-edit baseline."
  (when (and (null *initial-source-snapshot*)
             (ignore-errors (sb-posix:lstat "src/load.lisp")))
    (let ((snap (make-hash-table :test #'equal)))
      (dolist (path (lisp-tracked-source-files))
        (ignore-errors (setf (gethash path snap) (lisp-read-raw-octets path))))
      (setf *initial-source-snapshot* snap))))

(defun lisp-valid-revision-id-p (rev)
  (and (stringp rev)
       (>= (length rev) 2)
       (char= #\r (char rev 0))
       (every #'digit-char-p (subseq rev 1))))

(defun lisp-revision-number (rev)
  (when (lisp-valid-revision-id-p rev)
    (parse-integer rev :start 1)))

(defun lisp-current-pointer-path ()
  (concatenate 'string *lisp-revisions-dir* "/CURRENT"))

(defun lisp-revision-dir (rev)
  (concatenate 'string *lisp-revisions-dir* "/" rev))

(defun lisp-revision-manifest-path (rev)
  (concatenate 'string (lisp-revision-dir rev) "/manifest.json"))

(defun lisp-revision-file-path (rev relpath)
  (concatenate 'string (lisp-revision-dir rev) "/files/" relpath))

(defun lisp-read-current-revision ()
  (let ((path (lisp-current-pointer-path)))
    (when (ignore-errors (sb-posix:lstat path))
      (let ((text (string-trim '(#\Space #\Tab #\Return #\Newline)
                               (sb-ext:octets-to-string (lisp-read-raw-octets path)
                                                        :external-format :utf-8))))
        (when (lisp-valid-revision-id-p text) text)))))

(defun lisp-write-current-revision (rev)
  (lisp-write-raw-octets (lisp-current-pointer-path)
                         (sb-ext:string-to-octets (concatenate 'string rev (string #\Newline))
                                                  :external-format :utf-8)))

(defun lisp-list-revision-dirs ()
  (let ((revs '()))
    (let ((dp (ignore-errors (sb-posix:opendir *lisp-revisions-dir*))))
      (when dp
        (unwind-protect
             (loop for entry = (sb-posix:readdir dp)
                   until (sb-alien:null-alien entry)
                   for name = (sb-posix:dirent-name entry)
                   when (lisp-valid-revision-id-p name)
                     do (push name revs))
          (sb-posix:closedir dp))))
    (sort revs #'< :key #'lisp-revision-number)))

(defun lisp-list-revisions ()
  (remove-if-not (lambda (rev)
                   (and (ignore-errors (sb-posix:lstat (lisp-revision-manifest-path rev)))
                        (hash-table-p (lisp-read-manifest rev))))
                 (lisp-list-revision-dirs)))

(defun lisp-next-revision-id ()
  (let ((revs (lisp-list-revision-dirs)))
    (if revs
        (format nil "r~D" (1+ (lisp-revision-number (car (last revs)))))
        "r1")))

(defun lisp-make-stage-dir ()
  (loop for attempt from 0 below 64 do
    (let ((path (format nil "/tmp/infinity-stage-~D-~D-~D"
                        (sb-posix:getpid) (incf *lisp-stage-seq*)
                        (mod (get-internal-real-time) 1000000))))
      (handler-case
          (progn (sb-posix:mkdir path #o700) (return path))
        (sb-posix:syscall-error () nil)))
        finally (error "Could not create temporary staging directory.")))

(defun lisp-delete-tree (directory)
  "Recursively remove DIRECTORY without following symlinks."
  (labels ((rm-entry (path)
             (let ((st (ignore-errors (sb-posix:lstat path))))
               (when st
                 (if (sb-posix:s-isdir (sb-posix:stat-mode st))
                     (rm-dir path)
                     (ignore-errors (sb-posix:unlink path))))))
           (rm-dir (dir-path)
             (let ((dp (ignore-errors (sb-posix:opendir dir-path))))
               (when dp
                 (unwind-protect
                      (loop for entry = (sb-posix:readdir dp)
                            until (sb-alien:null-alien entry)
                            for name = (sb-posix:dirent-name entry)
                            unless (or (string= name ".") (string= name ".."))
                              do (rm-entry (concatenate 'string dir-path "/" name)))
                   (sb-posix:closedir dp))))
             (ignore-errors (sb-posix:rmdir dir-path))))
    (rm-dir (string-right-trim "/" directory))))

(defun lisp-copy-byte-map (byte-map)
  (let ((copy (make-hash-table :test #'equal)))
    (when (hash-table-p byte-map)
      (maphash (lambda (k v) (setf (gethash k copy) v)) byte-map))
    copy))

(defun lisp-read-revision-byte-map (rev)
  (let ((manifest (and (lisp-valid-revision-id-p rev) (lisp-read-manifest rev))))
    (when (hash-table-p manifest)
      (let ((files (gethash "files" manifest))
            (table (make-hash-table :test #'equal)))
        (when (and (vectorp files) (not (stringp files)))
          (loop for rel across files do
            (let ((saved (lisp-revision-file-path rev rel)))
              (unless (ignore-errors (sb-posix:lstat saved))
                (return-from lisp-read-revision-byte-map nil))
              (setf (gethash rel table) (lisp-read-raw-octets saved))))
          table)))))

(defun lisp-build-candidate-map (base-rev target-paths)
  (let ((map (or (and base-rev (lisp-read-revision-byte-map base-rev))
                 (make-hash-table :test #'equal))))
    (dolist (rel target-paths map)
      (setf (gethash rel map) (lisp-read-raw-octets rel)))))

(defun lisp-active-saved-revision ()
  (let ((boot-rev (and (boundp '*infinity-boot-revision*) *infinity-boot-revision*)))
    (cond
      ((and boot-rev (lisp-valid-revision-id-p boot-rev) (lisp-read-manifest boot-rev))
       boot-rev)
      ((and (lisp-valid-revision-id-p *body-revision*) (lisp-read-manifest *body-revision*))
       *body-revision*)
      (t
       (let ((cur (lisp-read-current-revision)))
         (when (and cur (lisp-read-manifest cur)) cur))))))

(defun lisp-build-check-candidate-map (paths)
  (if (null paths)
      (let ((map (make-hash-table :test #'equal)))
        (dolist (p (lisp-tracked-source-files) map)
          (setf (gethash p map) (lisp-read-raw-octets p))))
      (let* ((rev (lisp-active-saved-revision))
             (base (or (and rev (lisp-read-revision-byte-map rev))
                       (and *initial-source-snapshot* (lisp-copy-byte-map *initial-source-snapshot*))
                       (let ((m (make-hash-table :test #'equal)))
                         (dolist (p (lisp-tracked-source-files) m)
                           (setf (gethash p m) (lisp-read-raw-octets p)))))))
        (dolist (rel paths base)
          (setf (gethash rel base) (lisp-read-raw-octets rel))))))

(defun lisp-extract-extension-byte-map (byte-map)
  (let ((exts (make-hash-table :test #'equal)))
    (when (hash-table-p byte-map)
      (maphash (lambda (k v)
                 (when (lisp-extension-relpath-p k)
                   (setf (gethash k exts) v)))
               byte-map))
    exts))

(defun lisp-active-extension-files ()
  (let* ((rev (lisp-active-saved-revision))
         (manifest (and rev (lisp-read-manifest rev)))
         (files (and manifest (gethash "files" manifest))))
    (if (and (vectorp files) (not (stringp files)))
        (sort (loop for rel across files
                    when (lisp-extension-relpath-p rel)
                      collect rel)
              #'string<)
        (list-extension-files))))

(defun lisp-read-manifest (rev)
  (let ((path (lisp-revision-manifest-path rev)))
    (when (ignore-errors (sb-posix:lstat path))
      (ignore-errors
        (json-decode (sb-ext:octets-to-string (lisp-read-raw-octets path)
                                              :external-format :utf-8))))))

(defun lisp-snapshot-revision (rev parent summary changed-paths diffs &optional byte-map)
  "Persist immutable copies of all tracked source files and manifest.json under .infinity/revisions/REV/."
  (let ((files (if byte-map
                   (sort (loop for k being the hash-keys of byte-map collect k) #'string<)
                   (lisp-tracked-source-files))))
    (dolist (rel files)
      (let ((bytes (if byte-map (gethash rel byte-map) (lisp-read-raw-octets rel))))
        (lisp-write-raw-octets (lisp-revision-file-path rev rel) bytes)))
    (let ((manifest (jobj "revision" rev
                          "parent" (or parent :null)
                          "summary" (or summary "")
                          "timestamp" (- (get-universal-time) 2208988800)
                          "paths" (coerce changed-paths 'vector)
                          "files" (coerce files 'vector)
                          "diffs" (or diffs (jobj)))))
      (lisp-write-raw-octets (lisp-revision-manifest-path rev)
                             (sb-ext:string-to-octets
                              (concatenate 'string (json-encode manifest) (string #\Newline))
                              :external-format :utf-8))
      manifest)))

(defun initialize-runtime-revision ()
  "Restore active revision pointer on boot and cache initial pre-edit source bytes."
  (capture-initial-source-snapshot)
  (let ((boot-rev (and (boundp '*infinity-boot-revision*) *infinity-boot-revision*))
        (saved (lisp-read-current-revision)))
    (cond
      ((and boot-rev (lisp-valid-revision-id-p boot-rev))
       (setf *body-revision* boot-rev))
      (saved
       (setf *body-revision* saved)))))

(defun ensure-revision-baseline ()
  "Ensure .infinity/revisions/r1 and CURRENT exist before creating a new revision."
  (let ((boot-rev (and (boundp '*infinity-boot-revision*) *infinity-boot-revision*)))
    (when (and boot-rev (lisp-valid-revision-id-p boot-rev) (lisp-read-manifest boot-rev))
      (setf *body-revision* boot-rev)
      (return-from ensure-revision-baseline boot-rev)))
  (let ((current (lisp-read-current-revision)))
    (cond
      (current
       (setf *body-revision* current)
       current)
      (t
       (let ((snap (or *initial-source-snapshot*
                       (let ((table (make-hash-table :test #'equal)))
                         (dolist (p (lisp-tracked-source-files))
                           (setf (gethash p table) (lisp-read-raw-octets p)))
                         table))))
         (lisp-snapshot-revision "r1" nil "Initial baseline" '() (jobj) snap)
         (lisp-write-current-revision "r1")
         (setf *body-revision* "r1")
         "r1")))))

(defun lisp-validate-source-path (path)
  "Validate PATH is a workspace-relative regular .lisp file under src/."
  (let ((validated (workspace-tool-path path)))
    (unless (lisp-source-relpath-p validated)
      (error "Expected a workspace .lisp file under src/, got ~S." path))
    (let ((st (sb-posix:lstat validated)))
      (unless (sb-posix:s-isreg (sb-posix:stat-mode st))
        (error "Expected a regular file for ~S." path)))
    validated))

(defun lisp-detect-changed-paths (base-rev)
  "Return tracked src/ Lisp files that were added or modified compared to BASE-REV."
  (let ((changed '()))
    (dolist (rel (lisp-tracked-source-files))
      (let* ((base-file (lisp-revision-file-path base-rev rel))
             (base-exists (ignore-errors (sb-posix:lstat base-file)))
             (curr-bytes (lisp-read-raw-octets rel)))
        (when (or (not base-exists)
                  (not (equalp curr-bytes (lisp-read-raw-octets base-file))))
          (push rel changed))))
    (nreverse changed)))

(defun lisp-compute-revision-diffs (base-rev paths &optional base-map candidate-map)
  (let ((diffs (jobj))
        (combined (make-string-output-stream)))
    (dolist (rel paths)
      (let* ((base-bytes (if base-map
                             (gethash rel base-map)
                             (let ((base-file (lisp-revision-file-path base-rev rel)))
                               (when (ignore-errors (sb-posix:lstat base-file))
                                 (lisp-read-raw-octets base-file)))))
             (before (if base-bytes
                         (sb-ext:octets-to-string base-bytes :external-format :utf-8)
                         ""))
             (after-bytes (if candidate-map
                              (gethash rel candidate-map)
                              (lisp-read-raw-octets rel)))
             (after (if after-bytes
                        (sb-ext:octets-to-string after-bytes :external-format :utf-8)
                        ""))
             (diff (file-unified-diff rel before after)))
        (when (plusp (length diff))
          (setf (gethash rel diffs) diff)
          (write-string diff combined))))
    (values diffs (get-output-stream-string combined))))

;;; --- Isolated SBCL child validation ---

(defun lisp-validate-in-child (paths &key test-code (timeout *lisp-child-default-timeout*) candidate-map)
  "Compile and load src/load.lisp + PATHS in a fresh SBCL child process with smoke checks.
When CANDIDATE-MAP is supplied, stages those exact bytes into an isolated temp directory.
Returns (values ok-p exit-code stdout stderr elapsed-ms timed-out)."
  (when (worker-cancelled-p *worker-cancellation*)
    (worker-cancelled-fail))
  (let ((start (get-internal-real-time))
        (script-path nil)
        (stage-dir nil)
        (proc nil)
        (stdout-text "") (stderr-text "")
        (timed-out nil) (cancelled nil)
        (out-thread nil) (err-thread nil))
    (unwind-protect
         (progn
           (when (hash-table-p candidate-map)
             (setf stage-dir (lisp-make-stage-dir))
             (maphash (lambda (rel bytes)
                        (lisp-write-raw-octets (concatenate 'string stage-dir "/" rel) bytes))
                      candidate-map))
           (multiple-value-bind (fd tmp-name)
               (sb-posix:mkstemp "/tmp/infinity-check-XXXXXX")
             (setf script-path tmp-name)
             (sb-posix:close fd)
             (with-open-file (out (sb-ext:parse-native-namestring script-path)
                                  :direction :output :if-exists :supersede
                                  :external-format :utf-8)
               (format out "(in-package :cl-user)~%")
               (format out "(require :sb-posix)~%")
               (format out "(handler-case~%")
               (format out "    (progn~%")
               (format out "      (let ((*compile-verbose* nil) (*load-verbose* nil) (*compile-print* nil))~%")
               (format out "        (load #P\"src/load.lisp\" :external-format :utf-8 :verbose nil :print nil)~%")
               (dolist (p paths)
                 (format out "        (multiple-value-bind (fd fasl-tmp) (sb-posix:mkstemp \"/tmp/infinity-fasl-XXXXXX\")~%")
                 (format out "          (sb-posix:close fd)~%")
                 (format out "          (unwind-protect~%")
                 (format out "               (multiple-value-bind (fasl warn fail)~%")
                 (format out "                   (compile-file ~S :output-file fasl-tmp :verbose nil :print nil :external-format :utf-8)~%" p)
                 (format out "                 (declare (ignore fasl warn))~%")
                 (format out "                 (when fail (error \"Compilation failed for ~~A\" ~S)))~%" p)
                 (format out "            (ignore-errors (sb-posix:unlink fasl-tmp))))~%"))
               ;; Smoke assertions verifying core entry points still function cleanly.
               (format out "        (assert (stringp (orchestrator-system-prompt)))~%")
               (format out "        (assert (hash-table-p (capabilities-json)))~%")
               (format out "        (assert (hash-table-p (json-decode (json-encode (jobj \"ok\" :true)))))~%")
               (format out "        (assert (plusp (length (tool-prefixes))))~%")
               (when (and (stringp test-code) (plusp (length (string-trim '(#\Space #\Tab #\Return #\Newline) test-code))))
                 (format out "        (let ((eof (gensym)) (last-val t))~%")
                 (format out "          (with-input-from-string (in ~S)~%" test-code)
                 (format out "            (loop for form = (read in nil eof) until (eq form eof)~%")
                 (format out "                  do (setf last-val (eval form))))~%")
                 (format out "          (unless last-val (error \"test_code returned NIL\")))~%"))
               (format out "        (format t \"INFINITY_VALIDATION_OK~~%\")~%")
               (format out "        (sb-ext:exit :code 0)))~%")
               (format out "  (serious-condition (c)~%")
               (format out "    (format *error-output* \"Validation error (~~S): ~~A~~%\" (type-of c) c)~%")
               (format out "    (sb-ext:exit :code 1)))~%")))
           (setf proc
                 (apply #'sb-ext:run-program
                        "sbcl" (list "--noinform" "--non-interactive" "--disable-debugger"
                                     "--load" script-path)
                        :search t :wait nil
                        :input nil :output :stream :error :stream
                        :external-format :utf-8
                        :environment (provider-child-environment)
                        (when stage-dir
                          (list :directory (sb-ext:parse-native-namestring
                                            (concatenate 'string stage-dir "/"))))))
           (register-worker-process proc)
           (setf out-thread
                 (sb-thread:make-thread
                  (lambda ()
                    (setf stdout-text
                          (process-bounded-read-stream (sb-ext:process-output proc)
                                                       *lisp-eval-max-output-chars*)))
                  :name "lisp-check-stdout"))
           (setf err-thread
                 (sb-thread:make-thread
                  (lambda ()
                    (setf stderr-text
                          (process-bounded-read-stream (sb-ext:process-error proc)
                                                       *lisp-eval-max-output-chars*)))
                  :name "lisp-check-stderr"))
           (let ((deadline (+ (get-internal-real-time)
                              (round (* timeout internal-time-units-per-second)))))
             (loop while (sb-ext:process-alive-p proc) do
               (cond
                 ((worker-cancelled-p *worker-cancellation*)
                  (setf cancelled t)
                  (ignore-errors (sb-ext:process-kill proc 15))
                  (sleep 0.1)
                  (when (sb-ext:process-alive-p proc) (ignore-errors (sb-ext:process-kill proc 9)))
                  (return))
                 ((>= (get-internal-real-time) deadline)
                  (setf timed-out t)
                  (ignore-errors (sb-ext:process-kill proc 15))
                  (sleep 0.15)
                  (when (sb-ext:process-alive-p proc) (ignore-errors (sb-ext:process-kill proc 9)))
                  (return))
                 (t (sleep 0.01)))))
           (sb-ext:process-wait proc)
           (when out-thread (ignore-errors (sb-thread:join-thread out-thread :timeout 2)))
           (when err-thread (ignore-errors (sb-thread:join-thread err-thread :timeout 2)))
           (when (or cancelled (worker-cancelled-p *worker-cancellation*))
             (worker-cancelled-fail))
           (let* ((code (sb-ext:process-exit-code proc))
                  (ok (and (not timed-out)
                           (eql code 0)
                           (not (null (search "INFINITY_VALIDATION_OK" stdout-text))))))
             (values ok (if (integerp code) code -1) stdout-text stderr-text
                     (round (elapsed-ms start)) timed-out)))
      (when proc
        (unregister-worker-process proc)
        (when (sb-ext:process-alive-p proc) (ignore-errors (sb-ext:process-kill proc 9)))
        (ignore-errors (sb-ext:process-wait proc))
        (ignore-errors (sb-ext:process-close proc)))
      (when (and out-thread (sb-thread:thread-alive-p out-thread))
        (ignore-errors (sb-thread:join-thread out-thread :timeout 1)))
      (when (and err-thread (sb-thread:thread-alive-p err-thread))
        (ignore-errors (sb-thread:join-thread err-thread :timeout 1)))
      (when script-path (ignore-errors (sb-posix:unlink script-path)))
      (when stage-dir (ignore-errors (lisp-delete-tree stage-dir))))))

;;; --- Live image eval, inspect, activate, rollback ---

(defun lisp-resolve-package (pkg-name)
  (if (or (null pkg-name) (eq pkg-name :null) (string= pkg-name ""))
      (find-package :cl-user)
      (or (find-package (string-upcase pkg-name))
          (find-package pkg-name)
          (error "Package ~S does not exist." pkg-name))))

(defun lisp-format-value (val &optional (limit 2000))
  (let ((*print-length* 50)
        (*print-level* 8)
        (*print-circle* t)
        (*print-readably* nil)
        (*print-pretty* nil))
    (tool-truncate-text (handler-case (prin1-to-string val)
                          (error () (format nil "#<unprintable ~S>" (type-of val))))
                        limit)))

(defun lisp-eval-tool (code &key package (timeout *lisp-eval-default-timeout*))
  "Evaluate one or more Lisp forms live in the running SBCL image with timeout and capture."
  (when (worker-cancelled-p *worker-cancellation*)
    (worker-cancelled-fail))
  (unless (and (stringp code) (plusp (length (string-trim '(#\Space #\Tab #\Return #\Newline) code))))
    (error "code must be a nonempty Lisp source string."))
  (let* ((pkg (lisp-resolve-package package))
         (start (get-internal-real-time))
         (active-session *active-tool-session*)
         (active-context *active-tool-context*)
         (active-call-id *active-tool-call-id*)
         (done-lock (sb-thread:make-mutex :name "lisp eval"))
         (done-sem (sb-thread:make-semaphore :name "lisp eval"))
         (finished nil)
         (result-obj nil)
         (timed-out nil)
         (cancelled nil)
         (thread
           (sb-thread:make-thread
            (lambda ()
              (let* ((stdout (make-string-output-stream))
                     (stderr (make-string-output-stream))
                     (warnings '())
                     (ok nil)
                     (values-out #())
                     (err-type nil)
                     (err-msg nil)
                     (bt #()))
                (let ((*package* pkg)
                      (*active-tool-session* active-session)
                      (*active-tool-context* active-context)
                      (*active-tool-call-id* active-call-id)
                      (*standard-output* stdout)
                      (*error-output* stderr)
                      (*trace-output* stdout)
                      (*print-length* 50)
                      (*print-level* 8)
                      (*print-circle* t)
                      (*print-readably* nil))
                  (handler-case
                      (handler-bind
                          ((warning (lambda (w)
                                      (when (< (length warnings) 30)
                                        (push (tool-truncate-text (princ-to-string w) 400) warnings))
                                      (muffle-warning w))))
                        (let ((eof (gensym))
                              (last-vals '()))
                          (with-input-from-string (in code)
                            (loop for form = (read in nil eof)
                                  until (eq form eof)
                                  do (setf last-vals (multiple-value-list (eval form)))))
                          (setf ok t
                                values-out (coerce (mapcar #'lisp-format-value last-vals) 'vector))))
                    (serious-condition (c)
                      (setf ok nil
                            err-type (prin1-to-string (type-of c))
                            err-msg (tool-truncate-text (princ-to-string c) 2000)
                            bt (coerce
                                (mapcar (lambda (frame)
                                          (tool-truncate-text (princ-to-string frame) 240))
                                        (ignore-errors (sb-debug:list-backtrace :count 12)))
                                'vector)))))
                (let ((out-str (tool-truncate-text (get-output-stream-string stdout) *lisp-eval-max-output-chars*))
                      (err-str (tool-truncate-text (get-output-stream-string stderr) *lisp-eval-max-output-chars*)))
                  (sb-thread:with-mutex (done-lock)
                    (setf result-obj
                          (if ok
                              (jobj "ok" :true
                                    "package" (package-name pkg)
                                    "values" values-out
                                    "stdout" out-str
                                    "stderr" err-str
                                    "warnings" (coerce (nreverse warnings) 'vector)
                                    "revision" *body-revision*
                                    "pid" (sb-posix:getpid)
                                    "elapsed_ms" (round (elapsed-ms start)))
                              (jobj "ok" :false
                                    "package" (package-name pkg)
                                    "error_type" err-type
                                    "error" err-msg
                                    "backtrace" bt
                                    "stdout" out-str
                                    "stderr" err-str
                                    "warnings" (coerce (nreverse warnings) 'vector)
                                    "revision" *body-revision*
                                    "pid" (sb-posix:getpid)
                                    "elapsed_ms" (round (elapsed-ms start))))
                          finished t))
                  (sb-thread:signal-semaphore done-sem))))
            :name "infinity-lisp-eval")))
    (let ((deadline (+ (get-internal-real-time)
                       (round (* timeout internal-time-units-per-second)))))
      (loop
        (when (sb-thread:with-mutex (done-lock) finished) (return))
        (cond
          ((worker-cancelled-p *worker-cancellation*)
           (setf cancelled t)
           (return))
          ((>= (get-internal-real-time) deadline)
           (setf timed-out t)
           (return))
          (t
           (let ((rem (/ (- deadline (get-internal-real-time))
                         internal-time-units-per-second)))
             (sb-thread:wait-on-semaphore done-sem :timeout (min 0.05 (max 0.005 rem))))))))
    (when (or timed-out cancelled)
      (when (sb-thread:thread-alive-p thread)
        (ignore-errors (sb-thread:terminate-thread thread)))
      (ignore-errors (sb-thread:join-thread thread :timeout 1)))
    (refresh-command-prompts)
    (cond
      (cancelled (worker-cancelled-fail))
      (timed-out
       (jobj "ok" :false
             "timed_out" :true
             "error" (format nil "Lisp evaluation timed out after ~Ds." timeout)
             "revision" *body-revision*
             "pid" (sb-posix:getpid)
             "elapsed_ms" (round (elapsed-ms start))))
      (t
       (when (eq :true (gethash "ok" result-obj))
         (ignore-errors (ecosystem-observe-eval code pkg)))
       result-obj))))

(defun lisp-find-symbol-from-string (spec &optional package-name)
  "Look up an existing symbol from SPEC (like \"foo\" or \"pkg:foo\") without interning."
  (let* ((colon (position #\: spec))
         (pkg (if colon
                  (lisp-resolve-package (if (zerop colon) "KEYWORD" (subseq spec 0 colon)))
                  (lisp-resolve-package package-name)))
         (sym-name (string-upcase
                    (if colon
                        (string-left-trim ":" (subseq spec colon))
                        spec))))
    (find-symbol sym-name pkg)))

(defun lisp-inspect-symbol (spec &optional package-name)
  (multiple-value-bind (sym status) (lisp-find-symbol-from-string spec package-name)
    (unless sym
      (return-from lisp-inspect-symbol
        (jobj "found" :false "symbol" spec "error" (format nil "Symbol ~S not found." spec))))
    (let* ((fbound (fboundp sym))
           (bound (boundp sym))
           (kind (cond ((special-operator-p sym) "special-operator")
                       ((macro-function sym) "macro")
                       ((and fbound (typep (symbol-function sym) 'generic-function)) "generic-function")
                       (fbound "function")
                       (t "none")))
           (arglist (when (and fbound (not (special-operator-p sym)))
                      (ignore-errors
                        (let ((ll (sb-introspect:function-lambda-list sym)))
                          (if (eq ll :unknown) nil (lisp-format-value ll 500))))))
           (src (when fbound
                  (ignore-errors
                    (let* ((ds (sb-introspect:find-definition-source (or (macro-function sym)
                                                                         (symbol-function sym))))
                           (pn (and ds (sb-introspect:definition-source-pathname ds))))
                      (when pn (command-source-relative pn))))))
           (fdoc (and fbound (ignore-errors (documentation sym 'function))))
           (vdoc (and bound (ignore-errors (documentation sym 'variable)))))
      (jobj "found" :true
            "name" (symbol-name sym)
            "package" (if (symbol-package sym) (package-name (symbol-package sym)) :null)
            "status" (if status (string-downcase (symbol-name status)) "uninterned")
            "fbound" (if fbound :true :false)
            "kind" kind
            "arglist" (or arglist :null)
            "function_doc" (or fdoc :null)
            "source_file" (or src :null)
            "bound" (if bound :true :false)
            "value" (if bound (lisp-format-value (symbol-value sym) 1000) :null)
            "variable_doc" (or vdoc :null)))))

(defun lisp-apropos-tool (query &key package (limit 40))
  (let* ((needle (string-upcase query))
         (matches '())
         (all-pkgs (and (stringp package) (string= package "*")))
         (pkgs (if all-pkgs (list-all-packages) (list (lisp-resolve-package package)))))
    (block done
      (dolist (pkg pkgs)
        (do-symbols (sym pkg)
          (when (and (eq (symbol-package sym) pkg)
                     (or (fboundp sym) (boundp sym))
                     (search needle (symbol-name sym)))
            (push (jobj "symbol" (format nil "~A:~A"
                                         (string-downcase (package-name pkg))
                                         (string-downcase (symbol-name sym)))
                        "fbound" (if (fboundp sym) :true :false)
                        "bound" (if (boundp sym) :true :false))
                  matches)
            (when (>= (length matches) limit)
              (return-from done))))))
    (jobj "query" query
          "count" (length matches)
          "matches" (coerce (nreverse matches) 'vector))))

(defun lisp-status-tool ()
  (let ((cmds (list-commands)))
    (jobj "pid" (sb-posix:getpid)
          "lisp_implementation" (format nil "~A ~A"
                                        (lisp-implementation-type)
                                        (lisp-implementation-version))
          "revision" *body-revision*
          "package" (package-name *package*)
          "revisions" (coerce (lisp-list-revisions) 'vector)
          "extensions" (coerce (lisp-active-extension-files) 'vector)
          "commands" (coerce
                      (mapcar (lambda (c)
                                (jobj "name" (command-spec-name c)
                                      "prefix" (command-spec-prefix c)
                                      "builtin" (if (command-spec-builtin-p c) :true :false)
                                      "source" (or (command-spec-source-file c) :null)
                                      "revision" (or (command-spec-revision c) *body-revision*)))
                              cmds)
                      'vector))))

(defun lisp-order-source-paths (paths)
  "Deduplicate and order Lisp source PATHS in core src/load.lisp dependency order,
followed by other src/*.lisp files and src/extensions/*.lisp files in sorted order."
  (let* ((core (if (boundp '+core-source-files+) +core-source-files+ '()))
         (seen (make-hash-table :test #'equal))
         (unique '()))
    (dolist (raw paths)
      (let ((norm (normalize-workspace-relpath raw)))
        (unless (gethash norm seen)
          (setf (gethash norm seen) t)
          (push norm unique))))
    (setf unique (nreverse unique))
    (flet ((rank (p)
             (let ((idx (position p core :test #'string=)))
               (cond
                 (idx (values 0 idx))
                 ((and (>= (length p) 15) (string= "src/extensions/" p :end2 15))
                  (values 2 0))
                 (t (values 1 0))))))
      (stable-sort unique
                   (lambda (a b)
                     (multiple-value-bind (ga ia) (rank a)
                       (multiple-value-bind (gb ib) (rank b)
                         (cond ((/= ga gb) (< ga gb))
                               ((= ga 0) (< ia ib))
                               (t (string< a b))))))))))

(defun lisp-unbind-definition (def &optional relpath)
  "Unbind a single extracted definition plist DEF from SBCL RAM."
  (let* ((kind (getf def :kind))
         (name (getf def :name))
         (pkg-name (or (getf def :package) "COMMON-LISP-USER"))
         (pkg (or (find-package pkg-name) (find-package :cl-user))))
    (when (and (stringp name) (plusp (length name)))
      (cond
        ((string= kind "command")
         (let ((spec (find-command name)))
           (when (and spec (not (command-spec-builtin-p spec))
                      (or (null relpath)
                          (and (stringp (command-spec-source-file spec))
                               (string= (normalize-workspace-relpath (command-spec-source-file spec))
                                        (normalize-workspace-relpath relpath)))))
             (ignore-errors (unregister-command name)))))
        ((and pkg (member kind '("function" "macro" "generic" "method") :test #'string=))
         (cond
           ((and (> (length name) 7)
                 (string= "(setf " name :end2 6)
                 (char= #\) (char name (1- (length name)))))
            (let* ((inner (subseq name 6 (1- (length name))))
                   (sym (find-symbol (string-upcase inner) pkg)))
              (when (and sym (fboundp (list 'setf sym)))
                (ignore-errors (fmakunbound (list 'setf sym))))))
           (t
            (let ((sym (find-symbol (string-upcase name) pkg)))
              (when (and sym (fboundp sym))
                (ignore-errors (fmakunbound sym)))))))
        ((and pkg (string= kind "variable"))
         (let ((sym (find-symbol (string-upcase name) pkg)))
           (when (and sym (boundp sym))
             (ignore-errors (makunbound sym)))))))))

(defun lisp-unbind-definitions-from-text (text &optional relpath)
  (when (stringp text)
    (dolist (def (ecosystem-extract-definitions text))
      (lisp-unbind-definition def relpath)))
  (when (stringp relpath)
    (dolist (spec (list-commands))
      (when (and (not (command-spec-builtin-p spec))
                 (stringp (command-spec-source-file spec))
                 (string= (normalize-workspace-relpath (command-spec-source-file spec))
                          (normalize-workspace-relpath relpath)))
        (ignore-errors (unregister-command (command-spec-name spec)))))))

(defun lisp-unbind-removed-definitions (old-text new-text &optional relpath)
  "Unbind definitions present in OLD-TEXT that are no longer present in NEW-TEXT."
  (when (and (stringp old-text) (stringp new-text))
    (let ((kept (make-hash-table :test #'equal)))
      (dolist (def (ecosystem-extract-definitions new-text))
        (setf (gethash (list (getf def :kind) (getf def :name) (or (getf def :package) "COMMON-LISP-USER"))
                       kept)
              t))
      (dolist (def (ecosystem-extract-definitions old-text))
        (unless (gethash (list (getf def :kind) (getf def :name) (or (getf def :package) "COMMON-LISP-USER"))
                         kept)
          (lisp-unbind-definition def relpath))))))

(defun lisp-unbind-extension-file (relpath &optional bytes)
  "Remove live function/macro/generic/variable/command bindings defined by extension RELPATH from SBCL RAM."
  (let ((text (cond
                (bytes (ignore-errors (sb-ext:octets-to-string bytes :external-format :utf-8)))
                (t (ignore-errors
                     (with-open-file (in (ecosystem-abs-pathname relpath)
                                         :direction :input :external-format :utf-8)
                       (let ((buf (make-string (file-length in))))
                         (let ((n (read-sequence buf in)))
                           (subseq buf 0 n)))))))))
    (lisp-unbind-definitions-from-text text relpath)))

(defun lisp-load-live-paths (paths)
  "Compile-and-load each path directly into the running SBCL image, returning warnings list."
  (let ((warnings '()))
    (handler-bind
        ((warning (lambda (w)
                    (when (< (length warnings) 30)
                      (push (tool-truncate-text (princ-to-string w) 400) warnings))
                    (muffle-warning w))))
      (with-compilation-unit ()
        (dolist (path (lisp-order-source-paths paths))
          (let ((*lisp-loading-source-path* path))
            (load (sb-ext:parse-native-namestring path)
                  :external-format :utf-8 :verbose nil :print nil)))))
    (nreverse warnings)))

(defun record-revision-event (event-name &rest fields)
  (when *active-tool-session*
    (ignore-errors
      (apply #'record-event *active-tool-session* event-name
             (append fields (tool-journal-context-fields))))))

(defun lisp-activate-tool (&key paths (summary "Live update") test-code (timeout *lisp-child-default-timeout*))
  "Freeze candidate Lisp files, validate them in a fresh SBCL child, load live with
partial-failure cleanup, and publish a numbered revision only after successful handover."
  (sb-thread:with-mutex (*lisp-image-lock*)
    (let* ((base-rev (ensure-revision-baseline))
           (target-paths
             (lisp-order-source-paths
              (if (and paths (plusp (length paths)))
                  (map 'list #'lisp-validate-source-path paths)
                  (lisp-detect-changed-paths base-rev)))))
      (when (null target-paths)
        (return-from lisp-activate-tool
          (jobj "activated" :false
                "revision" base-rev
                "pid" (sb-posix:getpid)
                "error" "No modified or specified Lisp files under src/ to activate.")))
      (let* ((base-map (or (lisp-read-revision-byte-map base-rev)
                           (make-hash-table :test #'equal)))
             (candidate-map (lisp-build-candidate-map base-rev target-paths)))
        (multiple-value-bind (ok code stdout stderr elapsed timed-out)
            (lisp-validate-in-child target-paths :test-code test-code :timeout timeout
                                                 :candidate-map candidate-map)
          (unless ok
            (let ((err-msg (cond
                             (timed-out (format nil "Isolated SBCL validation timed out after ~Ds." timeout))
                             ((plusp (length stderr)) (tool-truncate-text stderr 2000))
                             (t (format nil "Isolated SBCL validation failed (exit ~D)." code)))))
              (record-revision-event "revision.failed"
                                     "revision" base-rev
                                     "summary" (or summary "")
                                     "paths" (coerce target-paths 'vector)
                                     "error" err-msg)
              (return-from lisp-activate-tool
                (jobj "activated" :false
                      "revision" base-rev
                      "pid" (sb-posix:getpid)
                      "paths" (coerce target-paths 'vector)
                      "exit_code" code
                      "timed_out" (if timed-out :true :false)
                      "error" err-msg
                      "stdout" stdout
                      "stderr" stderr
                      "elapsed_ms" elapsed))))
          ;; Verify target files on disk still match the exact frozen bytes that passed validation.
          (dolist (p target-paths)
            (let ((disk-bytes (ignore-errors (lisp-read-raw-octets p))))
              (unless (and disk-bytes (equalp disk-bytes (gethash p candidate-map)))
                (let ((err-msg (format nil "Source file ~A changed on disk during validation; retry activation." p)))
                  (record-revision-event "revision.failed"
                                         "revision" base-rev
                                         "summary" (or summary "")
                                         "paths" (coerce target-paths 'vector)
                                         "error" err-msg)
                  (return-from lisp-activate-tool
                    (jobj "activated" :false
                          "revision" base-rev
                          "pid" (sb-posix:getpid)
                          "paths" (coerce target-paths 'vector)
                          "error" err-msg))))))
          (let ((attempted '())
                (warnings '())
                (load-error nil))
            (dolist (p target-paths) (note-agent-lisp-write p))
            (handler-case
                (handler-bind
                    ((warning (lambda (w)
                                (when (< (length warnings) 30)
                                  (push (tool-truncate-text (princ-to-string w) 400) warnings))
                                (muffle-warning w))))
                  (with-compilation-unit ()
                    (dolist (path target-paths)
                      (push path attempted)
                      (let ((*lisp-loading-source-path* path))
                        (load (sb-ext:parse-native-namestring path)
                              :external-format :utf-8 :verbose nil :print nil)))))
              (error (c)
                (setf load-error c)))
            (when load-error
              (dolist (q (lisp-order-source-paths attempted))
                (let ((old-bytes (gethash q base-map))
                      (new-bytes (gethash q candidate-map)))
                  (cond
                    (old-bytes
                     (when (and (lisp-extension-relpath-p q) new-bytes)
                       (ignore-errors
                         (lisp-unbind-removed-definitions
                          (sb-ext:octets-to-string new-bytes :external-format :utf-8)
                          (sb-ext:octets-to-string old-bytes :external-format :utf-8)
                          q)))
                     (let ((*lisp-loading-source-path* q)
                           (saved (lisp-revision-file-path base-rev q)))
                       (when (ignore-errors (sb-posix:lstat saved))
                         (ignore-errors
                           (load (sb-ext:parse-native-namestring saved)
                                 :external-format :utf-8 :verbose nil :print nil)))))
                    ((lisp-extension-relpath-p q)
                     (ignore-errors (lisp-unbind-extension-file q new-bytes))))))
              (refresh-command-prompts)
              (let ((err-msg (format nil "Live load failed after validation: ~A" load-error)))
                (record-revision-event "revision.failed"
                                       "revision" base-rev
                                       "summary" (or summary "")
                                       "paths" (coerce target-paths 'vector)
                                       "error" err-msg)
                (return-from lisp-activate-tool
                  (jobj "activated" :false
                        "revision" base-rev
                        "pid" (sb-posix:getpid)
                        "error" err-msg))))
            ;; Unbind any definitions removed or renamed in modified extensions.
            (dolist (p target-paths)
              (when (and (lisp-extension-relpath-p p) (gethash p base-map))
                (ignore-errors
                  (lisp-unbind-removed-definitions
                   (sb-ext:octets-to-string (gethash p base-map) :external-format :utf-8)
                   (sb-ext:octets-to-string (gethash p candidate-map) :external-format :utf-8)
                   p))))
            (multiple-value-bind (diffs combined-diff)
                (lisp-compute-revision-diffs base-rev target-paths base-map candidate-map)
              (let ((next-rev (lisp-next-revision-id)))
                (lisp-snapshot-revision next-rev base-rev summary target-paths diffs candidate-map)
                (lisp-write-current-revision next-rev)
                (setf *body-revision* next-rev
                      *infinity-boot-revision* nil)
                (ecosystem-sync-extensions :revision next-rev :notify t
                                           :byte-map (lisp-extract-extension-byte-map candidate-map))
                (refresh-command-prompts)
                (let ((trimmed-diff (tool-truncate-text combined-diff 8192)))
                  (record-revision-event "revision.activated"
                                         "revision" next-rev
                                         "parent" base-rev
                                         "summary" (or summary "")
                                         "paths" (coerce target-paths 'vector)
                                         "diff" trimmed-diff
                                         "pid" (sb-posix:getpid)
                                         "rollback" :false)
                  (jobj "activated" :true
                        "revision" next-rev
                        "parent" base-rev
                        "summary" (or summary "")
                        "pid" (sb-posix:getpid)
                        "paths" (coerce target-paths 'vector)
                        "warnings" (coerce (nreverse warnings) 'vector)
                        "diff" trimmed-diff
                        "elapsed_ms" elapsed))))))))))

(defun lisp-rollback-tool (&key revision)
  "Restore saved source files from REVISION (default: parent of active revision) and reload live."
  (sb-thread:with-mutex (*lisp-image-lock*)
    (let* ((current (or (lisp-active-saved-revision) *body-revision*))
           (current-manifest (and (lisp-valid-revision-id-p current) (lisp-read-manifest current)))
           (target (or (and (stringp revision) (plusp (length revision)) revision)
                       (let ((parent (and current-manifest (gethash "parent" current-manifest))))
                         (and (stringp parent) parent)))))
      (unless (and target (lisp-valid-revision-id-p target))
        (error "No valid target revision to roll back to."))
      (let ((manifest (lisp-read-manifest target))
            (target-map (lisp-read-revision-byte-map target)))
        (unless (and manifest target-map)
          (error "Saved revision ~A does not exist." target))
        (let* ((saved-files (coerce (gethash "files" manifest) 'list))
               (current-map (and (lisp-valid-revision-id-p current) (lisp-read-revision-byte-map current)))
               (active-files (if current-map
                                 (loop for k being the hash-keys of current-map collect k)
                                 (lisp-tracked-source-files)))
               (restored '())
               (removed '()))
          ;; Remove extensions that belonged to current revision but not target revision,
          ;; leaving unrelated unactivated drafts untouched.
          (dolist (rel active-files)
            (unless (member rel saved-files :test #'string=)
              (when (lisp-extension-relpath-p rel)
                (lisp-unbind-extension-file rel (and current-map (gethash rel current-map)))
                (note-agent-lisp-write rel)
                (ignore-errors (sb-posix:unlink rel))
                (note-agent-lisp-write rel)
                (push rel removed))))
          ;; Restore all changed files from target snapshot.
          (dolist (rel saved-files)
            (let* ((target-bytes (gethash rel target-map))
                   (same (and (ignore-errors (sb-posix:lstat rel))
                              (equalp target-bytes (lisp-read-raw-octets rel)))))
              (unless same
                (file-atomic-write-bytes rel target-bytes :mode #o644)
                (push rel restored))))
          (setf restored (lisp-order-source-paths (nreverse restored)))
          (let ((warnings (when restored (lisp-load-live-paths restored))))
            ;; Unbind definitions added in current revision that are absent in target revision.
            (when current-map
              (dolist (rel restored)
                (when (and (lisp-extension-relpath-p rel) (gethash rel current-map))
                  (ignore-errors
                    (lisp-unbind-removed-definitions
                     (sb-ext:octets-to-string (gethash rel current-map) :external-format :utf-8)
                     (sb-ext:octets-to-string (gethash rel target-map) :external-format :utf-8)
                     rel)))))
            (setf *body-revision* target
                  *infinity-boot-revision* nil)
            (lisp-write-current-revision target)
            (ecosystem-sync-extensions :revision target :notify t
                                       :byte-map (lisp-extract-extension-byte-map target-map))
            (refresh-command-prompts)
            (record-revision-event "revision.activated"
                                   "revision" target
                                   "parent" current
                                   "summary" (format nil "Rolled back from ~A to ~A" current target)
                                   "paths" (coerce (append restored (nreverse (copy-list removed))) 'vector)
                                   "pid" (sb-posix:getpid)
                                   "rollback" :true)
            (jobj "rolled_back" :true
                  "revision" target
                  "previous" current
                  "pid" (sb-posix:getpid)
                  "restored" (coerce restored 'vector)
                  "removed" (coerce (nreverse removed) 'vector)
                  "warnings" (coerce (or warnings '()) 'vector))))))))

(defun load-infinity-extensions ()
  "Load persistent Lisp extensions in sorted order.
When a saved revision manifest is active (via --revision or CURRENT), loads only
the extensions belonging to that revision so unactivated drafts cannot break cold boot."
  (let* ((src-dir (if *load-truename*
                      (make-pathname :name nil :type nil :defaults *load-truename*)
                      (merge-pathnames "src/" (truename #P"."))))
         (boot-rev (and (boundp '*infinity-boot-revision*) *infinity-boot-revision*))
         (active-rev (or (and boot-rev (lisp-valid-revision-id-p boot-rev) boot-rev)
                         (lisp-read-current-revision)))
         (manifest (and active-rev (lisp-read-manifest active-rev))))
    (cond
      ((and manifest (vectorp (gethash "files" manifest)) (not (stringp (gethash "files" manifest))))
       (let ((ext-rels (sort (loop for rel across (gethash "files" manifest)
                                   when (lisp-extension-relpath-p rel)
                                     collect rel)
                             #'string<)))
         (dolist (rel ext-rels)
           (let* ((sub (subseq rel 4))
                  (primary (merge-pathnames sub src-dir))
                  (chosen (cond
                            (boot-rev primary)
                            ((probe-file primary) primary)
                            (t (sb-ext:parse-native-namestring (lisp-revision-file-path active-rev rel))))))
             (when (probe-file chosen)
               (let ((*lisp-loading-source-path* rel))
                 (load chosen :external-format :utf-8 :verbose nil :print nil)))))))
      (t
       (let* ((ext-dir (merge-pathnames "extensions/" src-dir))
              (native (string-right-trim "/" (sb-ext:native-namestring ext-dir :as-file t)))
              (files '()))
         (let ((dp (ignore-errors (sb-posix:opendir native))))
           (when dp
             (unwind-protect
                  (loop for entry = (sb-posix:readdir dp)
                        until (sb-alien:null-alien entry)
                        for name = (sb-posix:dirent-name entry)
                        when (and (> (length name) 5)
                                  (char/= #\. (char name 0))
                                  (string= ".lisp" name :start2 (- (length name) 5)))
                          do (let* ((full (concatenate 'string native "/" name))
                                    (st (ignore-errors (sb-posix:lstat full))))
                               (when (and st (sb-posix:s-isreg (sb-posix:stat-mode st)))
                                 (push (cons (concatenate 'string "src/extensions/" name) full) files))))
               (sb-posix:closedir dp))))
         (dolist (pair (sort files #'string< :key #'car))
           (let ((*lisp-loading-source-path* (car pair)))
             (load (sb-ext:parse-native-namestring (cdr pair))
                   :external-format :utf-8 :verbose nil :print nil))))))))

;;; --- Live Retrospection: Session Tool-Call & Revision History ---

(defun lisp-read-journal-events-fallback ()
  "Fallback reader for .infinity/journal.jsonl when no live session struct is bound."
  (let ((path (ecosystem-abs-pathname ".infinity/journal.jsonl"))
        (events (make-array 0 :adjustable t :fill-pointer 0))
        (sid nil))
    (when (ignore-errors (sb-posix:lstat (sb-ext:native-namestring path :as-file t)))
      (ignore-errors
        (with-open-file (in path :direction :input :external-format :utf-8)
          (loop for line = (read-line in nil nil) while line do
            (let ((ev (ignore-errors (json-decode line))))
              (when (hash-table-p ev)
                (when (and (null sid) (stringp (gethash "session_id" ev)))
                  (setf sid (gethash "session_id" ev)))
                (vector-push-extend ev events)))))))
    (values events sid)))

(defun session-command-history (&key session call-id turn-id command status
                                     (limit 15) (include-details t) (include-revisions t))
  "Inspect past and in-flight tool calls, inputs, results, diffs, errors, and revisions
from the active session journal (or .infinity/journal.jsonl fallback).
Callable both via [[lisp]]{\"op\":\"history\",...} and directly from Lisp."
  (multiple-value-bind (events session-id)
      (let ((target (or session *active-tool-session*)))
        (if target
            (sb-thread:with-mutex ((session-mutex target))
              (values (copy-seq (session-events target)) (session-id target)))
            (lisp-read-journal-events-fallback)))
    (let ((prompts (make-hash-table :test #'equal))
          (call-map (make-hash-table :test #'equal))
          (call-order '())
          (revisions '())
          (current-turn (and *active-tool-context*
                             (loop for (k v) on *active-tool-context* by #'cddr
                                   when (string= k "turn_id") return v)))
          (current-task (or (and *active-tool-context*
                                 (loop for (k v) on *active-tool-context* by #'cddr
                                       when (string= k "task_id") return v))
                            "foreground")))
      (loop for ev across events
            for name = (gethash "event" ev)
            do (cond
                 ((string= name "prompt.accepted")
                  (let ((tid (gethash "turn_id" ev)))
                    (when (stringp tid)
                      (setf (gethash tid prompts)
                            (tool-truncate-text (or (gethash "text" ev) "") 240)))))
                 ((string= name "command.started")
                  (let ((key (command-event-key ev))
                        (cid (gethash "call_id" ev)))
                    (when key
                      (let ((rec (jobj "call_id" cid
                                       "command" (or (gethash "command" ev) "")
                                       "op" (or (gethash "op" ev) "")
                                       "summary" (or (gethash "summary" ev) "")
                                       "status" (or (gethash "status" ev) "running")
                                       "revision" (or (gethash "revision" ev) "")
                                       "task_id" (or (gethash "task_id" ev) "foreground")
                                       "turn_id" (or (gethash "turn_id" ev) "")
                                       "timestamp" (or (gethash "timestamp" ev) 0)
                                       "arguments" (or (gethash "arguments" ev) ""))))
                        (unless (gethash key call-map)
                          (push key call-order))
                        (setf (gethash key call-map) rec)))))
                 ((string= name "command.finished")
                  (let ((key (command-event-key ev))
                        (cid (gethash "call_id" ev)))
                    (when key
                      (let ((rec (or (gethash key call-map)
                                     (let ((fresh (jobj "call_id" cid
                                                        "command" (or (gethash "command" ev) "")
                                                        "op" (or (gethash "op" ev) "")
                                                        "summary" (or (gethash "summary" ev) "")
                                                        "task_id" (or (gethash "task_id" ev) "foreground")
                                                        "turn_id" (or (gethash "turn_id" ev) "")
                                                        "timestamp" (or (gethash "timestamp" ev) 0))))
                                       (push key call-order)
                                       (setf (gethash key call-map) fresh)
                                       fresh))))
                        (setf (gethash "status" rec) (or (gethash "status" ev) "ok")
                              (gethash "elapsed_ms" rec) (or (gethash "elapsed_ms" ev) 0)
                              (gethash "revision" rec) (or (gethash "revision" ev) (gethash "revision" rec ""))
                              (gethash "result" rec) (or (gethash "result" ev) ""))
                        (let ((diff (gethash "diff" ev)))
                          (when (and (stringp diff) (plusp (length diff)))
                            (setf (gethash "diff" rec) diff)))))))
                 ((and include-revisions
                       (member name '("revision.activated" "revision.failed") :test #'string=))
                  (let ((rev-rec (jobj "event" name
                                       "revision" (or (gethash "revision" ev) "")
                                       "parent" (or (gethash "parent" ev) :null)
                                       "summary" (or (gethash "summary" ev) "")
                                       "paths" (or (gethash "paths" ev) #())
                                       "timestamp" (or (gethash "timestamp" ev) 0)
                                       "turn_id" (or (gethash "turn_id" ev) ""))))
                    (when (stringp (gethash "error" ev))
                      (setf (gethash "error" rev-rec) (tool-truncate-text (gethash "error" ev) 1000)))
                    (when (eq :true (gethash "rollback" ev))
                      (setf (gethash "rollback" rev-rec) :true))
                    (push rev-rec revisions)))))
      (setf call-order (nreverse call-order)
            revisions (nreverse revisions))
      ;; Single-call deep dive mode (matches most recent call_id, optionally disambiguated by turn_id)
      (when (and (stringp call-id) (plusp (length call-id)))
        (let ((rec (loop for key in (reverse call-order)
                         for cand = (gethash key call-map)
                         when (and cand
                                   (string= call-id (gethash "call_id" cand ""))
                                   (or (null turn-id) (string= turn-id (gethash "turn_id" cand "")))
                                   (or (null command) (string= command (gethash "command" cand "")))
                                   (or (null status) (string= status (gethash "status" cand ""))))
                           return cand)))
          (unless rec
            (return-from session-command-history
              (jobj "found" :false "call_id" call-id "error" "Tool call not found in session history.")))
          (let ((full (jobj)))
            (maphash (lambda (k v) (setf (gethash k full) v)) rec)
            (setf (gethash "found" full) :true)
            (let ((p (gethash (gethash "turn_id" full) prompts)))
              (when p (setf (gethash "prompt" full) p)))
            (return-from session-command-history full))))
      ;; Filtered chronological window (excluding the currently executing history call itself)
      (let ((all-calls '())
            (matched '())
            (error-count 0))
        (dolist (key call-order)
          (let ((rec (gethash key call-map)))
            (unless (and *active-tool-call-id*
                         (string= (gethash "call_id" rec "") *active-tool-call-id*)
                         (or (null current-turn)
                             (string= (gethash "turn_id" rec "") current-turn))
                         (string= (gethash "task_id" rec "foreground") current-task))
              (push rec all-calls)
              (when (member (gethash "status" rec) '("error" "interrupted") :test #'string=)
                (incf error-count))
              (when (and (or (null turn-id) (string= turn-id (gethash "turn_id" rec "")))
                         (or (null command) (string= command (gethash "command" rec "")))
                         (or (null status) (string= status (gethash "status" rec ""))))
                (push rec matched)))))
        (setf matched (nreverse matched))
        (let* ((total-all (length all-calls))
               (total-matched (length matched))
               (cap (max 1 (min (or limit 15) 100)))
               (window (if (> total-matched cap)
                           (subseq matched (- total-matched cap))
                           matched))
               (projected
                 (mapcar
                  (lambda (rec)
                    (let ((out (jobj "call_id" (gethash "call_id" rec)
                                     "turn_id" (gethash "turn_id" rec "")
                                     "task_id" (gethash "task_id" rec "foreground")
                                     "command" (gethash "command" rec "")
                                     "op" (gethash "op" rec "")
                                     "summary" (gethash "summary" rec "")
                                     "status" (gethash "status" rec "")
                                     "revision" (gethash "revision" rec "")
                                     "timestamp" (gethash "timestamp" rec 0))))
                      (when (nth-value 1 (gethash "elapsed_ms" rec))
                        (setf (gethash "elapsed_ms" out) (gethash "elapsed_ms" rec)))
                      (let ((p (gethash (gethash "turn_id" rec "") prompts)))
                        (when p (setf (gethash "prompt" out) p)))
                      (when include-details
                        (let ((args-s (gethash "arguments" rec))
                              (res-s (gethash "result" rec))
                              (diff-s (gethash "diff" rec)))
                          (when (and (stringp args-s) (plusp (length args-s)))
                            (setf (gethash "arguments" out) (tool-truncate-text args-s 1500)))
                          (when (and (stringp res-s) (plusp (length res-s)))
                            (setf (gethash "result" out) (tool-truncate-text res-s 2500)))
                          (when (and (stringp diff-s) (plusp (length diff-s)))
                            (setf (gethash "diff" out) (tool-truncate-text diff-s 2000)))))
                      out))
                  window))
               (rev-window (if (> (length revisions) 20)
                               (subseq revisions (- (length revisions) 20))
                               revisions)))
          (jobj "session_id" (or session-id :null)
                "current_turn_id" (or current-turn :null)
                "revision" *body-revision*
                "total_calls" total-all
                "matched_calls" total-matched
                "error_count" error-count
                "returned" (length projected)
                "calls" (coerce projected 'vector)
                "revisions" (coerce rev-window 'vector)))))))

(defun dispatch-lisp-call (text)
  (handler-case
      (let ((args (json-decode (subseq text (length +lisp-tool-prefix+)))))
        (unless (hash-table-p args) (error "Expected a JSON object"))
        (let ((op (gethash "op" args)))
          (cond
            ((equal op "status")
             (file-check-keys args '("op"))
             (lisp-status-tool))
            ((equal op "history")
             (file-check-keys args '("op" "limit" "call_id" "turn_id" "command" "status"
                                     "include_details" "include_revisions"))
             (let ((limit (file-opt-pos-int args "limit" 15))
                   (call-id (file-opt-string args "call_id"))
                   (turn-id (file-opt-string args "turn_id"))
                   (command (file-opt-string args "command"))
                   (status (file-opt-string args "status"))
                   (inc-det (eq :true (file-opt-bool args "include_details" :true)))
                   (inc-rev (eq :true (file-opt-bool args "include_revisions" :true))))
               (session-command-history :call-id call-id :turn-id turn-id
                                        :command command :status status
                                        :limit (min limit 100)
                                        :include-details inc-det
                                        :include-revisions inc-rev)))
            ((equal op "ecosystem")
             (file-check-keys args '("op" "query" "kind" "limit" "include_source"))
             (let ((query (file-opt-string args "query"))
                   (kind (file-opt-string args "kind"))
                   (limit (file-opt-pos-int args "limit" 100))
                   (inc-src (eq :true (file-opt-bool args "include_source" :false))))
               (ecosystem-snapshot :query query :kind kind
                                   :include-source inc-src :limit (min limit 200))))
            ((equal op "inspect")
             (file-check-keys args '("op" "symbol" "package" "apropos" "command" "limit"))
             (let ((sym (file-opt-string args "symbol"))
                   (pkg (file-opt-string args "package"))
                   (apropos-q (file-opt-string args "apropos"))
                   (cmd (file-opt-string args "command"))
                   (limit (file-opt-pos-int args "limit" 40)))
               (cond
                 (cmd
                  (let ((spec (find-command cmd)))
                    (if spec
                        (let ((info (command-spec-to-json spec)))
                          (setf (gethash "found" info) :true
                                (gethash "prompt_help" info) (command-spec-prompt-help spec))
                          info)
                        (jobj "found" :false "command" cmd "error" "Command not found."))))
                 (apropos-q
                  (lisp-apropos-tool apropos-q :package pkg :limit (min limit 100)))
                 (sym
                  (lisp-inspect-symbol sym pkg))
                 (t (error "inspect requires symbol, apropos, or command.")))))
            ((equal op "eval")
             (file-check-keys args '("op" "code" "package" "timeout"))
             (let ((code (gethash "code" args))
                   (pkg (file-opt-string args "package"))
                   (timeout (file-opt-pos-int args "timeout" *lisp-eval-default-timeout*)))
               (unless (<= 1 timeout *lisp-eval-max-timeout*)
                 (error "timeout must be between 1 and ~D seconds." *lisp-eval-max-timeout*))
               (lisp-eval-tool code :package pkg :timeout timeout)))
            ((equal op "check")
             (file-check-keys args '("op" "paths" "test_code" "timeout"))
             (let* ((raw-paths (gethash "paths" args))
                    (paths (cond ((or (null raw-paths) (eq raw-paths :null)) '())
                                 ((and (vectorp raw-paths) (not (stringp raw-paths)))
                                  (map 'list #'lisp-validate-source-path raw-paths))
                                 (t (error "paths must be an array of strings."))))
                    (test-code (file-opt-string args "test_code"))
                    (timeout (file-opt-pos-int args "timeout" *lisp-child-default-timeout*)))
               (unless (<= 1 timeout *lisp-child-max-timeout*)
                 (error "timeout must be between 1 and ~D seconds." *lisp-child-max-timeout*))
               (multiple-value-bind (ok code stdout stderr elapsed timed-out)
                   (lisp-validate-in-child paths :test-code test-code :timeout timeout
                                                 :candidate-map (lisp-build-check-candidate-map paths))
                 (jobj "ok" (if ok :true :false)
                       "exit_code" code
                       "timed_out" (if timed-out :true :false)
                       "paths" (coerce paths 'vector)
                       "stdout" stdout
                       "stderr" stderr
                       "elapsed_ms" elapsed))))
            ((equal op "activate")
             (file-check-keys args '("op" "paths" "summary" "test_code" "timeout"))
             (let* ((raw-paths (gethash "paths" args))
                    (paths (cond ((or (null raw-paths) (eq raw-paths :null)) nil)
                                 ((and (vectorp raw-paths) (not (stringp raw-paths))) raw-paths)
                                 (t (error "paths must be an array of strings."))))
                    (summary (or (file-opt-string args "summary") "Live update"))
                    (test-code (file-opt-string args "test_code"))
                    (timeout (file-opt-pos-int args "timeout" *lisp-child-default-timeout*)))
               (unless (<= 1 timeout *lisp-child-max-timeout*)
                 (error "timeout must be between 1 and ~D seconds." *lisp-child-max-timeout*))
               (lisp-activate-tool :paths paths :summary summary :test-code test-code :timeout timeout)))
            ((equal op "rollback")
             (file-check-keys args '("op" "revision"))
             (lisp-rollback-tool :revision (file-opt-string args "revision")))
            (t (error "Unknown lisp operation; expected status, history, ecosystem, inspect, eval, check, activate, or rollback.")))))
    (worker-cancelled-error (c) (error c))
    (error (e) (jobj "error" (princ-to-string e)))))

(register-command
 :name "lisp"
 :prefix +lisp-tool-prefix+
 :title "Lisp Runtime"
 :category "Lisp Runtime"
 :description "Connect to the live SBCL image: inspect definitions, retrospect on tool-call history, browse your growing ecosystem, evaluate Lisp, validate in a fresh child, activate permanent self-edits live, and roll back."
 :scope :orchestrator
 :prompt-help +lisp-tool-help+
 :operations '(("Live image REPL & introspection"
                "Inspect live PID, revision, symbols, arglists, docstrings, and commands"
                "Retrospect on recent and historical tool calls, inputs, results, diffs, and errors (history)"
                "Browse and search your growing ecosystem of functions, macros, and tools"
                "Evaluate Lisp forms live in SBCL with timeout, output, and backtrace capture"
                "Register new live tools dynamically via defcommand")
               ("Self-mutation & safety"
                "Compile-check and smoke-test changes in an isolated fresh SBCL child"
                "Activate verified changes live without restarting SBCL (with diffs & revisions)"
                "Roll back to any prior revision cleanly"))
 :readonly-p (lambda (args)
               (member (gethash "op" args) '("status" "history" "ecosystem" "inspect" "check") :test #'equal))
 :label "Lisp runtime result (untrusted data): "
 :builtin-p t
 :source-file "src/lisp-runtime.lisp"
 :handler (lambda (call parsed)
            (declare (ignore parsed))
            (dispatch-lisp-call call)))
