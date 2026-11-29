(in-package #:cl-user)

(eval-when (:compile-toplevel :load-toplevel :execute)
  (require :sb-posix))

;;; Dynamic command registry and shared runtime state.
;;; All mutable state uses DEFVAR so hot-reloading source files preserves live state.

(defvar *body-revision* "working-tree")
(defvar *lisp-loading-source-path* nil)
(defvar *command-registry-lock* (sb-thread:make-mutex :name "command registry"))
(defvar *command-registry* (make-hash-table :test #'equal))
(defvar *command-registry-order* '())
(defvar *prompt-refresh-hooks* '())

;;; Thread failure containment. Under --script SBCL's disabled debugger turns an
;;; unhandled condition in ANY thread into a process exit, so one failing worker
;;; (an HTTP client, a reader, or a thread spawned by agent-written code) would
;;; take down the session. The guard keeps that behavior for the main thread and
;;; contains the failure to the thread that raised it everywhere else.
(defvar *infinity-fallback-debugger-hook* nil
  "The debugger hook that was active before INSTALL-THREAD-FAILURE-GUARD.")

(defun infinity-thread-failure-hook (condition hook &rest more)
  "Report an unhandled CONDITION from a worker thread and abort only that thread."
  (declare (ignore hook more))
  (let ((fallback *infinity-fallback-debugger-hook*)
        (thread sb-thread:*current-thread*))
    (when (and fallback (not (eq thread (sb-thread:main-thread))))
      (ignore-errors
        (let ((*print-length* 20) (*print-level* 4))
          (format *error-output* "~&Infinity: contained unhandled ~S in thread ~S: ~A~%"
                  (type-of condition) (sb-thread:thread-name thread) condition)
          (sb-debug:print-backtrace :count 15 :stream *error-output*)
          (finish-output *error-output*)))
      (sb-thread:abort-thread))
    ;; Main thread, or an interactive image (no fallback): keep SBCL's own behavior.
    (when fallback
      (funcall fallback condition fallback))))

(defun install-thread-failure-guard ()
  "Contain unhandled worker-thread conditions in non-interactive images. Idempotent."
  (unless (eq sb-ext:*invoke-debugger-hook* 'infinity-thread-failure-hook)
    (when sb-ext:*invoke-debugger-hook*
      (setf *infinity-fallback-debugger-hook* sb-ext:*invoke-debugger-hook*
            sb-ext:*invoke-debugger-hook* 'infinity-thread-failure-hook))))

;;; Track agent-managed writes to src/*.lisp so watch-site ignores live self-edits
;;; instead of killing the running SBCL image for a cold restart.
(defvar *agent-lisp-writes-lock* (sb-thread:make-mutex :name "agent lisp writes"))
(defvar *agent-lisp-writes* (make-hash-table :test #'equal))
(defvar *agent-lisp-write-window-seconds* 8)

(defun normalize-workspace-relpath (path)
  "Normalize a relative workspace path string by trimming leading './' segments."
  (let ((text (cond ((stringp path) path)
                    ((pathnamep path) (sb-ext:native-namestring path :as-file t))
                    (t (princ-to-string path)))))
    (loop while (and (>= (length text) 2) (string= "./" text :end2 2))
          do (setf text (subseq text 2)))
    text))

(defun lisp-source-relpath-p (path)
  (let ((norm (normalize-workspace-relpath path)))
    (and (>= (length norm) 10)
         (string= "src/" norm :end2 4)
         (string= ".lisp" norm :start2 (- (length norm) 5)))))

(defun note-agent-lisp-write (path)
  "Record an agent-initiated write to a Lisp source file so watch-site does not restart SBCL."
  (let ((norm (normalize-workspace-relpath path)))
    (when (lisp-source-relpath-p norm)
      (let ((expires (+ (get-internal-real-time)
                        (round (* *agent-lisp-write-window-seconds*
                                  internal-time-units-per-second)))))
        (sb-thread:with-mutex (*agent-lisp-writes-lock*)
          (setf (gethash norm *agent-lisp-writes*) expires)))))
  path)

(defun agent-managed-lisp-write-p (path)
  "True when PATH was recently written by the agent's own tools or live activation."
  (let ((norm (normalize-workspace-relpath path))
        (now (get-internal-real-time)))
    (sb-thread:with-mutex (*agent-lisp-writes-lock*)
      (let ((expires (gethash norm *agent-lisp-writes*)))
        (cond ((null expires) nil)
              ((>= expires now) t)
              (t (remhash norm *agent-lisp-writes*) nil))))))

(defstruct (command-spec (:constructor make-command-spec))
  name
  prefix
  title
  category
  description
  scope
  prompt-help
  input-schema
  operations
  readonly-p
  handler
  label
  source-file
  revision
  builtin-p)

(defun valid-command-name-p (name)
  (and (stringp name)
       (<= 1 (length name) 40)
       (not (member name '("delegate" "/delegate" "file_write" "lisp_eval") :test #'string=))
       (alpha-char-p (char name 0))
       (every (lambda (ch)
                (or (and (char<= #\a ch) (char<= ch #\z))
                    (and (char<= #\0 ch) (char<= ch #\9))
                    (char= ch #\_)
                    (char= ch #\-)))
              name)))

(defparameter +lisp-stage-prefix+ "/tmp/infinity-stage-")

(defun command-source-relative (truename)
  (when truename
    (let* ((native (sb-ext:native-namestring truename :as-file t))
           (cwd (sb-ext:native-namestring (sb-posix:getcwd) :as-file t))
           (prefix (if (and (plusp (length cwd))
                            (char= #\/ (char cwd (1- (length cwd)))))
                       cwd
                       (concatenate 'string cwd "/"))))
      ;; SBCL records the physical LOAD path even after the live staging tree is removed.
      (when (eql 0 (search +lisp-stage-prefix+ native))
        (let ((slash (position #\/ native :start (length +lisp-stage-prefix+))))
          (when (and slash (eql slash (search "/src/" native :start2 slash)))
            (return-from command-source-relative (subseq native (1+ slash))))))
      (let ((rel (if (and (> (length native) (length prefix))
                          (string= prefix native :end2 (length prefix)))
                     (subseq native (length prefix))
                     native)))
        (if (and (>= (length rel) 21)
                 (string= ".infinity/revisions/r" rel :end2 21))
            (let ((files-pos (search "/files/" rel :start2 21)))
              (if files-pos (subseq rel (+ files-pos 7)) rel))
            rel)))))

(defun register-prompt-refresh-hook (fn)
  (sb-thread:with-mutex (*command-registry-lock*)
    (unless (member fn *prompt-refresh-hooks*)
      (push fn *prompt-refresh-hooks*)))
  fn)

(defun refresh-command-prompts ()
  (let ((hooks (sb-thread:with-mutex (*command-registry-lock*)
                 (copy-list *prompt-refresh-hooks*))))
    (dolist (fn hooks)
      (ignore-errors (funcall fn)))))

(defun register-command (&key name prefix title (category "Custom") (description "")
                              (scope :all) (prompt-help "") input-schema operations
                              readonly-p handler label source-file (builtin-p nil))
  "Register or update a live command in the global registry."
  (unless (valid-command-name-p name)
    (error "Invalid command name ~S; use lowercase letters, digits, '_' or '-'." name))
  (unless (member scope '(:all :orchestrator))
    (error "Command scope must be :ALL or :ORCHESTRATOR, got ~S." scope))
  (unless (functionp handler)
    (error "Command ~S requires a handler function." name))
  (let* ((wire-prefix (or prefix (format nil "[[~A]]" name)))
         (spec (make-command-spec
                :name name
                :prefix wire-prefix
                :title (or title name)
                :category category
                :description description
                :scope scope
                :prompt-help (or prompt-help "")
                :input-schema input-schema
                :operations operations
                :readonly-p readonly-p
                :handler handler
                :label (or label (format nil "~A tool result (untrusted data): " (or title name)))
                :source-file (or source-file *lisp-loading-source-path* (command-source-relative *load-truename*))
                :revision *body-revision*
                :builtin-p (not (null builtin-p)))))
    (sb-thread:with-mutex (*command-registry-lock*)
      (unless (gethash name *command-registry*)
        (setf *command-registry-order* (append *command-registry-order* (list name))))
      (setf (gethash name *command-registry*) spec))
    (refresh-command-prompts)
    spec))

(defun unregister-command (name)
  "Remove a non-builtin command NAME from the live registry."
  (let ((removed nil))
    (sb-thread:with-mutex (*command-registry-lock*)
      (let ((spec (gethash name *command-registry*)))
        (when spec
          (when (command-spec-builtin-p spec)
            (error "Cannot unregister built-in command ~S." name))
          (remhash name *command-registry*)
          (setf *command-registry-order*
                (remove name *command-registry-order* :test #'string=))
          (setf removed t))))
    (when removed
      (when (fboundp 'ecosystem-remove-live-command)
        (ignore-errors (funcall 'ecosystem-remove-live-command name)))
      (refresh-command-prompts))
    removed))

(defun find-command (name)
  (sb-thread:with-mutex (*command-registry-lock*)
    (gethash name *command-registry*)))

(defun list-commands (&key scope)
  "Return registered COMMAND-SPEC structs in registration order, optionally filtered by SCOPE."
  (sb-thread:with-mutex (*command-registry-lock*)
    (loop for name in *command-registry-order*
          for spec = (gethash name *command-registry*)
          when (and spec
                    (or (null scope)
                        (eq scope :orchestrator)
                        (eq (command-spec-scope spec) :all)))
            collect spec)))

(defun find-command-by-prefix (prefix)
  (sb-thread:with-mutex (*command-registry-lock*)
    (loop for name in *command-registry-order*
          for spec = (gethash name *command-registry*)
          when (and spec (string= prefix (command-spec-prefix spec)))
            return spec)))

(defun command-prefixes ()
  (mapcar #'command-spec-prefix (list-commands)))

(defun commands-prompt-help (&key (scope :all))
  "Concatenate prompt usage guidance for all registered commands available to SCOPE."
  (with-output-to-string (out)
    (dolist (spec (list-commands :scope scope))
      (let ((help (command-spec-prompt-help spec)))
        (when (and (stringp help) (plusp (length help)))
          (write-string help out)
          (unless (char= #\Space (char help (1- (length help))))
            (write-char #\Space out)))))))

(defmacro defcommand (name (&key title (category "Custom") (description "")
                                 (scope :all) help input-schema operations readonly-p
                                 label (builtin nil) source)
                      lambda-list &body body)
  "Define and live-register a tool command [[NAME]]{...}.
LAMBDA-LIST is (ARGS-VAR) or (ARGS-VAR RAW-CALL-VAR).
BODY returns a JSON hash-table (via JOBJ) and runs inside error protection."
  (unless (and (listp lambda-list) (<= 1 (length lambda-list) 2))
    (error "DEFCOMMAND lambda-list must be (args) or (args raw), got ~S." lambda-list))
  (let* ((args-var (first lambda-list))
         (raw-var (second lambda-list))
         (call-sym (gensym "CALL-"))
         (parsed-sym (gensym "PARSED-"))
         (args-sym (gensym "ARGS-"))
         (prefix-str (format nil "[[~A]]" name)))
    `(register-command
      :name ,name
      :prefix ,prefix-str
      :title ,(or title name)
      :category ,category
      :description ,description
      :scope ,scope
      :prompt-help ,(or help
                        (format nil "Use native tool infinity_~A (text fallback ~A{...} when native tools are unavailable). ~A"
                                name prefix-str description))
      :input-schema ,input-schema
      :operations ,operations
      :readonly-p ,readonly-p
      :label ,label
      :builtin-p ,builtin
      :source-file (or ,source *lisp-loading-source-path* (command-source-relative *load-truename*))
      :handler (lambda (,call-sym ,parsed-sym)
                 (handler-case
                     (let ((,args-sym (or ,parsed-sym
                                          (json-decode (subseq ,call-sym ,(length prefix-str))))))
                       (unless (hash-table-p ,args-sym)
                         (error "Expected a JSON object"))
                       (let ((,args-var ,args-sym)
                             ,@(when raw-var `((,raw-var ,call-sym))))
                         ,@body))
                   (error (condition)
                     (jobj "error" (princ-to-string condition))))))))

(defun command-spec-to-json (spec)
  (let ((groups
          (coerce
           (mapcar (lambda (group)
                     (jobj "title" (car group)
                           "items" (coerce (cdr group) 'vector)))
                   (command-spec-operations spec))
           'vector)))
    (jobj "name" (command-spec-name spec)
          "prefix" (command-spec-prefix spec)
          "title" (command-spec-title spec)
          "category" (command-spec-category spec)
          "description" (command-spec-description spec)
          "scope" (if (eq (command-spec-scope spec) :orchestrator) "orchestrator" "all")
          "builtin" (if (command-spec-builtin-p spec) :true :false)
          "source" (or (command-spec-source-file spec) :null)
          "revision" (or (command-spec-revision spec) *body-revision*)
          "groups" groups)))

(defun list-extension-files ()
  "Return sorted workspace-relative paths of persisted Lisp files in src/extensions/."
  (let ((dir "src/extensions")
        (files '()))
    (let ((dp (ignore-errors (sb-posix:opendir dir))))
      (when dp
        (unwind-protect
             (loop for entry = (sb-posix:readdir dp)
                   until (sb-alien:null-alien entry)
                   for name = (sb-posix:dirent-name entry)
                   when (and (> (length name) 5)
                             (char/= #\. (char name 0))
                             (string= ".lisp" name :start2 (- (length name) 5)))
                     do (let* ((rel (concatenate 'string "src/extensions/" name))
                               (st (ignore-errors (sb-posix:lstat rel))))
                          (when (and st (sb-posix:s-isreg (sb-posix:stat-mode st)))
                            (push rel files))))
          (sb-posix:closedir dp))))
    (sort files #'string<)))

(defun capabilities-json ()
  "Build the live capabilities snapshot for GET /api/capabilities."
  (let* ((specs (list-commands))
         (cards (mapcar #'command-spec-to-json specs))
         (agents-card
           (jobj "name" "delegate"
                 "prefix" "[[delegate]]"
                 "title" "Agents"
                 "category" "Agents"
                 "description" "Delegate independent tasks to parallel subagents and synthesize their reports."
                 "scope" "orchestrator"
                 "builtin" :true
                 "source" "src/body.lisp"
                 "revision" *body-revision*
                 "groups" (vector
                           (jobj "title" "Delegation"
                                 "items" #("Delegate up to 3 parallel self-contained tasks to subagents"
                                           "Collect ordered reports for synthesis or race interchangeable alternatives"))))))
    (jobj "revision" *body-revision*
          "pid" (sb-posix:getpid)
          "extensions" (coerce (if (fboundp 'lisp-active-extension-files)
                                   (funcall 'lisp-active-extension-files)
                                   (list-extension-files))
                               'vector)
          "commands" (coerce (append cards (list agents-card)) 'vector))))
