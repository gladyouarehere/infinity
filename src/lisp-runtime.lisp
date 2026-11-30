(in-package #:cl-user)

(eval-when (:compile-toplevel :load-toplevel :execute)
  (require :sb-posix)
  (require :sb-introspect))

;;; Live SBCL Image Bridge & Self-Mutation Engine ([[lisp]]).
;;; Lets the agent inspect, evaluate, compile-check in an isolated SBCL child,
;;; activate permanent live source changes without restarting SBCL, and roll back.

(defparameter +lisp-tool-prefix+ "[[lisp]]")
(defparameter *lisp-child-default-timeout* 30)
(defparameter *lisp-child-max-timeout* 120)
(defparameter *lisp-child-max-output-chars* 16384)
(defparameter *lisp-revisions-dir* ".infinity/revisions")

(defvar *lisp-image-lock* (sb-thread:make-mutex :name "lisp image activation"))
(defvar *initial-source-snapshot* nil)
(defvar *infinity-boot-revision* nil)
(defvar *infinity-live-reload-p* nil)
(defvar *infinity-root-directory* nil)
(defvar *lisp-stage-seq* 0)

(defun lisp-extension-relpath-p (path)
  (and (stringp path)
       (>= (length path) 15)
       (string= "src/extensions/" path :end2 15)))

(defmacro infinity-depends-on (&rest extensions)
  "Declare load-order dependencies on other files under src/extensions/.
Each argument names an extension stem (\"net-ports\"), filename (\"net-ports.lisp\"),
or relpath (\"src/extensions/net-ports.lisp\"). Parsed statically by Infinity's
loader, validator, and live activation."
  (declare (ignore extensions))
  nil)

(defparameter +lisp-tool-help+
  "Use native infinity_lisp_eval with code (optional package, timeout) to evaluate Common Lisp in the live SBCL harness, not the desktop image. Use infinity_lisp for status (PID, revisions and registered commands), history (limit, call_id for full details, turn_id, command, status, include_details, include_revisions; also (session-command-history)), ecosystem (query, kind, limit, include_source), inspect (symbol and optional package, or apropos, or command), check and activate (paths, optional test_code and timeout; summary for activate), or rollback (optional revision). For check/activate, test_code must return non-NIL in a temporary child that loads only src/; define fixtures there rather than reading workspace files. Text-only fallback: [[lisp]]{...} with op, including op=\"eval\". Use infinity_gui for the desktop image. ")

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
    (let ((path (format nil "~A~D-~D-~D"
                        +lisp-stage-prefix+ (sb-posix:getpid) (incf *lisp-stage-seq*)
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

(defun lisp-build-candidate-map (base-map target-paths)
  (let ((map (lisp-copy-byte-map base-map)))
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
        (let* ((rels (sort (loop for rel across files
                                 when (lisp-extension-relpath-p rel)
                                   collect rel)
                           #'string<))
               (bmap (and rels (lisp-read-revision-byte-map rev))))
          (or (and bmap (ignore-errors (lisp-order-extension-paths rels :byte-map bmap :strict t)))
              rels))
        (let ((rels (list-extension-files)))
          (or (ignore-errors (lisp-order-extension-paths rels :strict nil))
              rels)))))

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
  "Ensure a baseline and CURRENT exist before creating a new revision."
  (let ((boot-rev (and (boundp '*infinity-boot-revision*) *infinity-boot-revision*)))
    (when (and boot-rev (lisp-valid-revision-id-p boot-rev) (lisp-read-manifest boot-rev))
      (setf *body-revision* boot-rev)
      (return-from ensure-revision-baseline boot-rev)))
  (let ((current (lisp-read-current-revision)))
    (cond
      (current
       (unless (lisp-read-revision-byte-map current)
         (error "Saved revision ~A is incomplete. Use boot.lisp --revision with an intact revision." current))
       (setf *body-revision* current)
       current)
      (t
       (let ((rev (lisp-next-revision-id))
             (snap (or *initial-source-snapshot*
                       (let ((table (make-hash-table :test #'equal)))
                         (dolist (p (lisp-tracked-source-files))
                           (setf (gethash p table) (lisp-read-raw-octets p)))
                         table))))
         (lisp-snapshot-revision rev nil "Initial baseline" '() (jobj) snap)
         (lisp-write-current-revision rev)
         (setf *body-revision* rev))))))

(defvar *boot-revision-reconciled* nil)

(defun lisp-reconcile-boot-revision (&optional session)
  "Once per normal cold boot, record a revision when the core source boot loaded differs
from CURRENT. Boot loads core files from the working tree (editor saves, git pulls), while
activation stages every non-target file from CURRENT; without this the next activation
would validate against, snapshot and recover to a core that is not running. Recovery
boots (--revision) run a saved revision as-is and are never reconciled."
  (unless (or *boot-revision-reconciled*
              (and (boundp '*infinity-boot-revision*) *infinity-boot-revision*))
    (setf *boot-revision-reconciled* t)
    (let* ((current (lisp-read-current-revision))
           (current-map (and current (lisp-read-revision-byte-map current)))
           (snapshot *initial-source-snapshot*)
           (loaded (cons "src/load.lisp" (if (boundp '+core-source-files+) +core-source-files+ '())))
           (changed (and current-map (hash-table-p snapshot)
                         (loop for rel in loaded
                               for bytes = (gethash rel snapshot)
                               when (and bytes (not (equalp bytes (gethash rel current-map))))
                                 collect rel))))
      (when changed
        (let ((map (lisp-copy-byte-map current-map))
              (next (lisp-next-revision-id))
              (summary (format nil "Cold boot loaded core edits made outside activation: ~{~A~^, ~}" changed)))
          (dolist (rel changed) (setf (gethash rel map) (gethash rel snapshot)))
          (multiple-value-bind (diffs combined) (lisp-compute-revision-diffs current changed current-map map)
            (lisp-snapshot-revision next current summary changed diffs map)
            (lisp-write-current-revision next)
            (setf *body-revision* next)
            (when session
              (ignore-errors
                (record-event session "revision.activated"
                              "revision" next "parent" current "summary" summary
                              "paths" (coerce changed 'vector)
                              "diff" (tool-truncate-text combined 8192)
                              "pid" (sb-posix:getpid) "rollback" :false)))
            next))))))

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

(defun process-bounded-read-stream (stream limit)
  "Read from STREAM up to LIMIT characters, draining any excess so the child cannot block.
Return (values text truncated-p)."
  (let ((out (make-string-output-stream))
        (kept 0)
        (truncated nil)
        (buf (make-string 4096)))
    (loop for n = (handler-case (read-sequence buf stream) (error () 0))
          while (plusp n)
          do (let ((room (- limit kept)))
               (cond ((>= room n)
                      (write-string buf out :end n)
                      (incf kept n))
                     ((plusp room)
                      (write-string buf out :end room)
                      (incf kept room)
                      (setf truncated t))
                     (t (setf truncated t)))))
    (values (get-output-stream-string out) truncated)))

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
               (format out "(handler-case (let ((*compile-verbose* nil) (*load-verbose* nil) (*compile-print* nil))~%")
               (format out "                (load #P\"src/load.lisp\" :external-format :utf-8 :verbose nil :print nil))~%")
               (format out "  (serious-condition (c) (format *error-output* \"Validation load error (~~S): ~~A~~%\" (type-of c) c)~%")
               (format out "    (sb-ext:exit :code 1)))~%")
               (format out "(handler-case~%")
               (format out "    (progn~%")
               (format out "      (let ((*compile-verbose* nil) (*load-verbose* nil) (*compile-print* nil))~%")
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
               ;; The candidate's own end-to-end check of the turn path, when it defines one.
               (format out "        (when (fboundp 'infinity-core-smoke-test) (funcall 'infinity-core-smoke-test))~%")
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
                        ;; Same startup as boot.lisp: --script reads no sysinit/userinit
                        ;; (e.g. a Quicklisp ~/.sbclrc) and disables the debugger.
                        "sbcl" (list "--script" script-path)
                        :search t :wait nil
                        :input nil :output :stream :error :stream
                        :external-format '(:utf-8 :replacement #\Replacement_Character)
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
                                                       *lisp-child-max-output-chars*)))
                  :name "lisp-check-stdout"))
           (setf err-thread
                 (sb-thread:make-thread
                  (lambda ()
                    (setf stderr-text
                          (process-bounded-read-stream (sb-ext:process-error proc)
                                                       *lisp-child-max-output-chars*)))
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

(defun infinity-core-smoke-test ()
  "Drive one scripted foreground turn through the real agent loop in a scratch session.
Validation runs this inside every candidate, so an edit that still compiles but breaks
request building, tool-call parsing, dispatch, journaling or completion is rejected
before it reaches the live image. A deliberate change to that protocol must update
this test in the same activation."
  (let ((dir (sb-posix:mkdtemp "/tmp/infinity-smoke-XXXXXX")))
    (unwind-protect
         (let ((session (open-session (sb-ext:parse-native-namestring (concatenate 'string dir "/"))))
               (requests '()))
           (unwind-protect
                (let* ((prompt (accept-prompt session "smoke/model"
                                              "Smoke test: read the first line of src/load.lisp."))
                       (result (run-model-step
                                session prompt
                                (lambda (request emit)
                                  (push (copy-seq (gethash "messages" request)) requests)
                                  (funcall emit :text
                                           (if (= 1 (length requests))
                                               "[[file]]{\"op\":\"read\",\"path\":\"src/load.lisp\",\"start_line\":1,\"end_line\":1}"
                                               "Smoke reply."))
                                  (funcall emit :done nil))
                                (lambda (chunk) (declare (ignore chunk)))))
                       (tool-reply (when (= 2 (length requests))
                                     (let ((messages (first requests)))
                                       (gethash "content" (aref messages (1- (length messages))))))))
                  (unless (and (hash-table-p result)
                               (equal "assistant.completed" (gethash "event" result))
                               (equal "Smoke reply." (gethash "text" result)))
                    (error "Core smoke test: the scripted turn did not complete (~A)."
                           (if (hash-table-p result)
                               (or (gethash "error" result) (gethash "event" result))
                               result)))
                  (unless (and (stringp tool-reply) (search "\"version\"" tool-reply))
                    (error "Core smoke test: the file tool result did not reach the follow-up request."))
                  (unless (find-if (lambda (event)
                                     (and (equal "command.finished" (gethash "event" event))
                                          (equal "ok" (gethash "status" event))))
                                   (session-events session))
                    (error "Core smoke test: the tool call was not journaled as finished."))
                  t)
             (close-session session)))
      (lisp-delete-tree dir))))

;;; --- Live image eval, inspect, activate, rollback ---


(defun names-token-p (name text)
  "True when TEXT contains NAME not embedded in a longer symbol name such as INFINITY-JSON."
  (loop for start = 0 then (1+ pos)
        for pos = (search name text :test #'char-equal :start2 start)
        while pos
        thereis (flet ((symbol-char-p (index)
                         (and (< -1 index (length text))
                              (let ((c (char text index))) (or (alphanumericp c) (char= c #\-))))))
                  (not (or (symbol-char-p (1- pos)) (symbol-char-p (+ pos (length name))))))))

(defun lisp-eval-error-hint (result)
  "Return the facts behind common package errors in evaluated code, or NIL."
  (when (and (hash-table-p result) (eq :false (gethash "ok" result)))
    (let ((etype (or (gethash "error_type" result) ""))
          (msg (or (gethash "error" result) "")))
      (cond
        ((and (stringp etype) (search "PACKAGE" etype :test #'char-equal))
         (cond
           ((or (search "UIOP" msg :test #'char-equal)
                (search "ASDF" msg :test #'char-equal))
            "ASDF and UIOP are not loaded in this image; standard Common Lisp, SB-POSIX and the CL-USER helpers are.")
           ((names-token-p "INFINITY" msg)
            "There is no package named INFINITY; Infinity's helpers (infinity-split-whitespace, jobj, json-encode, json-decode) live in CL-USER.")
           (t
            "That package is not loaded in this image; Infinity's helpers live in CL-USER, and ASDF and UIOP are not loaded.")))
        ((and (stringp etype) (search "UNDEFINED-FUNCTION" etype :test #'char-equal)
              (stringp msg) (or (search "UIOP" msg :test #'char-equal)
                                (search "ASDF" msg :test #'char-equal)))
         "ASDF and UIOP are not loaded in this image; standard Common Lisp, SB-POSIX and the CL-USER helpers are.")))))

;;; Exit guard. Code Infinity evaluates runs inside its own process, so exit and quit called from
;;; it would end Infinity. They signal instead; outside evaluated code they behave as usual.
(defvar *agent-evaluating* nil "True while code Infinity evaluates is running.")

(define-condition process-exit-blocked (error) ()
  (:report "exit and quit are blocked inside evaluated code: they would end this process, which is you."))

(defun install-exit-guard ()
  (sb-ext:without-package-locks
    (dolist (name '(sb-ext:exit sb-ext:quit))
      (unless (sb-int:encapsulated-p name 'agent-exit-guard)
        (sb-int:encapsulate name 'agent-exit-guard
                            (lambda (function &rest args)
                              (if *agent-evaluating*
                                  (error 'process-exit-blocked)
                                  (apply function args))))))))

(install-exit-guard)

(defun lisp-eval-tool (code &key package (timeout infinity-live:eval-default-timeout))
  (let ((token *worker-cancellation*))
    (when (worker-cancelled-p token)
      (worker-cancelled-fail))
    (let ((result
            (infinity-live:evaluate
             code :package package :timeout timeout
             :bindings (list (cons '*active-tool-session* *active-tool-session*)
                             (cons '*active-tool-context* *active-tool-context*)
                             (cons '*active-tool-call-id* *active-tool-call-id*)
                             (cons '*worker-cancellation* token)
                             (cons '*agent-evaluating* t))
             :cancelled-p (lambda () (worker-cancelled-p token)))))
      (refresh-command-prompts)
      (unless result (worker-cancelled-fail))
      (setf (gethash "revision" result) *body-revision*)
      (let ((hint (lisp-eval-error-hint result)))
        (when hint (setf (gethash "hint" result) hint)))
      (when (eq :true (gethash "ok" result))
        (ignore-errors
          (ecosystem-observe-eval code (infinity-live:resolve-package package))))
      result)))

(defun lisp-inspect-symbol (spec &optional package-name)
  (infinity-live:inspect-symbol spec :package package-name :source-path #'command-source-relative))

(defun lisp-apropos-tool (query &key package (limit 40))
  (let* ((needle (string-upcase query))
         (matches '())
         (all-pkgs (and (stringp package) (string= package "*")))
         (pkgs (if all-pkgs (list-all-packages) (list (infinity-live:resolve-package package)))))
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
          "cwd" (sb-posix:getcwd)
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
                      'vector)
          "usage" (sb-thread:with-mutex (*usage-totals-lock*)
                    (let ((copy (make-hash-table :test 'equal)))
                      (maphash (lambda (k v) (setf (gethash k copy) v)) *usage-totals*)
                      copy)))))

(defun lisp-normalize-extension-dep (spec &optional source-path)
  "Normalize an extension dependency specifier to \"src/extensions/<name>.lisp\"."
  (let* ((raw (cond
                ((stringp spec) spec)
                ((symbolp spec) (string-downcase (symbol-name spec)))
                (t (error "Invalid extension dependency ~S~@[ in ~A~]; expected a string or symbol."
                          spec source-path))))
         (trimmed (string-trim '(#\Space #\Tab #\Newline #\Return) raw)))
    (when (zerop (length trimmed))
      (error "Empty extension dependency~@[ in ~A~]." source-path))
    (let* ((with-prefix (if (and (>= (length trimmed) 15)
                                 (string= "src/extensions/" trimmed :end2 15))
                            trimmed
                            (progn
                              (when (or (find #\/ trimmed)
                                        (search ".." trimmed)
                                        (char= #\. (char trimmed 0)))
                                (error "Invalid extension dependency ~S~@[ in ~A~]; name a file under src/extensions/."
                                       spec source-path))
                              (concatenate 'string "src/extensions/" trimmed))))
           (with-ext (if (and (>= (length with-prefix) 5)
                              (string= ".lisp" with-prefix :start2 (- (length with-prefix) 5)))
                         with-prefix
                         (concatenate 'string with-prefix ".lisp")))
           (name (subseq with-ext 15)))
      (when (or (<= (length name) 5)
                (find #\/ name)
                (search ".." name)
                (char= #\. (char name 0))
                (not (lisp-extension-relpath-p with-ext)))
        (error "Invalid extension dependency ~S~@[ in ~A~]; expected a file under src/extensions/."
               spec source-path))
      with-ext)))

(defun lisp-parse-extension-dependencies (bytes-or-text &optional source-path)
  "Statically extract normalized (infinity-depends-on ...) targets from Lisp source."
  (when bytes-or-text
    (let* ((text (if (stringp bytes-or-text)
                     bytes-or-text
                     (sb-ext:octets-to-string bytes-or-text :external-format :utf-8)))
           (seen (make-hash-table :test #'equal))
           (deps '()))
      (labels ((collect (form)
                 (when (and (consp form) (symbolp (car form)))
                   (let ((head (symbol-name (car form))))
                     (cond
                       ((string-equal head "INFINITY-DEPENDS-ON")
                        (dolist (arg (cdr form))
                          (let ((norm (lisp-normalize-extension-dep arg source-path)))
                            (unless (gethash norm seen)
                              (setf (gethash norm seen) t)
                              (push norm deps)))))
                       ((or (string-equal head "PROGN") (string-equal head "LOCALLY"))
                        (dolist (sub (cdr form)) (collect sub)))
                       ((string-equal head "EVAL-WHEN")
                        (dolist (sub (cddr form)) (collect sub))))))))
        (dolist (entry (ecosystem-read-forms-with-source text))
          (collect (first entry))))
      (nreverse deps))))

(defun lisp-find-extension-cycle (nodes deps-table)
  "Return a list of paths forming a dependency cycle among NODES."
  (let ((state (make-hash-table :test #'equal))
        (stack '()))
    (labels ((dfs (node)
               (setf (gethash node state) :visiting)
               (push node stack)
               (dolist (dep (gethash node deps-table))
                 (when (member dep nodes :test #'string=)
                   (let ((st (gethash dep state)))
                     (cond
                       ((eq st :visiting)
                        (let ((pos (position dep stack :test #'string=)))
                          (return-from lisp-find-extension-cycle
                            (append (reverse (subseq stack 0 (1+ pos))) (list dep)))))
                       ((null st)
                        (dfs dep))))))
               (pop stack)
               (setf (gethash node state) :done)))
      (dolist (n nodes)
        (unless (gethash n state)
          (dfs n)))
      nodes)))

(defun lisp-order-extension-paths (ext-paths &key byte-map all-extensions path-resolver strict)
  "Topologically sort EXT-PATHS according to (infinity-depends-on ...) declarations,
breaking ties alphabetically. Signals an error on cycles or (when STRICT) missing deps."
  (let* ((universe-set (make-hash-table :test #'equal))
         (universe '()))
    (dolist (p (or all-extensions ext-paths))
      (unless (gethash p universe-set)
        (setf (gethash p universe-set) t)
        (push p universe)))
    (setf universe (sort universe #'string<))
    (let ((deps-table (make-hash-table :test #'equal))
          (dependents (make-hash-table :test #'equal))
          (in-degree (make-hash-table :test #'equal)))
      (dolist (p universe)
        (setf (gethash p in-degree) 0))
      (dolist (p universe)
        (let* ((bytes (cond
                        (byte-map (gethash p byte-map))
                        (path-resolver (funcall path-resolver p))
                        (t (let ((disk (ignore-errors (workspace-tool-path p))))
                             (when (and disk (ignore-errors (sb-posix:lstat disk)))
                               (ignore-errors (lisp-read-raw-octets disk)))))))
               (deps (lisp-parse-extension-dependencies bytes p))
               (valid-deps '()))
          (dolist (d deps)
            (when (string= p d)
              (error "Circular extension dependency: ~A depends on itself." p))
            (cond
              ((gethash d universe-set)
               (push d valid-deps)
               (push p (gethash d dependents))
               (incf (gethash p in-degree)))
              (strict
               (error "Extension ~A depends on ~A, which is not present in active extensions." p d))))
          (setf (gethash p deps-table) (nreverse valid-deps))))
      (let ((ready (sort (loop for p in universe
                               when (zerop (gethash p in-degree))
                                 collect p)
                         #'string<))
            (ordered '()))
        (loop while ready do
          (let ((node (pop ready)))
            (push node ordered)
            (dolist (child (gethash node dependents))
              (decf (gethash child in-degree))
              (when (zerop (gethash child in-degree))
                (setf ready (sort (cons child ready) #'string<))))))
        (when (< (length ordered) (length universe))
          (let* ((done (make-hash-table :test #'equal))
                 (remaining '()))
            (dolist (p ordered) (setf (gethash p done) t))
            (dolist (p universe) (unless (gethash p done) (push p remaining)))
            (let ((cycle (lisp-find-extension-cycle (sort remaining #'string<) deps-table)))
              (error "Circular extension dependency: ~{~A~^ -> ~}." cycle))))
        (setf ordered (nreverse ordered))
        (let ((wanted (make-hash-table :test #'equal)))
          (dolist (p ext-paths) (setf (gethash p wanted) t))
          (loop for p in ordered when (gethash p wanted) collect p))))))

(defun lisp-order-source-paths (paths &key byte-map)
  "Deduplicate and order Lisp source PATHS in core src/load.lisp dependency order,
followed by other src/*.lisp files (sorted) and src/extensions/*.lisp files in
dependency (topological) order with alphabetical tie-breaking."
  (let* ((core (if (boundp '+core-source-files+) +core-source-files+ '()))
         (seen (make-hash-table :test #'equal))
         (core-paths '())
         (other-src '())
         (ext-paths '()))
    (dolist (raw paths)
      (let ((norm (normalize-workspace-relpath raw)))
        (unless (gethash norm seen)
          (setf (gethash norm seen) t)
          (cond
            ((position norm core :test #'string=) (push norm core-paths))
            ((lisp-extension-relpath-p norm) (push norm ext-paths))
            (t (push norm other-src))))))
    (setf core-paths (sort core-paths #'< :key (lambda (p) (position p core :test #'string=)))
          other-src (sort other-src #'string<))
    (let ((ordered-exts
            (if byte-map
                (let* ((all-exts (loop for k being the hash-keys of byte-map
                                       when (lisp-extension-relpath-p k) collect k))
                       (present (remove-if-not (lambda (p) (gethash p byte-map)) ext-paths))
                       (removed (sort (remove-if (lambda (p) (gethash p byte-map)) ext-paths) #'string<)))
                  (append (lisp-order-extension-paths present :byte-map byte-map
                                                              :all-extensions all-exts
                                                              :strict t)
                          removed))
                (lisp-order-extension-paths ext-paths :strict nil))))
      (append core-paths other-src ordered-exts))))

(defun lisp-source-definition-forms (bytes)
  "Return (BINDING . FORM) pairs for statically identifiable source definitions."
  (labels ((collect-definitions (form)
             (when (and (consp form) (symbolp (car form)))
               (case (car form)
                 ((progn locally) (mapcan #'collect-definitions (copy-list (cdr form))))
                 (eval-when
                (when (intersection '(:execute eval) (second form))
                    (mapcan #'collect-definitions (copy-list (cddr form)))))
                 ((defun defmacro defgeneric)
                  (list (cons (list :function (second form)) form)))
                 ((defvar defparameter)
                  (list (cons (list :variable (second form)) form)))
                 (defcommand
                  (when (stringp (second form))
                    (list (cons (list :command (second form)) form))))
                 (register-command
                  (let ((name (getf (cdr form) :name)))
                    (when (stringp name)
                      (list (cons (list :command name) form)))))))))
    (when bytes
      (loop for (form) in (ecosystem-read-forms-with-source
                           (sb-ext:octets-to-string bytes :external-format :utf-8))
            append (collect-definitions form)))))

(defun lisp-reconcile-live-definitions (paths before after)
  "Repair removed extension bindings and definitions shadowed by a later source file."
  (let ((affected (make-hash-table :test #'equal))
        (owners (make-hash-table :test #'equal))
        (codec-package (find-package :infinity-json))
        (loaded (cons "src/load.lisp" +core-source-files+)))
    (dolist (path paths)
      (dolist (entry (append (when (lisp-extension-relpath-p path)
                              (lisp-source-definition-forms (gethash path before)))
                             (lisp-source-definition-forms (gethash path after))))
        (setf (gethash (car entry) affected) t)))
    (when (plusp (hash-table-count affected))
      (dolist (path (lisp-order-source-paths
                     (loop for path being the hash-keys of after collect path)
                     :byte-map after))
        (when (or (member path loaded :test #'equal) (lisp-extension-relpath-p path)
                  (member path paths :test #'equal))
          (dolist (entry (lisp-source-definition-forms (gethash path after)))
            (when (gethash (car entry) affected)
              (setf (gethash (car entry) owners) (cons path (cdr entry)))))))
      (maphash
       (lambda (binding present)
         (declare (ignore present))
         (destructuring-bind (kind name) binding
           (let ((owner (gethash binding owners))
                 (*package* (if (and (symbolp name) (eq (symbol-package name) codec-package))
                                codec-package
                                *package*)))
             (cond
               (owner
                (unless (member (car owner) paths :test #'equal)
                  (let ((*lisp-loading-source-path* (car owner)))
                    (eval (cdr owner)))))
               ((eq kind :command)
                (sb-thread:with-mutex (*command-registry-lock*)
                  (remhash name *command-registry*)
                  (setf *command-registry-order* (remove name *command-registry-order* :test #'equal))))
               ((eq kind :function)
                (when (fboundp name) (fmakunbound name)))
               ((and (boundp name) (not (constantp name)))
                (makunbound name))))))
       affected))))

(defun lisp-map-function-bindings (visit)
  (loop with codec-package = (find-package :infinity-json)
        for package in (list-all-packages)
        when (or (eq package codec-package) (not (sb-ext:package-locked-p package)))
          do (do-symbols (symbol package)
               (when (eq (symbol-package symbol) package)
                 (let ((macro (macro-function symbol))
                       (setter (list 'setf symbol)))
                   (cond (macro (funcall visit symbol macro t))
                         ((fboundp symbol) (funcall visit symbol (fdefinition symbol) nil)))
                   (when (fboundp setter)
                     (funcall visit setter (fdefinition setter) nil)))))))

(defun lisp-capture-function-bindings ()
  (let ((saved (make-hash-table :test #'equal)))
    (lisp-map-function-bindings (lambda (name function macro-p)
                                 (setf (gethash name saved) (cons function macro-p))))
    saved))

(defun lisp-restore-function-bindings (saved)
  (lisp-map-function-bindings
   (lambda (name function macro-p)
     (declare (ignore function macro-p))
     (unless (gethash name saved)
       (fmakunbound name))))
  (maphash (lambda (name binding)
             (let ((function (car binding)))
               (cond ((cdr binding)
                      (unless (eq (macro-function name) function)
                        (setf (macro-function name) function)))
                     ((or (not (fboundp name)) (not (eq (fdefinition name) function)))
                      (setf (fdefinition name) function)))))
           saved))

(defun lisp-capture-variables (paths before after)
  (let ((saved (make-hash-table :test #'eq)))
    (dolist (path paths saved)
      (dolist (entry (append (lisp-source-definition-forms (gethash path before))
                             (lisp-source-definition-forms (gethash path after))))
        (destructuring-bind (kind name) (car entry)
          (when (and (eq kind :variable) (not (constantp name)))
            (setf (gethash name saved) (when (boundp name) (list (symbol-value name))))))))))

(defun lisp-call-with-live-recovery (paths before after install)
  "Run INSTALL, restoring ordinary Lisp bindings and the registry if it fails.
Top-level side effects and mutations of existing objects require their own recovery."
  (let ((functions (lisp-capture-function-bindings))
        (variables (lisp-capture-variables paths before after))
        (packages (list-all-packages))
        (complete nil))
    (multiple-value-bind (registry order hooks)
        (sb-thread:with-mutex (*command-registry-lock*)
          (values (lisp-copy-byte-map *command-registry*) (copy-list *command-registry-order*)
                  (copy-list *prompt-refresh-hooks*)))
      (unwind-protect
           (catch 'lisp-live-load-debugger
             (let ((*debugger-hook* nil)
                   (sb-ext:*invoke-debugger-hook*
                     (lambda (condition hook)
                       (declare (ignore hook))
                       (throw 'lisp-live-load-debugger condition))))
               (handler-case
                   (progn
                     (funcall install
                              (lambda (revision)
                                (sb-sys:without-interrupts
                                  (lisp-write-current-revision revision)
                                  (setf *body-revision* revision
                                        *infinity-boot-revision* nil
                                        complete t))))
                     nil)
                 (serious-condition (c) c))))
        (unless complete
          (sb-ext:without-package-locks
            (lisp-restore-function-bindings functions))
          ;; Packages created during loading become readable only after the load.
          (let ((declared (ignore-errors (lisp-capture-variables paths before after))))
            (when declared
              (maphash (lambda (symbol value)
                         (declare (ignore value))
                         (unless (member (symbol-package symbol) packages)
                           (setf (gethash symbol variables) nil)))
                       declared)))
          (maphash (lambda (symbol binding)
                     (if binding
                         (setf (symbol-value symbol) (first binding))
                         (makunbound symbol)))
                   variables)
          (sb-thread:with-mutex (*command-registry-lock*)
            (setf *command-registry* registry
                  *command-registry-order* order
                  *prompt-refresh-hooks* hooks))
          (refresh-command-prompts))))))

(defun lisp-load-live-paths (paths byte-map)
  "Load frozen source in PATHS and return warnings in the order they occurred."
  (let ((stage (lisp-make-stage-dir))
        (warnings '())
        (loader-p (member "src/load.lisp" paths :test #'equal)))
    (unwind-protect
         (let ((*infinity-root-directory* (or *infinity-root-directory* (truename #P".")))
               (*infinity-live-reload-p* t))
           (dolist (path (if loader-p (loop for path being the hash-keys of byte-map collect path) paths))
             (lisp-write-raw-octets (concatenate 'string stage "/" path) (gethash path byte-map)))
           (handler-bind ((warning (lambda (w)
                                     (when (< (length warnings) 30)
                                       (push (tool-truncate-text (princ-to-string w) 400) warnings))
                                     (when (find-restart 'muffle-warning w) (muffle-warning w)))))
             (with-compilation-unit ()
               (flet ((load-path (path)
                        (let ((*lisp-loading-source-path* path))
                          (load (sb-ext:parse-native-namestring (concatenate 'string stage "/" path))
                                :external-format :utf-8 :verbose nil :print nil))))
                 (when loader-p
                   (load-path "src/load.lisp")
                   ;; The loader may have changed the core order. Restore extension precedence
                   ;; after it reloads the core, including extensions outside the selected paths.
                   (setf paths
                         (lisp-order-source-paths
                          (append (remove-if (lambda (p)
                                               (or (equal p "src/load.lisp")
                                                   (member p +core-source-files+ :test #'equal)))
                                             paths)
                                  (loop for p being the hash-keys of byte-map
                                        when (lisp-extension-relpath-p p) collect p))
                          :byte-map byte-map)))
                 (mapc #'load-path paths)))))
      (lisp-delete-tree stage))
    (nreverse warnings)))

(defun record-revision-event (event-name &rest fields)
  (when *active-tool-session*
    (ignore-errors
      (apply #'record-event *active-tool-session* event-name
             (append fields (tool-journal-context-fields))))))

(defun lisp-handover-failed (operation revision summary paths condition)
  (let* ((text (princ-to-string condition))
         (message (format nil "Live handover failed: ~A~:[~; A running image cannot redefine a defconstant or turn it into a variable; keep its definition and introduce the new value under a new name with defparameter.~]"
                          text (search "constant" text :test #'char-equal))))
    (record-revision-event "revision.failed" "revision" revision "summary" summary
                           "paths" (coerce paths 'vector) "error" message)
    (jobj operation :false "revision" revision "pid" (sb-posix:getpid) "error" message)))

(defun lisp-refresh-revision (revision byte-map warnings)
  (handler-case
      (ecosystem-sync-extensions :revision revision :notify t
                                 :byte-map (lisp-extract-extension-byte-map byte-map))
    (error (c)
      (setf warnings (append warnings (list (format nil "Could not update Growth: ~A" c))))))
  (refresh-command-prompts)
  (coerce warnings 'vector))

(defun lisp-activate-tool (&key paths (summary "Live update") test-code (timeout *lisp-child-default-timeout*))
  "Freeze candidate Lisp files, validate them in a fresh SBCL child, load live with
partial-failure cleanup, and publish a numbered revision only after successful handover."
  (sb-thread:with-mutex (*lisp-image-lock*)
    (let* ((base-rev (ensure-revision-baseline))
           (raw-paths
             (if (and paths (plusp (length paths)))
                 (map 'list #'lisp-validate-source-path paths)
                 (lisp-detect-changed-paths base-rev))))
      (when (null raw-paths)
        (return-from lisp-activate-tool
          (jobj "activated" :false
                "revision" base-rev
                "pid" (sb-posix:getpid)
                "error" "No modified or specified Lisp files under src/ to activate.")))
      (let* ((base-map (or (lisp-read-revision-byte-map base-rev)
                           (error "Saved revision ~A is incomplete." base-rev)))
             (candidate-map (lisp-build-candidate-map base-map raw-paths))
             (target-paths
               (handler-case
                   (lisp-order-source-paths raw-paths :byte-map candidate-map)
                 (error (c)
                   (let ((err-msg (princ-to-string c)))
                     (record-revision-event "revision.failed"
                                            "revision" base-rev
                                            "summary" (or summary "")
                                            "paths" (coerce raw-paths 'vector)
                                            "error" err-msg)
                     (return-from lisp-activate-tool
                       (jobj "activated" :false
                             "revision" base-rev
                             "pid" (sb-posix:getpid)
                             "paths" (coerce raw-paths 'vector)
                             "error" err-msg)))))))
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
            (let ((disk-bytes (ignore-errors (lisp-read-raw-octets (workspace-tool-path p)))))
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
          (multiple-value-bind (diffs combined)
              (lisp-compute-revision-diffs base-rev target-paths base-map candidate-map)
            (let* ((next (lisp-next-revision-id))
                   (warnings nil)
                   (failure
                     (lisp-call-with-live-recovery
                      target-paths base-map candidate-map
                      (lambda (publish)
                        (setf warnings (lisp-load-live-paths target-paths candidate-map))
                        (lisp-reconcile-live-definitions target-paths base-map candidate-map)
                        (lisp-snapshot-revision next base-rev summary target-paths diffs candidate-map)
                        (funcall publish next)))))
              (when failure
                (return-from lisp-activate-tool
                  (lisp-handover-failed "activated" base-rev summary target-paths failure)))
              (let ((diff (tool-truncate-text combined 8192)))
                (record-revision-event "revision.activated"
                                       "revision" next "parent" base-rev "summary" summary
                                       "paths" (coerce target-paths 'vector) "diff" diff
                                       "pid" (sb-posix:getpid) "rollback" :false)
                (jobj "activated" :true "revision" next "parent" base-rev "summary" summary
                      "pid" (sb-posix:getpid) "paths" (coerce target-paths 'vector) "diff" diff
                      "warnings" (lisp-refresh-revision next candidate-map warnings)
                      "elapsed_ms" elapsed)))))))))

(defun lisp-working-source-state (path)
  (workspace-write-path path)
  (let ((stat (handler-case (sb-posix:lstat path)
                (sb-posix:syscall-error (c)
                  (unless (= (sb-posix:syscall-errno c) sb-posix:enoent) (error c))))))
    (when stat
      (values (lisp-read-raw-octets path) (logand (sb-posix:stat-mode stat) #o777)))))

(defun lisp-rollback-file-changes (before after)
  "Return (PATH OLD-BYTES NEW-BYTES MODE) for every affected working file."
  (loop for path in (sort (union (loop for path being the hash-keys of before collect path)
                                (loop for path being the hash-keys of after collect path)
                                :test #'equal)
                          #'string<)
        when (or (gethash path after) (lisp-extension-relpath-p path))
          append
          (multiple-value-bind (old mode) (lisp-working-source-state path)
            (let ((new (gethash path after)))
              (unless (equalp old new)
                (list (list path old new (or mode #o644))))))))

(defun lisp-save-rollback-drafts (changes before)
  (let ((directory nil))
    (loop for (path old nil mode) in changes
          when (and old (not (equalp old (gethash path before))))
            collect
            (progn
              (unless directory
                (ensure-directories-exist #P".infinity/drafts/")
                (setf directory (sb-posix:mkdtemp ".infinity/drafts/rollback-XXXXXX")))
              (let ((backup (concatenate 'string directory "/" path)))
                (lisp-write-raw-octets backup old :mode mode)
                (jobj "path" path "backup" backup))))))

(defun lisp-replace-working-source (path expected bytes mode)
  (sb-thread:with-mutex ((file-edit-file-mutex (file-edit-canonical-name path)))
    (unless (equalp expected (lisp-working-source-state path))
      (error "Working source ~A changed during rollback." path))
    (note-agent-lisp-write path)
    (if bytes
        (lisp-write-raw-octets path bytes :mode mode)
        (sb-posix:unlink path))
    (note-agent-lisp-write path)))

(defun lisp-apply-rollback-files (changes publish)
  "Apply the working-tree changes and undo them if publication fails."
  (let ((applied nil)
        (committed nil))
    (unwind-protect
         (progn
           (dolist (change changes)
             (destructuring-bind (path old new mode) change
               (sb-sys:without-interrupts
                 (lisp-replace-working-source path old new mode)
                 (push change applied))))
           (sb-sys:without-interrupts
             (funcall publish)
             (setf committed t)))
      (unless committed
        (dolist (change applied)
          (destructuring-bind (path old new mode) change
            (handler-case (lisp-replace-working-source path new old mode)
              (error (c)
                (warn "Could not restore working copy ~A after failed rollback: ~A" path c)))))))))

(defun lisp-rollback-tool (&key revision)
  "Install a saved revision live and restore its source, preserving drafts under .infinity/drafts/."
  (sb-thread:with-mutex (*lisp-image-lock*)
    (let* ((current (lisp-active-saved-revision))
           (manifest (and current (lisp-read-manifest current)))
           (parent (and manifest (gethash "parent" manifest)))
           (target (or revision (and (stringp parent) parent))))
      (unless (lisp-valid-revision-id-p target)
        (error "No valid target revision to roll back to."))
      (let* ((before (or (and current (lisp-read-revision-byte-map current))
                         (error "The active revision is incomplete.")))
             (after (or (lisp-read-revision-byte-map target)
                        (error "Saved revision ~A does not exist or is incomplete." target)))
             (paths (lisp-order-source-paths
                     (append (loop for path being the hash-keys of after
                                   unless (equalp (gethash path before) (gethash path after))
                                     collect path)
                             (loop for path being the hash-keys of before
                                   when (and (lisp-extension-relpath-p path)
                                             (not (gethash path after)))
                                     collect path))
                     :byte-map after))
             (changes (lisp-rollback-file-changes before after))
             (summary (format nil "Rolled back from ~A to ~A" current target))
             (warnings nil)
             (drafts nil)
             (failure
               (lisp-call-with-live-recovery
                paths before after
                (lambda (publish)
                  (when paths
                    (setf warnings (lisp-load-live-paths
                                    (remove-if-not (lambda (path) (gethash path after)) paths) after))
                    (lisp-reconcile-live-definitions paths before after))
                  (setf drafts (lisp-save-rollback-drafts changes before))
                  (lisp-apply-rollback-files changes (lambda () (funcall publish target)))))))
        (when failure
          (return-from lisp-rollback-tool
            (lisp-handover-failed "rolled_back" current summary paths failure)))
        (record-revision-event "revision.activated"
                               "revision" target "parent" current "summary" summary
                               "paths" (coerce paths 'vector) "pid" (sb-posix:getpid) "rollback" :true)
        (let ((result
                (jobj "rolled_back" :true "revision" target "previous" current
                      "pid" (sb-posix:getpid)
                      "restored" (coerce (loop for (path nil new) in changes when new collect path) 'vector)
                      "removed" (coerce (remove-if (lambda (path) (gethash path after)) paths) 'vector)
                      "warnings" (lisp-refresh-revision target after warnings))))
          (when drafts
            (setf (gethash "drafts_saved" result) (coerce drafts 'vector)))
          result)))))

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
       (let ((ext-rels (loop for rel across (gethash "files" manifest)
                             when (lisp-extension-relpath-p rel)
                               collect rel))
             (ext-map (make-hash-table :test #'equal))
             (frozen-paths (make-hash-table :test #'equal)))
         ;; Working copies can contain drafts even when their names are in the manifest.
         (dolist (rel ext-rels)
           (let ((frozen (lisp-revision-file-path active-rev rel)))
             (unless (probe-file frozen)
               (error "Saved revision ~A is missing ~A. Use boot.lisp --revision with an intact revision."
                      active-rev rel))
             (setf (gethash rel frozen-paths) frozen
                   (gethash rel ext-map) (lisp-read-raw-octets frozen))))
         (dolist (rel (lisp-order-extension-paths ext-rels :byte-map ext-map :strict t))
           (let ((*lisp-loading-source-path* rel))
             (load (sb-ext:parse-native-namestring (gethash rel frozen-paths))
                   :external-format :utf-8 :verbose nil :print nil)))))
      (t
       (let* ((ext-dir (merge-pathnames "extensions/" src-dir))
              (native (string-right-trim "/" (sb-ext:native-namestring ext-dir :as-file t)))
              (files (make-hash-table :test #'equal))
              (ext-map (make-hash-table :test #'equal))
              (ext-rels '()))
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
                                 (let ((rel (concatenate 'string "src/extensions/" name)))
                                   (push rel ext-rels)
                                   (setf (gethash rel files) full
                                         (gethash rel ext-map) (lisp-read-raw-octets full))))))
               (sb-posix:closedir dp))))
         (dolist (rel (lisp-order-extension-paths ext-rels :byte-map ext-map :strict t))
           (let ((*lisp-loading-source-path* rel))
             (load (sb-ext:parse-native-namestring (gethash rel files))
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
                   (timeout (min (file-opt-pos-int args "timeout" infinity-live:eval-default-timeout)
                                 infinity-live:eval-max-timeout)))
               (lisp-eval-tool code :package pkg :timeout timeout)))
            ((equal op "check")
             (file-check-keys args '("op" "paths" "test_code" "timeout"))
             (let* ((raw-paths (gethash "paths" args))
                    (paths (cond ((or (null raw-paths) (eq raw-paths :null)) '())
                                 ((and (vectorp raw-paths) (not (stringp raw-paths)))
                                  (map 'list #'lisp-validate-source-path raw-paths))
                                 (t (error "paths must be an array of strings."))))
                    (test-code (file-opt-string args "test_code"))
                    (timeout (min (file-opt-pos-int args "timeout" *lisp-child-default-timeout*)
                                  *lisp-child-max-timeout*)))
               (let* ((cand-map (lisp-build-check-candidate-map paths))
                      (ordered
                        (handler-case
                            (progn
                              (lisp-order-extension-paths
                               (loop for k being the hash-keys of cand-map
                                     when (lisp-extension-relpath-p k) collect k)
                               :byte-map cand-map :strict t)
                              (lisp-order-source-paths paths :byte-map cand-map))
                          (error (c)
                            (return-from dispatch-lisp-call
                              (jobj "ok" :false
                                    "exit_code" 1
                                    "timed_out" :false
                                    "paths" (coerce paths 'vector)
                                    "stdout" ""
                                    "stderr" (princ-to-string c)
                                    "elapsed_ms" 0))))))
                 (multiple-value-bind (ok code stdout stderr elapsed timed-out)
                     (lisp-validate-in-child ordered :test-code test-code :timeout timeout
                                                     :candidate-map cand-map)
                   (jobj "ok" (if ok :true :false)
                         "exit_code" code
                         "timed_out" (if timed-out :true :false)
                         "paths" (coerce ordered 'vector)
                         "stdout" stdout
                         "stderr" stderr
                         "elapsed_ms" elapsed)))))
            ((equal op "activate")
             (file-check-keys args '("op" "paths" "summary" "test_code" "timeout"))
             (let* ((raw-paths (gethash "paths" args))
                    (paths (cond ((or (null raw-paths) (eq raw-paths :null)) nil)
                                 ((and (vectorp raw-paths) (not (stringp raw-paths))) raw-paths)
                                 (t (error "paths must be an array of strings."))))
                    (summary (or (file-opt-string args "summary") "Live update"))
                    (test-code (file-opt-string args "test_code"))
                    (timeout (min (file-opt-pos-int args "timeout" *lisp-child-default-timeout*)
                                  *lisp-child-max-timeout*)))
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

(defun dispatch-gui-call (call)
  (let* ((path (sb-ext:posix-getenv "INFINITY_GUI_SOCKET"))
         (configured (and path (plusp (length path))))
         (available nil)
         (result
           (handler-case
               (let* ((args (json-decode (subseq call (length "[[gui]]"))))
                      (op (and (hash-table-p args) (gethash "op" args))))
                 (unless (hash-table-p args) (error "Expected a JSON object."))
                 (file-check-keys args
                                  (cond ((equal op "status") '("op"))
                                        ((equal op "inspect") '("op" "symbol" "package"))
                                        ((equal op "eval") '("op" "code" "package" "timeout"))
                                        (t (error "Expected GUI op status, inspect, or eval."))))
                 (cond (configured
                        (let ((reply (infinity-live:request path args)))
                          (unless (member (gethash "ok" reply) '(:true :false))
                            (error "Invalid reply from the desktop live-dev socket."))
                          (setf available t)
                          reply))
                       ((equal op "status") (jobj "ok" :true "status" "disabled"))
                       (t (error "Desktop live dev is disabled: INFINITY_GUI_SOCKET is not set."))))
             (worker-cancelled-error (c) (error c))
             (serious-condition (c)
               (jobj "ok" :false "error" (princ-to-string c))))))
    (setf (gethash "scope" result) "gui"
          (gethash "configured" result) (if configured :true :false)
          (gethash "available" result) (if available :true :false))
    result))

(register-command
 :name "gui"
 :prefix "[[gui]]"
 :title "Desktop Live Dev"
 :category "Lisp Runtime"
 :description "Inspect and evaluate in the separate desktop SBCL image over its opt-in private Unix socket."
 :scope :orchestrator
 :prompt-help "Use native tool infinity_gui (text fallback [[gui]]{...} when native tools are unavailable). This targets the separate desktop SBCL image (which owns INFINITY-DESKTOP, INFINITY-UI, and CFFI; desktop source lives in desktop.lisp, desktop/view.lisp, desktop/client.lisp), never the harness. Use {\"op\":\"status\"} first to check availability, PID, and cwd. Other ops: inspect (symbol, optional package) and eval (code, optional package and timeout in seconds). The standard launchers enable the connection automatically; the model cannot choose a socket path. Eval changes only the running desktop image. For Infinity Desktop: INFINITY-DESKTOP::*CHAT-VIEW* holds the active view globally; use INFINITY-DESKTOP::RELOAD-DESKTOP-FILE (default \"desktop/view.lisp\") to compile, load live, clean up temp FASLs, and repaint in one call; run ALL INFINITY-UI and SDL calls (including iui:set-theme-color and rendering mutations) on the UI main thread via INFINITY-DESKTOP::CALL-ON-DESKTOP-THREAD (synchronous, returns value) or INFINITY-DESKTOP::ON-DESKTOP-THREAD, then call INFINITY-DESKTOP::WAKE-DESKTOP to repaint."
 :operations '(("Desktop live image" "Check availability and PID" "Inspect a symbol" "Evaluate Lisp with captured output"))
 :readonly-p (lambda (args) (member (gethash "op" args) '("status" "inspect") :test #'equal))
 :label "Desktop live result (untrusted data): "
 :builtin-p t
 :source-file "src/lisp-runtime.lisp"
 :handler (lambda (call parsed)
            (declare (ignore parsed))
            (dispatch-gui-call call)))
