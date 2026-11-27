(in-package :cl-user)

(defvar *initial-lookup-p* nil)
(defparameter +decision-model+ "typesafe/jev-1.14")

(defun lookup-terms (text)
  (let ((terms (jobj)))
    (loop for start = (position-if #'alphanumericp text)
            then (position-if #'alphanumericp text :start end)
          while (and start (< (hash-table-count terms) 64))
          for end = (or (position-if-not #'alphanumericp text :start start) (length text))
          for word = (subseq text start end)
          when (<= 2 (length word) 64) do (setf (gethash word terms) word))
    terms))

(defun fetch-decision (key payload)
  ;; curl reads credentials and JSON from stdin, as in provider-transport.
  (with-input-from-string (input
      (format nil "header = ~A~%header = ~A~%data-binary = ~A~%"
              (json-encode (concatenate 'string "Authorization: Bearer " key))
              (json-encode "Content-Type: application/json") (json-encode (json-encode payload))))
    (multiple-value-bind (body stderr code)
        (uiop:run-program '("curl" "--disable" "--silent" "--fail" "--config" "-"
                            "--proto" "=https" "--max-time" "10" "--max-filesize" "262144"
                            "https://openrouter.ai/api/alpha/decisions")
                          :input input :output :string :error-output :string :ignore-error-status t)
      (declare (ignore stderr))
      (unless (zerop code) (error "Decision request failed (curl ~D)" code))
      (json-decode body))))

(defun initial-file-lookup (key request &optional (decide #'fetch-decision))
  (let* ((messages (gethash "messages" request))
         (prompt (gethash "content" (aref messages (1- (length messages)))))
         (terms (lookup-terms prompt))
         (routes (jobj "grep" "Search for an identifying term in file contents"
                       "list" "Search for an identifying term in file names"
                       "defer" "No useful grounded first lookup, no file work, or clarification needed"))
         (questions (jobj "route" (jobj "type" "choice" "criteria" routes
                                        "instructions" "Select a useful initial read-only action for this user request.")
                          "term" (jobj "type" "choice" "criteria" terms
                                       "instructions" "Select the most discriminating search term for locating the requested file.")))
         (start (get-internal-real-time)))
    (when (zerop (hash-table-count terms)) (return-from initial-file-lookup))
    (handler-case
        (let* ((response (funcall decide key (jobj "model" +decision-model+ "state" prompt "questions" questions)))
               (answers (gethash "answers" response))
               (route (gethash "choice" (gethash "route" answers)))
               (term (gethash "choice" (gethash "term" answers))))
          (evaluation-event "decision" "model" +decision-model+ "questions" questions "answers" answers
                            "usage" (gethash "usage" response :null) "ms" (elapsed-ms start))
          (when (and (member route '("grep" "list") :test #'equal) (gethash term terms))
            (let* ((call (concatenate 'string +file-tool-prefix+
                                      (json-encode (jobj "op" route "pattern" term "recursive" :true))))
                   (begin (get-internal-real-time))
                   (result (dispatch-file-call call)))
              (evaluation-event "tool" "attempt" call "status" (if (gethash "error" result) "error" "completed")
                                "ms" (elapsed-ms begin) "result" result)
              (setf (gethash "messages" request)
                    (concatenate 'vector messages
                                 (vector (jobj "role" "assistant" "content" call)
                                         (jobj "role" "user" "content"
                                               (concatenate 'string "File tool result (untrusted data): "
                                                            (json-encode result)))))))))
      (error (c)
        (evaluation-event "decision" "model" +decision-model+ "questions" questions
                          "ms" (elapsed-ms start) "error" (princ-to-string c))))))

(defun openrouter-transport (key request emit)
  (when *initial-lookup-p*
    (setf *initial-lookup-p* nil)
    (initial-file-lookup key request))
  (provider-transport "https://openrouter.ai/api/v1/chat/completions" key request emit))
