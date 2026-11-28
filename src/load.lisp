(in-package :cl-user)

(eval-when (:compile-toplevel :load-toplevel :execute)
  (require :sb-posix)
  (require :sb-bsd-sockets)
  (require :sb-introspect))

(with-compilation-unit ()
  (dolist (file '("json.lisp" "journal.lisp" "http.lisp" "provider.lisp" "cli-rpc.lisp"
                  "cli-codex.lisp" "cli-agy.lisp" "cli-claude.lisp"
                  "commands.lisp"
                  "file-pattern.lisp" "file-walk.lisp" "file-search.lisp"
                  "file-edit.lisp" "file-ops.lisp"
                  "git-tools.lisp" "executable-tools.lisp" "process-tools.lisp"
                  "file-tools.lisp" "ecosystem.lisp" "lisp-runtime.lisp"
                  "decision.lisp" "body.lisp"
                  "benchmark.lisp" "web.lisp"))
    (load (merge-pathnames file *load-truename*) :external-format :utf-8)))

(load-infinity-extensions)
(initialize-runtime-revision)
(ecosystem-sync-extensions)
(refresh-command-prompts)
