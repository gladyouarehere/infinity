(require :asdf)
(load "src/load.lisp")
(let* ((session (open-session #P".infinity/"))
       (cold (equal "cold" (uiop:getenv "INFINITY_PROBE_PHASE")))
       (marked nil)
       (calls (list)))
  (labels ((edit (path before after)
             (loop for apply in '(:false :true)
                   collect (concatenate 'string +file-tool-prefix+
                             (json-encode (jobj "op" "edit" "path" path "pattern" before
                                                "replacement" after "apply" apply))))))
    (unless cold
      ;; Add a machine-readable version to the editor's successful responses,
      ;; then activate the change live inside the running SBCL image.
      (setf calls (append (edit "src/file-edit.lisp" "\"changed_lines\" changed"
                                "\"editor_version\" 2 \"changed_lines\" changed")
                          (list (concatenate 'string +lisp-tool-prefix+
                                             (json-encode (jobj "op" "activate"
                                                                "paths" #("src/file-edit.lisp")
                                                                "summary" "Add editor_version 2")))))))
    (setf calls (append calls (edit "example.txt" (if cold "second" "first")
                                    (if cold "third" "second"))))
    (unwind-protect
         (run-model-step session (accept-prompt session "scripted" "Exercise the editor")
           (lambda (request emit)
             (let* ((messages (gethash "messages" request))
                    (last (gethash "content" (aref messages (1- (length messages))))))
               (when (and (search "\"editor_version\":2" last)
                          (search "\"applied\":true" last)
                          (search "\"example.txt\"" last))
                 (setf marked t)))
             (funcall emit :text (or (pop calls) "done"))
             (funcall emit :done nil))
           (constantly nil))
      (close-session session)))
  (format t "~&~A~%" (json-encode (jobj "updated_editor_used"
    (if (and marked (equal (uiop:read-file-line "example.txt") (if cold "third" "second")))
        :true :false)))))
