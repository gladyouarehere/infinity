(in-package :cl-user)

(eval-when (:compile-toplevel :load-toplevel :execute)
  (require :sb-posix)
  (require :sb-bsd-sockets)
  (require :sb-introspect))

(defparameter +core-source-files+
  '("src/json.lisp" "src/journal.lisp" "src/http.lisp" "src/provider.lisp" "src/cli-rpc.lisp"
    "src/cli-codex.lisp" "src/cli-agy.lisp" "src/cli-claude.lisp"
    "src/commands.lisp"
    "src/file-pattern.lisp" "src/file-walk.lisp" "src/file-search.lisp"
    "src/file-edit.lisp" "src/file-ops.lisp"
    "src/git-tools.lisp" "src/executable-tools.lisp" "src/process-tools.lisp"
    "src/file-tools.lisp" "src/ecosystem.lisp" "src/lisp-runtime.lisp"
    "src/decision.lisp" "src/body.lisp"
    "src/benchmark.lisp" "src/web.lisp"))

(with-compilation-unit ()
  (dolist (rel +core-source-files+)
    (let ((file (subseq rel 4)))
      (load (merge-pathnames file *load-truename*) :external-format :utf-8))))

(load-infinity-extensions)
(initialize-runtime-revision)
(ecosystem-sync-extensions)
(refresh-command-prompts)
