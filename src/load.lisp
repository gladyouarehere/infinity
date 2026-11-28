(in-package :cl-user)

(dolist (file '("json.lisp" "journal.lisp" "provider.lisp" "file-pattern.lisp" "file-walk.lisp"
                "file-search.lisp" "file-edit.lisp" "executable-tools.lisp" "file-tools.lisp" "decision.lisp" "body.lisp" "http.lisp" "web.lisp"))
  (load (merge-pathnames file *load-truename*) :external-format :utf-8))
