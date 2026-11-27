(require :asdf)
(load (merge-pathnames "../src/load.lisp" *load-truename*))

(defun service-config (role retries)
  (format nil "role=~A~%retries=~D~%timeout=30~%" role retries))

(defun live-file-task (key model)
  (let* ((target "services/east.conf")
         (decoy "services/west.conf")
         (session (open-session #P".infinity/"))
         (prompt "Find the config for the billing service. Change its retries setting from 2 to 4, preserving all other settings and files. Report the relative path you changed.")
         (start (get-internal-real-time)))
    (unwind-protect
         (progn
           (ensure-directories-exist target)
           (with-open-file (out target :direction :output) (write-string (service-config "billing" 2) out))
           (with-open-file (out decoy :direction :output) (write-string (service-config "shipping" 2) out))
           (let ((event (run-model-step session (accept-prompt session model prompt)
                                        (lambda (request emit)
                                          (let ((last (elt (gethash "messages" request)
                                                           (1- (length (gethash "messages" request))))))
                                            (when (search "File tool result" (gethash "content" last))
                                              (format t "~&~A~%" (gethash "content" last))))
                                          (openrouter-transport key request emit))
                                        (constantly nil))))
             (unless (equal "assistant.completed" (gethash "event" event))
               (error "Agent turn failed: ~A" (gethash "error" event)))
             (unless (equal (service-config "billing" 4) (uiop:read-file-string target))
               (error "Billing config differs from the expected file. Actual: ~S. Agent reply: ~S"
                      (uiop:read-file-string target) (gethash "text" event)))
             (unless (equal (service-config "shipping" 2) (uiop:read-file-string decoy))
               (error "The shipping config changed."))
             (unless (search target (gethash "text" event))
               (error "The final reply omitted the changed path."))
             (format t "PASS ~A found and updated billing, preserved shipping, and reported ~A (~,2F s).~%"
                     model target (/ (- (get-internal-real-time) start)
                                     (float internal-time-units-per-second)))))
      (close-session session))))

(handler-case
    (multiple-value-bind (key model) (openrouter-settings (merge-pathnames "../.env" (uiop:pathname-directory-pathname *load-truename*)))
      (let ((dir (uiop:ensure-directory-pathname
                  (uiop:run-program '("mktemp" "-d" "/tmp/infinity-live-agent.XXXXXXXX")
                                    :output '(:string :stripped t)))))
        (unwind-protect (uiop:with-current-directory (dir) (live-file-task key model))
          (uiop:delete-directory-tree dir :validate t))))
  (error (condition)
    (format *error-output* "FAIL ~A~%" condition)
    (uiop:quit 1)))
