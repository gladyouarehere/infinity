(in-package #:cl-user)

(eval-when (:compile-toplevel :load-toplevel :execute)
  (require :sb-posix))

;;; Persistent Growing Ecosystem Tracker (src/ecosystem.lisp).
;;; Tracks every function, macro, struct, variable, and custom command the agent
;;; defines in live SBCL or persists in src/extensions/*.lisp — recording when it
;;; was created, updated, persisted, and reused across sessions, days, and weeks.

(defvar *ecosystem-lock* (sb-thread:make-mutex :name "ecosystem tracker"))
(defvar *ecosystem-entries* (make-hash-table :test #'equal))
(defvar *ecosystem-events* '())
(defvar *ecosystem-loaded-dir* nil)
(defparameter *ecosystem-max-events* 300)
(defparameter *ecosystem-max-source-chars* 6000)

(defun ecosystem-unix-now ()
  (- (get-universal-time) 2208988800))

(defun ecosystem-store-path ()
  ".infinity/ecosystem.json")

(defun ecosystem-abs-pathname (rel)
  "Resolve REL against the OS working directory so background HTTP threads match CWD."
  (let ((cwd (string-right-trim "/" (sb-posix:getcwd))))
    (sb-ext:parse-native-namestring (concatenate 'string cwd "/" rel))))

(defun ecosystem-dir-exists-p ()
  (let ((st (ignore-errors (sb-posix:lstat ".infinity"))))
    (and st (sb-posix:s-isdir (sb-posix:stat-mode st)))))

(defun ecosystem-entry-key (kind name)
  (format nil "~A:~A" (string-downcase kind) (string-downcase name)))

(defun ecosystem-symbol-lower (sym)
  (cond
    ((stringp sym) (string-downcase sym))
    ((symbolp sym) (string-downcase (symbol-name sym)))
    ((and (consp sym) (eq (car sym) 'setf) (symbolp (second sym)))
     (format nil "(setf ~A)" (string-downcase (symbol-name (second sym)))))
    (t (string-downcase (princ-to-string sym)))))

(defun ecosystem-format-arglist (arglist)
  (cond
    ((null arglist) "()")
    ((stringp arglist) arglist)
    (t (let ((*print-case* :downcase)
             (*print-length* 24)
             (*print-level* 4)
             (*print-circle* t)
             (*print-pretty* nil))
         (tool-truncate-text (prin1-to-string arglist) 240)))))

(defun ecosystem-skip-trivia (text pos)
  "Advance POS past whitespace and Lisp ';' line comments."
  (let ((len (length text)))
    (loop while (< pos len) do
      (let ((ch (char text pos)))
        (cond
          ((member ch '(#\Space #\Tab #\Newline #\Return #\Page))
           (incf pos))
          ((char= ch #\;)
           (let ((nl (position #\Newline text :start pos)))
             (setf pos (if nl (1+ nl) len))))
          (t (return)))))
    pos))

(defun ecosystem-read-forms-with-source (text &optional package)
  "Read top-level Lisp forms from TEXT with *READ-EVAL* disabled.
Returns a list of (form . exact-source-string) pairs."
  (let ((*read-eval* nil)
        (*package* (or package (find-package :cl-user)))
        (eof (gensym "EOF-"))
        (pos 0)
        (len (length text))
        (forms '()))
    (loop
      (setf pos (ecosystem-skip-trivia text pos))
      (when (>= pos len) (return))
      (multiple-value-bind (form next-pos)
          (handler-case (read-from-string text nil eof :start pos)
            (error () (return)))
        (when (eq form eof) (return))
        (let ((snippet (string-trim '(#\Space #\Tab #\Return #\Newline)
                                    (subseq text pos (min next-pos len)))))
          (push (cons form (tool-truncate-text snippet *ecosystem-max-source-chars*)) forms))
        (when (<= next-pos pos) (return))
        (setf pos next-pos)))
    (nreverse forms)))

(defun ecosystem-extract-from-form (form source)
  "Extract definition plists from FORM (descending into progn / eval-when / locally)."
  (when (and (consp form) (symbolp (car form)))
    (let ((head (symbol-name (car form))))
      (cond
        ((member head '("PROGN" "LOCALLY") :test #'string=)
         (loop for sub in (cdr form)
               append (ecosystem-extract-from-form sub source)))
        ((string= head "EVAL-WHEN")
         (loop for sub in (cddr form)
               append (ecosystem-extract-from-form sub source)))
        ((and (member head '("DEFUN" "DEFMACRO") :test #'string=) (>= (length form) 3))
         (let* ((name (ecosystem-symbol-lower (second form)))
                (arglist (ecosystem-format-arglist (third form)))
                (body (cdddr form))
                (doc (when (and (stringp (car body)) (cdr body)) (car body))))
           (list (list :kind (if (string= head "DEFUN") "function" "macro")
                       :name name
                       :arglist arglist
                       :doc (or doc "")
                       :source source))))
        ((and (string= head "DEFGENERIC") (>= (length form) 3))
         (let* ((name (ecosystem-symbol-lower (second form)))
                (arglist (ecosystem-format-arglist (third form)))
                (doc-opt (find :documentation (cdddr form)
                               :key (lambda (x) (and (consp x) (car x)))))
                (doc (when (and (consp doc-opt) (stringp (second doc-opt))) (second doc-opt))))
           (list (list :kind "generic"
                       :name name
                       :arglist arglist
                       :doc (or doc "")
                       :source source))))
        ((and (string= head "DEFMETHOD") (>= (length form) 3))
         (let* ((name (ecosystem-symbol-lower (second form)))
                (rest (cddr form))
                (arglist (loop while (and rest (not (listp (car rest))))
                               do (pop rest)
                               finally (return (ecosystem-format-arglist (car rest)))))
                (body (cdr rest))
                (doc (when (and (stringp (car body)) (cdr body)) (car body))))
           (list (list :kind "method"
                       :name name
                       :arglist arglist
                       :doc (or doc "")
                       :source source))))
        ((and (string= head "DEFSTRUCT") (>= (length form) 2))
         (let* ((spec (second form))
                (raw-name (if (consp spec) (car spec) spec))
                (name (ecosystem-symbol-lower raw-name))
                (slots (cddr form))
                (doc (when (stringp (car slots)) (car slots))))
           (list (list :kind "struct"
                       :name name
                       :arglist ""
                       :doc (or doc "")
                       :source source))))
        ((and (member head '("DEFPARAMETER" "DEFVAR") :test #'string=) (>= (length form) 2))
         (let* ((name (ecosystem-symbol-lower (second form)))
                (doc (when (and (>= (length form) 4) (stringp (fourth form))) (fourth form))))
           (list (list :kind "variable"
                       :name name
                       :arglist ""
                       :doc (or doc "")
                       :source source))))
        ((and (string= head "DEFCOMMAND") (>= (length form) 4) (stringp (second form)))
         (let* ((name (string-downcase (second form)))
                (opts (third form))
                (desc (when (listp opts) (getf opts :description)))
                (title (when (listp opts) (getf opts :title)))
                (arglist (ecosystem-format-arglist (fourth form))))
           (list (list :kind "command"
                       :name name
                       :arglist arglist
                       :doc (or (and (stringp desc) desc)
                                (and (stringp title) title)
                                "")
                       :source source))))))))

(defun ecosystem-extract-definitions (text &optional package)
  "Extract all recognizable Lisp definitions from TEXT."
  (loop for (form . src) in (ecosystem-read-forms-with-source text package)
        append (ecosystem-extract-from-form form src)))

(defun ecosystem-collect-referenced-symbols (form table)
  "Collect lowercased symbol names referenced inside FORM into hash-table TABLE."
  (cond
    ((null form) nil)
    ((symbolp form)
     (unless (keywordp form)
       (setf (gethash (string-downcase (symbol-name form)) table) t)))
    ((consp form)
     ;; Skip the definition header name of top-level def* forms so defining a function
     ;; doesn't count as using it, while still walking its body.
     (let ((head (and (symbolp (car form)) (symbol-name (car form)))))
       (cond
         ((member head '("DEFUN" "DEFMACRO" "DEFGENERIC" "DEFMETHOD") :test #'string=)
          (dolist (sub (cdddr form))
            (ecosystem-collect-referenced-symbols sub table)))
         ((member head '("DEFPARAMETER" "DEFVAR") :test #'string=)
          (when (cddr form)
            (ecosystem-collect-referenced-symbols (third form) table)))
         ((string= head "DEFCOMMAND")
          (dolist (sub (cddddr form))
            (ecosystem-collect-referenced-symbols sub table)))
         ((string= head "QUOTE") nil)
         (t
          (ecosystem-collect-referenced-symbols (car form) table)
          (ecosystem-collect-referenced-symbols (cdr form) table)))))))

(defun ecosystem-push-event-locked (action key name kind file revision timestamp)
  (push (jobj "action" action
              "key" key
              "name" name
              "kind" kind
              "file" (or file :null)
              "revision" (or revision *body-revision*)
              "timestamp" timestamp)
        *ecosystem-events*)
  (when (> (length *ecosystem-events*) *ecosystem-max-events*)
    (setf *ecosystem-events* (subseq *ecosystem-events* 0 *ecosystem-max-events*))))

(defun ecosystem-entry-copy (entry)
  (let ((copy (jobj)))
    (maphash (lambda (k v) (setf (gethash k copy) v)) entry)
    copy))

(defun ecosystem-save-locked ()
  "Atomically write .infinity/ecosystem.json when .infinity/ exists."
  (when (ecosystem-dir-exists-p)
    (let* ((entries-list
             (sort (loop for v being the hash-values of *ecosystem-entries*
                         collect (ecosystem-entry-copy v))
                   #'>
                   :key (lambda (e) (or (gethash "created_at" e) 0))))
           (payload (jobj "version" 1
                          "entries" (coerce entries-list 'vector)
                          "events" (coerce *ecosystem-events* 'vector)))
           (bytes (sb-ext:string-to-octets
                   (concatenate 'string (json-encode payload) (string #\Newline))
                   :external-format :utf-8)))
      (ignore-errors
        (let ((tmp nil)
              (dest (sb-ext:native-namestring (ecosystem-abs-pathname (ecosystem-store-path)) :as-file t))
              (tmpl (sb-ext:native-namestring (ecosystem-abs-pathname ".infinity/.ecosystem-XXXXXX") :as-file t)))
          (multiple-value-bind (fd tmp-name)
              (sb-posix:mkstemp tmpl)
            (setf tmp tmp-name)
            (unwind-protect
                 (progn
                   (sb-posix:close fd)
                   (with-open-file (out (sb-ext:parse-native-namestring tmp)
                                        :direction :output :element-type '(unsigned-byte 8)
                                        :if-exists :overwrite :if-does-not-exist :error)
                     (write-sequence bytes out))
                   (sb-posix:chmod tmp #o600)
                   (sb-posix:rename tmp dest)
                   (setf tmp nil))
              (when tmp (ignore-errors (sb-posix:unlink tmp))))))))))

(defun ecosystem-load-locked ()
  "Load persisted ecosystem ledger from .infinity/ecosystem.json for the current directory."
  (clrhash *ecosystem-entries*)
  (setf *ecosystem-events* '())
  (let ((path (ecosystem-store-path)))
    (when (ignore-errors (sb-posix:lstat path))
      (let ((data (ignore-errors
                    (with-open-file (in (ecosystem-abs-pathname path)
                                        :direction :input :external-format :utf-8)
                      (let ((buf (make-string (file-length in))))
                        (let ((n (read-sequence buf in)))
                          (json-decode (subseq buf 0 n))))))))
        (when (hash-table-p data)
          (let ((entries (gethash "entries" data))
                (events (gethash "events" data)))
            (when (and (vectorp entries) (not (stringp entries)))
              (loop for e across entries
                    when (and (hash-table-p e) (stringp (gethash "key" e)))
                      do (setf (gethash (gethash "key" e) *ecosystem-entries*) e)))
            (when (and (vectorp events) (not (stringp events)))
              (setf *ecosystem-events*
                    (coerce (subseq events 0 (min (length events) *ecosystem-max-events*)) 'list))))))))
  (setf *ecosystem-loaded-dir* (sb-posix:getcwd)))

(defun ensure-ecosystem-loaded-locked ()
  (unless (equal *ecosystem-loaded-dir* (sb-posix:getcwd))
    (ecosystem-load-locked)))

(defun ecosystem-notify-session (action name kind file)
  (when (and (boundp '*active-tool-session*) *active-tool-session*)
    (ignore-errors
      (record-event *active-tool-session* "ecosystem.updated"
                    "summary" (format nil "~A ~A ~A" action kind name)
                    "command" name
                    "op" action
                    "revision" *body-revision*
                    "paths" (if file (vector file) #())))))

(defun ecosystem-upsert-locked (def &key file persisted revision (now (ecosystem-unix-now)))
  "Insert or update one extracted definition plist DEF. Returns action string or NIL."
  (let* ((kind (getf def :kind))
         (name (getf def :name))
         (arglist (or (getf def :arglist) ""))
         (doc (or (getf def :doc) ""))
         (source (or (getf def :source) ""))
         (key (ecosystem-entry-key kind name))
         (existing (gethash key *ecosystem-entries*))
         (rev (or revision *body-revision*)))
    (if existing
        (let* ((was-persisted (eq :true (gethash "persisted" existing)))
               (old-source (or (gethash "source" existing) ""))
               (old-file (gethash "file" existing))
               (changed (or (not (string= old-source source))
                            (and persisted (not was-persisted))
                            (and file (not (equal old-file file))))))
          (setf (gethash "arglist" existing) arglist
                (gethash "doc" existing) (if (plusp (length doc)) doc (or (gethash "doc" existing) ""))
                (gethash "source" existing) source)
          (when file (setf (gethash "file" existing) file))
          (when persisted
            (setf (gethash "persisted" existing) :true
                  (gethash "revision" existing) rev))
          (when changed
            (setf (gethash "updated_at" existing) now)
            (let ((action (if (and persisted (not was-persisted)) "persisted" "updated")))
              (ecosystem-push-event-locked action key name kind
                                           (or file (and (stringp old-file) old-file))
                                           rev now)
              action)))
        (let ((entry (jobj "key" key
                           "name" name
                           "kind" kind
                           "arglist" arglist
                           "doc" doc
                           "file" (or file :null)
                           "persisted" (if persisted :true :false)
                           "revision" rev
                           "created_at" now
                           "updated_at" now
                           "last_used_at" :null
                           "use_count" 0
                           "source" source)))
          (setf (gethash key *ecosystem-entries*) entry)
          (let ((action (if persisted "persisted" "defined")))
            (ecosystem-push-event-locked action key name kind file rev now)
            action)))))

(defun ecosystem-sync-extensions (&key revision notify)
  "Scan all src/extensions/*.lisp files and synchronize persisted definitions in the ledger."
  (let ((notified '()))
    (sb-thread:with-mutex (*ecosystem-lock*)
      (ensure-ecosystem-loaded-locked)
      (let ((now (ecosystem-unix-now))
            (ext-files (list-extension-files))
            (seen-persisted (make-hash-table :test #'equal))
            (dirty nil))
        (dolist (rel ext-files)
          (let ((text (ignore-errors
                        (with-open-file (in (ecosystem-abs-pathname rel)
                                            :direction :input :external-format :utf-8)
                          (let ((buf (make-string (file-length in))))
                            (let ((n (read-sequence buf in)))
                              (subseq buf 0 n)))))))
            (when (stringp text)
              (dolist (def (ecosystem-extract-definitions text))
                (let* ((key (ecosystem-entry-key (getf def :kind) (getf def :name)))
                       (action (ecosystem-upsert-locked def :file rel :persisted t
                                                        :revision revision :now now)))
                  (setf (gethash key seen-persisted) t)
                  (when action
                    (setf dirty t)
                    (push (list action (getf def :name) (getf def :kind) rel) notified)))))))
        ;; Remove entries previously marked persisted whose file/definition is no longer present.
        (let ((stale '()))
          (maphash (lambda (key entry)
                     (when (and (eq :true (gethash "persisted" entry))
                                (not (gethash key seen-persisted)))
                       (push (cons key entry) stale)))
                   *ecosystem-entries*)
          (dolist (pair stale)
            (let ((key (car pair)) (entry (cdr pair)))
              (remhash key *ecosystem-entries*)
              (ecosystem-push-event-locked "removed" key (gethash "name" entry)
                                           (gethash "kind" entry)
                                           (let ((f (gethash "file" entry))) (and (stringp f) f))
                                           (or revision *body-revision*) now)
              (setf dirty t)
              (push (list "removed" (gethash "name" entry) (gethash "kind" entry)
                          (let ((f (gethash "file" entry))) (and (stringp f) f)))
                    notified))))
        (when dirty (ecosystem-save-locked))))
    (when (and notify notified)
      (let ((latest (first notified)))
        (ecosystem-notify-session (first latest) (second latest) (third latest) (fourth latest))))
    (length notified)))

(defun ecosystem-observe-eval (code &optional package)
  "Record any definitions created and any existing ecosystem functions/macros reused by CODE."
  (let* ((parsed (ecosystem-read-forms-with-source code package))
         (defs (loop for (form . src) in parsed
                     append (ecosystem-extract-from-form form src)))
         (defined-names (make-hash-table :test #'equal))
         (refs (make-hash-table :test #'equal))
         (events-to-notify '()))
    (dolist (d defs)
      (setf (gethash (getf d :name) defined-names) t))
    (dolist (pair parsed)
      (ecosystem-collect-referenced-symbols (car pair) refs))
    (sb-thread:with-mutex (*ecosystem-lock*)
      (ensure-ecosystem-loaded-locked)
      (let ((now (ecosystem-unix-now))
            (dirty nil))
        ;; 1. Record newly evaluated definitions (live in RAM unless already persisted).
        (dolist (def defs)
          (let* ((key (ecosystem-entry-key (getf def :kind) (getf def :name)))
                 (existing (gethash key *ecosystem-entries*))
                 (already-persisted (and existing (eq :true (gethash "persisted" existing))))
                 (action (ecosystem-upsert-locked def
                                                  :file (and existing (stringp (gethash "file" existing))
                                                             (gethash "file" existing))
                                                  :persisted already-persisted
                                                  :revision *body-revision*
                                                  :now now)))
            (when action
              (setf dirty t)
              (push (list action (getf def :name) (getf def :kind) nil) events-to-notify))))
        ;; 2. Record usage of any previously grown ecosystem functions/macros/structs/variables.
        (maphash (lambda (key entry)
                   (let ((name (gethash "name" entry)))
                     (when (and (gethash name refs)
                                (not (gethash name defined-names)))
                       (setf (gethash "use_count" entry) (1+ (or (gethash "use_count" entry) 0))
                             (gethash "last_used_at" entry) now
                             dirty t)
                       (ecosystem-push-event-locked "used" key name (gethash "kind" entry)
                                                    (let ((f (gethash "file" entry))) (and (stringp f) f))
                                                    *body-revision* now)
                       (push (list "used" name (gethash "kind" entry)
                                   (let ((f (gethash "file" entry))) (and (stringp f) f)))
                             events-to-notify))))
                 *ecosystem-entries*)
        (when dirty (ecosystem-save-locked))))
    (when events-to-notify
      (let ((latest (first events-to-notify)))
        (ecosystem-notify-session (first latest) (second latest) (third latest) (fourth latest))))))

(defun ecosystem-record-command-use (command-name)
  "Increment use count and last_used_at when a custom defcommand is invoked."
  (let ((notified nil))
    (sb-thread:with-mutex (*ecosystem-lock*)
      (ensure-ecosystem-loaded-locked)
      (let* ((key (ecosystem-entry-key "command" command-name))
             (entry (gethash key *ecosystem-entries*))
             (now (ecosystem-unix-now)))
        (unless entry
          (let ((spec (find-command command-name)))
            (when (and spec (not (command-spec-builtin-p spec)))
              (setf entry (jobj "key" key
                                "name" (string-downcase command-name)
                                "kind" "command"
                                "arglist" "(args)"
                                "doc" (or (command-spec-description spec) "")
                                "file" (or (command-spec-source-file spec) :null)
                                "persisted" (if (and (stringp (command-spec-source-file spec))
                                                     (search "src/extensions/" (command-spec-source-file spec)))
                                                :true :false)
                                "revision" (or (command-spec-revision spec) *body-revision*)
                                "created_at" now
                                "updated_at" now
                                "last_used_at" :null
                                "use_count" 0
                                "source" ""))
              (setf (gethash key *ecosystem-entries*) entry))))
        (when entry
          (setf (gethash "use_count" entry) (1+ (or (gethash "use_count" entry) 0))
                (gethash "last_used_at" entry) now)
          (ecosystem-push-event-locked "used" key (gethash "name" entry) "command"
                                       (let ((f (gethash "file" entry))) (and (stringp f) f))
                                       *body-revision* now)
          (ecosystem-save-locked)
          (setf notified (list "used" (gethash "name" entry) "command"
                               (let ((f (gethash "file" entry))) (and (stringp f) f)))))))
    (when notified
      (ecosystem-notify-session (first notified) (second notified) (third notified) (fourth notified)))))

(defun ecosystem-remove-live-command (command-name)
  "Remove a live-only (non-persisted) command entry when unregistered."
  (sb-thread:with-mutex (*ecosystem-lock*)
    (ensure-ecosystem-loaded-locked)
    (let* ((key (ecosystem-entry-key "command" command-name))
           (entry (gethash key *ecosystem-entries*)))
      (when (and entry (not (eq :true (gethash "persisted" entry))))
        (remhash key *ecosystem-entries*)
        (ecosystem-save-locked)
        t))))

(defun ecosystem-snapshot (&key query kind (include-source t) (limit 200))
  "Build a JSON snapshot of the agent's growing ecosystem and growth timeline."
  (ecosystem-sync-extensions)
  (sb-thread:with-mutex (*ecosystem-lock*)
    (ensure-ecosystem-loaded-locked)
    (let* ((needle (and (stringp query) (plusp (length query)) (string-downcase query)))
           (kind-filter (and (stringp kind) (plusp (length kind)) (string-downcase kind)))
           (all '())
           (persisted-count 0)
           (live-only-count 0)
           (total-uses 0)
           (kind-counts (jobj)))
      (maphash (lambda (k entry)
                 (declare (ignore k))
                 (if (eq :true (gethash "persisted" entry))
                     (incf persisted-count)
                     (incf live-only-count))
                 (incf total-uses (or (gethash "use_count" entry) 0))
                 (let ((ek (or (gethash "kind" entry) "function")))
                   (setf (gethash ek kind-counts) (1+ (gethash ek kind-counts 0))))
                 (when (and (or (null kind-filter) (string= kind-filter (gethash "kind" entry)))
                            (or (null needle)
                                (search needle (string-downcase (or (gethash "name" entry) "")))
                                (search needle (string-downcase (or (gethash "doc" entry) "")))
                                (search needle (string-downcase (if (stringp (gethash "file" entry))
                                                                    (gethash "file" entry) "")))))
                   (let ((copy (ecosystem-entry-copy entry)))
                     (unless include-source (remhash "source" copy))
                     (push copy all))))
               *ecosystem-entries*)
      (setf all (sort all (lambda (a b)
                            (let ((ta (or (gethash "created_at" a) 0))
                                  (tb (or (gethash "created_at" b) 0)))
                              (if (= ta tb)
                                  (string< (or (gethash "name" a) "") (or (gethash "name" b) ""))
                                  (> ta tb))))))
      (let* ((total-matched (length all))
             (capped (if (> total-matched limit) (subseq all 0 limit) all)))
        (jobj "now" (ecosystem-unix-now)
              "revision" *body-revision*
              "pid" (sb-posix:getpid)
              "stats" (jobj "total" (hash-table-count *ecosystem-entries*)
                            "persisted" persisted-count
                            "live_only" live-only-count
                            "total_uses" total-uses
                            "files" (length (list-extension-files))
                            "by_kind" kind-counts)
              "total_matched" total-matched
              "entries" (coerce capped 'vector)
              "events" (coerce (subseq *ecosystem-events*
                                       0 (min (length *ecosystem-events*) 100))
                               'vector))))))

(defun ecosystem-prompt-summary (&optional (max-entries 35))
  "Format a compact summary of the agent's grown Lisp functions and helpers for the system prompt."
  (sb-thread:with-mutex (*ecosystem-lock*)
    (ensure-ecosystem-loaded-locked)
    (when (zerop (hash-table-count *ecosystem-entries*))
      (return-from ecosystem-prompt-summary ""))
    (let ((entries '()))
      (maphash (lambda (k entry)
                 (declare (ignore k))
                 (push entry entries))
               *ecosystem-entries*)
      ;; Prioritize persisted definitions, then most used, then newest.
      (setf entries
            (sort entries
                  (lambda (a b)
                    (let ((pa (eq :true (gethash "persisted" a)))
                          (pb (eq :true (gethash "persisted" b))))
                      (cond ((and pa (not pb)) t)
                            ((and pb (not pa)) nil)
                            (t (let ((ua (or (gethash "use_count" a) 0))
                                     (ub (or (gethash "use_count" b) 0)))
                                 (if (/= ua ub)
                                     (> ua ub)
                                     (> (or (gethash "updated_at" a) 0)
                                        (or (gethash "updated_at" b) 0))))))))))
      (let ((shown (subseq entries 0 (min (length entries) max-entries)))
            (total (length entries)))
        (with-output-to-string (out)
          (format out "Your grown Lisp ecosystem (~D definition~:P; ALWAYS reuse or compose these before writing new code, or search all via [[lisp]]{\"op\":\"ecosystem\"}):~%"
                  total)
          (dolist (e shown)
            (let ((name (gethash "name" e))
                  (kind (gethash "kind" e))
                  (args (gethash "arglist" e ""))
                  (doc (gethash "doc" e ""))
                  (file (gethash "file" e))
                  (persisted (eq :true (gethash "persisted" e)))
                  (uses (or (gethash "use_count" e) 0)))
              (format out "- ~A~@[ ~A~] [~A, ~A~@[, used ~Dx~]]~@[: ~A~]~%"
                      name
                      (when (plusp (length args)) args)
                      kind
                      (if persisted (if (stringp file) file "persisted") "live-RAM")
                      (when (plusp uses) uses)
                      (when (plusp (length doc)) (tool-truncate-text doc 120)))))
          (when (> total max-entries)
            (format out "(+ ~D more; call [[lisp]]{\"op\":\"ecosystem\",\"query\":\"...\"} to search.)~%"
                    (- total max-entries))))))))
