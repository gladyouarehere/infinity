(in-package :cl-user)

(defparameter +evaluation-agent-model+ "tencent/hy4-flash")
(defparameter +evaluation-agent-effort+ "max")

(defun evaluation-agent-transport (key request emit)
  (setf (gethash "provider" request) (jobj "require_parameters" :true))
  (openrouter-transport key request emit))
