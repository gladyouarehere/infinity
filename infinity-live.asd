(asdf:defsystem "infinity-live"
  :description "SBCL live image evaluation and private Unix socket transport"
  :serial t
  :components ((:file "src/json")
               (:file "src/live-dev")))
