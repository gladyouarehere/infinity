;;; Loaded by the common evaluation driver for both harness revisions.
(in-package :cl-user)

(defparameter *benchmark-remaining* (parse-integer (uiop:getenv "INFINITY_TOKEN_BUDGET")))
(defparameter *benchmark-lock* (sb-thread:make-mutex))
(setf +evaluation-agent-model+ (uiop:getenv "INFINITY_BENCH_MODEL")
      +evaluation-agent-effort+ (uiop:getenv "INFINITY_BENCH_EFFORT"))

(defun evaluation-agent-transport (key request emit)
  ;; Parent and delegated transports share one allowance. Reserve conservatively
  ;; for byte-level tokenization and chat framing, then charge measured usage.
  (sb-thread:with-mutex (*benchmark-lock*)
    (let* ((input (+ 512 (length (sb-ext:string-to-octets (json-encode request)
                                                          :external-format :utf-8))))
           (output (min 8192 (- *benchmark-remaining* input))))
      (unless (plusp output)
        (error "Issue token budget exhausted"))
      (setf (gethash "max_tokens" request) output
            (gethash "provider" request) (jobj "require_parameters" :true))
      ;; Freeze further spending if the provider fails before returning usage.
      (let ((before *benchmark-remaining*))
        (setf *benchmark-remaining* 0)
        (multiple-value-prog1
            (provider-transport "https://openrouter.ai/api/v1/chat/completions" key request emit)
          (let ((used (and (hash-table-p *provider-usage*)
                           (gethash "total_tokens" *provider-usage*))))
            (unless (and (integerp used) (<= 0 used before))
              (error "Invalid or over-budget provider accounting"))
            (setf *benchmark-remaining* (- before used))))))))
