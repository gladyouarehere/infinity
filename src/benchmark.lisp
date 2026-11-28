(in-package #:cl-user)
(eval-when (:compile-toplevel :load-toplevel :execute)
  (require :sb-posix))

(defparameter +benchmark-repo-root+
  (make-pathname :name nil :type nil
                 :defaults (truename
                            (if (and (boundp '*infinity-root-directory*) *infinity-root-directory*)
                                *infinity-root-directory*
                                (merge-pathnames "../"
                                                 (make-pathname :name nil :type nil
                                                                :defaults *load-truename*))))))

(defparameter +benchmark-suite-defs+
  (list
   (list :id "swe-bench"
         :name "SWE-bench Verified"
         :category "agent"
         :uses-agents t
         :badge "Docker · 1–20 issues"
         :description "Official SWE-bench Verified GitHub issues solved by your selected Orchestrator & Subagents and graded in Docker (swebench 3.0.15)."
         :defaults (lambda () (jobj "limit" 5 "token_budget" 100000)))
   (list :id "synthetic"
         :name "Synthetic Agent Suite"
         :category "agent"
         :uses-agents t
         :badge "Fast · 5 tasks"
         :description "Five deterministic workspace tasks (billing, lookup, filename, ambiguous, no-tool) exercising file tools, edits, and delegation with no Docker required."
         :defaults (lambda () (jobj "trials" 1)))
   (list :id "os-inventory" :name "AgentBench OS · Inventory Adaptation" :category "agent" :uses-agents t
         :badge "Local workspace · 5 tasks"
         :description "Five AgentBench OS Interaction inventory questions adapted to a local fixture. Not an official AgentBench score."
         :defaults (lambda () (jobj "trials" 1)))
   (list :id "filesystem" :name "Filesystem Operations" :category "agent" :uses-agents t
         :badge "Local workspace · Agent"
         :description "Organize and reconcile files. Graded on contents, preservation and removal, not which tools the agent uses."
         :defaults (lambda () (jobj "trials" 1)))
   (list :id "office" :name "Office Workflows" :category "agent" :uses-agents t
         :badge "Local workspace · Agent"
         :description "Complete document and office-data workflows in a disposable workspace. Graded on the resulting files, not GUI or shell actions."
         :defaults (lambda () (jobj "trials" 1)))
   (list :id "polyglot"
         :name "Polyglot Python"
         :category "agent"
         :uses-agents t
         :badge "Docker · 3 exercises"
         :description "Aider Polyglot Python exercises (zipper, wordy, zebra-puzzle) solved by your selected agents and graded in python:3.12-slim."
         :defaults (lambda () (jobj "repo_path" "/tmp/polyglot" "token_budget" 100000)))
   (list :id "file-tools"
         :name "File Tools Latency"
         :category "local"
         :uses-agents nil
         :badge "Local · Native Lisp"
         :description "Measures median and p95 latency for Infinity's native Lisp list, grep, and edit operations."
         :defaults (lambda () (jobj)))
   (list :id "git-tools"
         :name "Git Tools Latency"
         :category "local"
         :uses-agents nil
         :badge "Local · Git"
         :description "Measures median and p95 latency across 18 native Git read and write tool operations."
         :defaults (lambda () (jobj)))
   (list :id "editor-probe"
         :name "Self-Edit Probe"
         :category "local"
         :uses-agents nil
         :badge "Local · Self-Edit"
         :description "Verifies Infinity's live self-modification and cold-boot persistence in a disposable copy of the source tree."
         :defaults (lambda () (jobj)))))

(defstruct (benchmark-manager (:constructor %make-benchmark-manager (directory runner)))
  directory
  runner
  (lock (sb-thread:make-mutex :name "benchmark manager"))
  (active-id nil)
  (active-process nil)
  (active-thread nil)
  (stop-requested nil)
  (readiness-cache nil)
  (readiness-at 0))

(defun make-benchmark-manager (directory &key (runner #'benchmark-default-runner))
  (let* ((native (sb-ext:native-namestring directory :as-file t))
         (with-slash (if (and (plusp (length native)) (char= #\/ (char native (1- (length native)))))
                         native
                         (concatenate 'string native "/")))
         (parsed (sb-ext:parse-native-namestring with-slash)))
    (%make-benchmark-manager (merge-pathnames parsed) runner)))

(defun web-default-benchmarks-dir (session)
  (merge-pathnames "benchmarks/"
                   (make-pathname :name nil :type nil
                                  :defaults (pathname (session-stream session)))))

(defun benchmark-unix-time ()
  (- (get-universal-time) 2208988800))

(defun benchmark-valid-id-p (id)
  (and (stringp id)
       (<= 1 (length id) 80)
       (every (lambda (ch) (or (alphanumericp ch) (char= ch #\-) (char= ch #\_))) id)))

(defun benchmark-find-suite (suite-id)
  (find suite-id +benchmark-suite-defs+ :test #'equal :key (lambda (s) (getf s :id))))

(defvar *benchmark-id-counter* 0)
(defvar *benchmark-id-lock* (sb-thread:make-mutex :name "benchmark id"))

(defun benchmark-generate-id (suite-id)
  (multiple-value-bind (sec min hour day month year) (decode-universal-time (get-universal-time) 0)
    (let ((seq (sb-thread:with-mutex (*benchmark-id-lock*)
                 (incf *benchmark-id-counter*)))
          (rand (mod (logxor (get-internal-real-time) (random 65536)) 65536)))
      (format nil "~4,'0D~2,'0D~2,'0D-~2,'0D~2,'0D~2,'0D-~A-~4,'0x~2,'0x"
              year month day hour min sec suite-id rand (mod seq 256)))))

(defun benchmark-run-dir (manager run-id)
  (merge-pathnames (format nil "~A/" run-id) (benchmark-manager-directory manager)))

(defun benchmark-run-file (manager run-id)
  (merge-pathnames "run.json" (benchmark-run-dir manager run-id)))

(defun benchmark-read-file-string (path)
  (with-open-file (in path :direction :input :if-does-not-exist nil :external-format :utf-8)
    (when in
      (with-output-to-string (out)
        (let ((buf (make-string 8192)))
          (loop for count = (read-sequence buf in)
                while (plusp count)
                do (write-string buf out :end count)))))))

(defun benchmark-read-json-file (path)
  (let ((text (ignore-errors (benchmark-read-file-string path))))
    (when (and (stringp text) (plusp (length text)))
      (let ((obj (ignore-errors (json-decode text))))
        (when (hash-table-p obj) obj)))))

(defun benchmark-write-json-file (path obj)
  (let* ((abs-path (merge-pathnames path))
         (tmp (merge-pathnames (format nil "~A.tmp" (file-namestring abs-path)) abs-path)))
    (ensure-directories-exist abs-path)
    (with-open-file (out tmp :direction :output :if-exists :supersede :external-format :utf-8)
      (write-string (json-encode obj) out)
      (terpri out))
    (sb-posix:rename (sb-ext:native-namestring tmp :as-file t)
                     (sb-ext:native-namestring abs-path :as-file t))
    obj))

(defun benchmark-delete-tree (directory)
  "Recursively remove DIRECTORY without following symlinks."
  (let ((native (sb-ext:native-namestring directory :as-file t)))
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
      (rm-dir (string-right-trim "/" native)))))

(defun benchmark-run-quick-cmd (program args &optional directory)
  (handler-case
      (let ((proc (sb-ext:run-program
                   program args
                   :search t :wait nil :output :stream :error nil
                   :directory (or directory +benchmark-repo-root+)
                   :external-format :utf-8
                   :environment (provider-child-environment))))
        (unwind-protect
             (let ((out (with-output-to-string (s)
                          (let ((in (sb-ext:process-output proc))
                                (buf (make-string 1024)))
                            (loop for n = (read-sequence buf in)
                                  while (plusp n) do (write-string buf s :end n))))))
               (sb-ext:process-wait proc)
               (values (eql (sb-ext:process-exit-code proc) 0)
                       (string-trim '(#\Space #\Tab #\Return #\Newline) out)))
          (when (sb-ext:process-alive-p proc)
            (ignore-errors (sb-ext:process-kill proc 9)))
          (sb-ext:process-wait proc)
          (sb-ext:process-close proc)))
    (error () (values nil ""))))

(defun benchmark-git-info ()
  (multiple-value-bind (ok-sha sha)
      (benchmark-run-quick-cmd "git" '("rev-parse" "--short" "HEAD"))
    (multiple-value-bind (ok-branch branch)
        (benchmark-run-quick-cmd "git" '("rev-parse" "--abbrev-ref" "HEAD"))
      (values (if (and ok-sha (plusp (length sha))) sha *body-revision*)
              (if (and ok-branch (plusp (length branch))) branch "")))))

(defun benchmark-swe-python ()
  (let ((venv (merge-pathnames ".evaluations/swe-bench/venv/bin/python" +benchmark-repo-root+)))
    (if (probe-file venv)
        (sb-ext:native-namestring venv :as-file t)
        "python3")))

(defun benchmark-probe-readiness (manager)
  (let ((now (get-universal-time)))
    (sb-thread:with-mutex ((benchmark-manager-lock manager))
      (when (and (benchmark-manager-readiness-cache manager)
                 (< (- now (benchmark-manager-readiness-at manager)) 15))
        (return-from benchmark-probe-readiness (benchmark-manager-readiness-cache manager))))
    (let* ((docker-ok (nth-value 0 (benchmark-run-quick-cmd "docker" '("info"))))
           (swe-python (benchmark-swe-python))
           (swe-py-ok (nth-value 0 (benchmark-run-quick-cmd
                                    swe-python
                                    '("-c" "import swebench.harness.run_evaluation, datasets"))))
           (polyglot-ok (not (null (probe-file #P"/tmp/polyglot"))))
           (result (jobj "docker" (if docker-ok :true :false)
                         "swe_python" (if swe-py-ok :true :false)
                         "polyglot_default" (if polyglot-ok :true :false))))
      (sb-thread:with-mutex ((benchmark-manager-lock manager))
        (setf (benchmark-manager-readiness-cache manager) result
              (benchmark-manager-readiness-at manager) now))
      result)))

(defun benchmark-suite-catalog (manager &optional readiness)
  (let* ((ready-info (or readiness (benchmark-probe-readiness manager)))
         (docker-ok (eq (gethash "docker" ready-info) :true))
         (swe-py-ok (eq (gethash "swe_python" ready-info) :true))
         (poly-ok (eq (gethash "polyglot_default" ready-info) :true)))
    (map 'vector
         (lambda (spec)
           (let* ((id (getf spec :id))
                  (ready t)
                  (note "Ready"))
             (cond
               ((string= id "swe-bench")
                (cond
                  ((and docker-ok swe-py-ok)
                   (setf ready t note "Docker & swebench 3.0.15 ready"))
                  ((and (not docker-ok) (not swe-py-ok))
                   (setf ready nil note "Needs Docker daemon and SWE-bench venv (./workbench/swe-bench-verified.sh --setup-only)"))
                  ((not docker-ok)
                   (setf ready nil note "Docker daemon not accessible (start docker.service)"))
                  (t
                   (setf ready nil note "SWE-bench Python packages missing (./workbench/swe-bench-verified.sh --setup-only)"))))
               ((string= id "polyglot")
                (cond
                  ((and docker-ok poly-ok)
                   (setf ready t note "Docker & /tmp/polyglot ready"))
                  ((not docker-ok)
                   (setf ready nil note "Docker daemon not accessible"))
                  (t
                   (setf ready t note "Docker ready · set local polyglot repo path")))))
             (jobj "id" id
                   "name" (getf spec :name)
                   "category" (getf spec :category)
                   "uses_agents" (if (getf spec :uses-agents) :true :false)
                   "badge" (getf spec :badge)
                   "description" (getf spec :description)
                   "ready" (if ready :true :false)
                   "ready_note" note
                   "defaults" (funcall (getf spec :defaults)))))
         +benchmark-suite-defs+)))

(defun benchmark-reconcile-run (manager run)
  (when (hash-table-p run)
    (let* ((run-id (gethash "id" run))
           (status (gethash "status" run))
           (is-active (sb-thread:with-mutex ((benchmark-manager-lock manager))
                        (equal run-id (benchmark-manager-active-id manager)))))
      (when (and (equal status "running") (not is-active) (benchmark-valid-id-p run-id))
        (setf (gethash "status" run) "interrupted")
        (unless (integerp (gethash "finished_at" run))
          (setf (gethash "finished_at" run) (benchmark-unix-time)))
        (unless (and (stringp (gethash "error" run)) (plusp (length (gethash "error" run))))
          (setf (gethash "error" run) "Interrupted by server restart (completed tasks preserved)."))
        (ignore-errors (benchmark-write-json-file (benchmark-run-file manager run-id) run))))
    run))

(defun benchmark-run-summary (run)
  (let ((items (gethash "items" run)))
    (jobj "id" (gethash "id" run "")
          "suite" (gethash "suite" run "")
          "suite_name" (gethash "suite_name" run "")
          "uses_agents" (gethash "uses_agents" run :false)
          "status" (gethash "status" run "unknown")
          "created_at" (gethash "created_at" run 0)
          "started_at" (gethash "started_at" run :null)
          "finished_at" (gethash "finished_at" run :null)
          "duration_ms" (gethash "duration_ms" run :null)
          "revision" (gethash "revision" run "")
          "branch" (gethash "branch" run "")
          "options" (or (gethash "options" run) (jobj))
          "agents" (gethash "agents" run :null)
          "progress" (gethash "progress" run :null)
          "summary" (gethash "summary" run :null)
          "error" (gethash "error" run :null)
          "item_count" (if (and (vectorp items) (not (stringp items))) (length items) 0))))

(defun benchmark-list-runs (manager)
  (let* ((dir (benchmark-manager-directory manager))
         (native (string-right-trim "/" (sb-ext:native-namestring dir :as-file t)))
         (runs '()))
    (let ((dp (ignore-errors (sb-posix:opendir native))))
      (when dp
        (unwind-protect
             (loop for entry = (sb-posix:readdir dp)
                   until (sb-alien:null-alien entry)
                   for name = (sb-posix:dirent-name entry)
                   when (benchmark-valid-id-p name) do
                     (let* ((file (benchmark-run-file manager name))
                            (run (benchmark-read-json-file file)))
                       (when run
                         (benchmark-reconcile-run manager run)
                         (push (benchmark-run-summary run) runs))))
          (sb-posix:closedir dp))))
    (setf runs (sort runs (lambda (a b)
                            (let ((ta (or (gethash "created_at" a) 0))
                                  (tb (or (gethash "created_at" b) 0)))
                              (if (= ta tb)
                                  (string> (or (gethash "id" a) "") (or (gethash "id" b) ""))
                                  (> ta tb))))))
    (coerce runs 'vector)))

(defun benchmark-get-run (manager run-id)
  (when (benchmark-valid-id-p run-id)
    (let ((run (benchmark-read-json-file (benchmark-run-file manager run-id))))
      (when run (benchmark-reconcile-run manager run)))))

(defun benchmark-default-runner (manager run-id run-dir)
  (declare (ignore run-id))
  (let* ((run (benchmark-read-json-file (merge-pathnames "run.json" run-dir)))
         (suite (and run (gethash "suite" run)))
         (python (if (equal suite "swe-bench") (benchmark-swe-python) "python3"))
         (script (sb-ext:native-namestring
                  (merge-pathnames "evaluation/bench_runner.py" +benchmark-repo-root+)
                  :as-file t))
         (dir-arg (sb-ext:native-namestring run-dir :as-file t))
         (proc (sb-ext:run-program
                python (list script dir-arg)
                :search t :wait nil
                :directory +benchmark-repo-root+
                :input nil :output nil :error nil)))
    (unwind-protect
         (progn
           (let ((already-stopped nil))
             (sb-thread:with-mutex ((benchmark-manager-lock manager))
               (setf (benchmark-manager-active-process manager) proc)
               (setf already-stopped (benchmark-manager-stop-requested manager)))
             (when already-stopped
               (benchmark-kill-process-tree proc 15)))
           (sb-ext:process-wait proc))
      (sb-thread:with-mutex ((benchmark-manager-lock manager))
        (when (eq (benchmark-manager-active-process manager) proc)
          (setf (benchmark-manager-active-process manager) nil)))
      (when (sb-ext:process-alive-p proc)
        (benchmark-kill-process-tree proc 9))
      (ignore-errors (sb-ext:process-wait proc))
      (ignore-errors (sb-ext:process-close proc)))))

(defun benchmark-kill-process-tree (proc sig)
  (when (and proc (sb-ext:process-alive-p proc))
    (let ((pid (sb-ext:process-pid proc)))
      (when (and (integerp pid) (plusp pid))
        (ignore-errors (sb-posix:kill (- pid) sig)))
      (ignore-errors (sb-ext:process-kill proc sig)))))

(defun benchmark-start-run (manager suite-id options agents)
  (let ((spec (benchmark-find-suite suite-id)))
    (unless spec
      (return-from benchmark-start-run (values nil :invalid "Unknown benchmark suite.")))
    (multiple-value-bind (revision branch) (benchmark-git-info)
      (let* ((now (benchmark-unix-time))
             (run-id (benchmark-generate-id suite-id))
             (run-dir (benchmark-run-dir manager run-id))
             (run-file (benchmark-run-file manager run-id))
             (run-obj (jobj "id" run-id
                            "suite" suite-id
                            "suite_name" (getf spec :name)
                            "uses_agents" (if (getf spec :uses-agents) :true :false)
                            "status" "running"
                            "created_at" now
                            "started_at" now
                            "finished_at" :null
                            "duration_ms" :null
                            "revision" revision
                            "branch" branch
                            "options" (or options (jobj))
                            "agents" (if (getf spec :uses-agents) agents :null)
                            "progress" (jobj "completed" 0 "total" 0 "current" "Starting…")
                            "summary" :null
                            "items" #()
                            "log" ""
                            "error" :null)))
        (sb-thread:with-mutex ((benchmark-manager-lock manager))
          (when (benchmark-manager-active-id manager)
            (return-from benchmark-start-run
              (values nil :busy (benchmark-manager-active-id manager))))
          (ensure-directories-exist run-file)
          (benchmark-write-json-file run-file run-obj)
          (setf (benchmark-manager-active-id manager) run-id
                (benchmark-manager-stop-requested manager) nil))
        (let ((thread
                (sb-thread:make-thread
                 (lambda ()
                   (let ((runner-error nil))
                     (unwind-protect
                          (handler-case
                              (funcall (benchmark-manager-runner manager) manager run-id run-dir)
                            (error (c)
                              (setf runner-error (princ-to-string c))))
                       (let ((stopped-flag nil))
                         (sb-thread:with-mutex ((benchmark-manager-lock manager))
                           (setf stopped-flag (benchmark-manager-stop-requested manager)
                                 (benchmark-manager-active-id manager) nil
                                 (benchmark-manager-active-process manager) nil
                                 (benchmark-manager-active-thread manager) nil
                                 (benchmark-manager-stop-requested manager) nil))
                         (let ((latest (benchmark-read-json-file run-file)))
                           (when (and latest (equal (gethash "status" latest) "running"))
                             (setf (gethash "status" latest) (if stopped-flag "stopped" "failed")
                                   (gethash "finished_at" latest) (benchmark-unix-time))
                             (when (and runner-error (not stopped-flag))
                               (setf (gethash "error" latest) runner-error))
                             (when (and (not runner-error) (not stopped-flag)
                                        (or (null (gethash "error" latest))
                                            (eq (gethash "error" latest) :null)))
                               (setf (gethash "error" latest) "Benchmark runner exited unexpectedly."))
                             (ignore-errors (benchmark-write-json-file run-file latest))))))))
                 :name (format nil "infinity-bench-~A" suite-id))))
          (sb-thread:with-mutex ((benchmark-manager-lock manager))
            (when (equal (benchmark-manager-active-id manager) run-id)
              (setf (benchmark-manager-active-thread manager) thread))))
        (values run-obj nil nil)))))

(defun benchmark-stop-run (manager run-id)
  (unless (benchmark-valid-id-p run-id)
    (return-from benchmark-stop-run (values nil :invalid)))
  (let ((proc nil) (is-active nil))
    (sb-thread:with-mutex ((benchmark-manager-lock manager))
      (when (equal (benchmark-manager-active-id manager) run-id)
        (setf is-active t
              (benchmark-manager-stop-requested manager) t
              proc (benchmark-manager-active-process manager))))
    (cond
      (is-active
       (when proc
         (benchmark-kill-process-tree proc 15)
         (sb-thread:make-thread
          (lambda ()
            (sleep 2)
            (when (sb-ext:process-alive-p proc)
              (benchmark-kill-process-tree proc 9)))
          :name "benchmark-stop-escalation"))
       (values (or (benchmark-get-run manager run-id) (jobj "id" run-id "status" "stopped")) nil))
      (t
       (let ((existing (benchmark-get-run manager run-id)))
         (if existing
             (values existing nil)
             (values nil :not-found)))))))

(defun benchmark-delete-run (manager run-id)
  (unless (benchmark-valid-id-p run-id)
    (return-from benchmark-delete-run (values nil :invalid)))
  (sb-thread:with-mutex ((benchmark-manager-lock manager))
    (when (equal (benchmark-manager-active-id manager) run-id)
      (return-from benchmark-delete-run (values nil :busy))))
  (let ((run-file (benchmark-run-file manager run-id)))
    (unless (probe-file run-file)
      (return-from benchmark-delete-run (values nil :not-found)))
    (benchmark-delete-tree (benchmark-run-dir manager run-id))
    (values t nil)))

(defun stop-benchmark-manager (manager)
  (when manager
    (let ((proc nil) (thread nil))
      (sb-thread:with-mutex ((benchmark-manager-lock manager))
        (setf (benchmark-manager-stop-requested manager) t
              proc (benchmark-manager-active-process manager)
              thread (benchmark-manager-active-thread manager)))
      (when proc
        (benchmark-kill-process-tree proc 15)
        (sleep 0.2)
        (when (sb-ext:process-alive-p proc)
          (benchmark-kill-process-tree proc 9)))
      (when (and thread (sb-thread:thread-alive-p thread))
        (ignore-errors (sb-thread:join-thread thread :timeout 3))))))
