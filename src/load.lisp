(in-package :cl-user)

(eval-when (:compile-toplevel :load-toplevel :execute)
  (require :sb-posix)
  (require :sb-bsd-sockets)
  (require :sb-introspect))

(defparameter +core-source-files+
  '("src/json.lisp" "src/live-dev.lisp" "src/journal.lisp" "src/http.lisp" "src/provider.lisp" "src/cli-rpc.lisp"
    "src/commands.lisp"
    "src/file-pattern.lisp" "src/file-walk.lisp" "src/file-search.lisp"
    "src/file-edit.lisp" "src/file-ops.lisp"
    "src/git-tools.lisp" "src/executable-tools.lisp" "src/process-tools.lisp"
    "src/file-tools.lisp" "src/cli-mcp.lisp"
    "src/cli-codex.lisp" "src/cli-agy.lisp" "src/cli-claude.lisp"
    "src/ecosystem.lisp" "src/lisp-runtime.lisp"
    "src/body.lisp"
    "src/benchmark.lisp" "src/web.lisp"))

(defvar *infinity-live-reload-p* nil)
(defvar *lisp-loading-source-path* nil)
(defvar *infinity-source-root*
  (make-pathname :directory (butlast (pathname-directory *load-truename*)) :name nil :type nil
                 :version nil :defaults *load-truename*)
  "Directory that holds src/: the body this image was loaded from.")

(with-compilation-unit ()
  (dolist (rel +core-source-files+)
    (let ((file (subseq rel 4))
          (*lisp-loading-source-path* rel))
      (load (merge-pathnames file *load-truename*) :external-format :utf-8)
      (when (string= rel "src/json.lisp")
        (import (mapcar (lambda (name) (find-symbol name "INFINITY-JSON"))
                        '("JOBJ" "JSON-ENCODE" "JSON-DECODE"))
                :cl-user)))))

(unless *infinity-live-reload-p*
  (install-thread-failure-guard)
  (initialize-runtime-revision)
  (load-infinity-extensions)
  (ecosystem-sync-extensions)
  (refresh-command-prompts))
