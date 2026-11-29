(in-package #:infinity-desktop)

(defun run-desktop-view-tests ()
  (let ((view (make-chat-view :session "desktop-test" :pid 1)))
    (flet ((emit (id event turn &rest fields)
             (chat-notify view :event
                          (apply #'jobj "id" id "event" event "task_id" "foreground" "turn_id" turn fields))))
      (emit 1 "prompt.accepted" "u1" "text" "one")
      (assert (equal "foreground" (chat-stop-target view)))
      (emit 2 "assistant.delta" "u1" "message_id" "r1" "text" "stale")
      (emit 3 "assistant.reset" "u1" "message_id" "r1")
      (assert (= (length (chat-view-rows view)) 1))
      (emit 4 "assistant.delta" "u1" "message_id" "r1" "text" "**new")
      (emit 5 "assistant.delta" "u1" "message_id" "r1" "text" " reply**")
      (emit 5 "assistant.delta" "u1" "message_id" "r1" "text" "duplicate")
      (let ((rows (chat-view-rows view)))
        (assert (= (length rows) 2))
        (assert (equal "**new reply**" (chat-row-source (aref rows 1)))))
      ;; After assistant.reset + intervening tool calls, the final reply must appear AFTER the tools.
      (emit 6 "prompt.accepted" "u6" "text" "two")
      (assert (equal "u1" (chat-stop-target view)))
      (emit 7 "assistant.completed" "u1" "message_id" "r1" "text" "**final**")
      (assert (equal "foreground" (chat-stop-target view)))
      (emit 8 "assistant.delta" "u6" "message_id" "r2" "text" "narrated")
      (emit 9 "assistant.reset" "u6" "message_id" "r2")
      (emit 10 "command.started" "u6" "call_id" "c1" "command" "file" "op" "read" "summary" "a.lisp")
      (emit 11 "command.finished" "u6" "call_id" "c1" "command" "file" "op" "read" "status" "ok" "elapsed_ms" 3 "summary" "a.lisp")
      (emit 12 "assistant.completed" "u6" "message_id" "r2" "text" "real final reply")
      (let* ((rows (chat-view-rows view))
             (n (length rows))
             (last-row (aref rows (1- n)))
             (prev-row (aref rows (- n 2))))
        (assert (eq :reply (chat-row-kind last-row)))
        (assert (equal "real final reply" (chat-row-source last-row)))
        (assert (eq :tool (chat-row-kind prev-row)))
        (dotimes (i n) (assert (= i (chat-row-index (aref rows i))))))
      (emit 13 "prompt.accepted" "u13" "text" "three")
      (emit 14 "task.status" "u13" "message_id" "r3" "status" "cancelled" "error" "Stopped by user.")
      (assert (null (chat-stop-target view)))
      (chat-notify view :snapshot
                   (jobj "session_id" "desktop-test" "pid" 1 "cursor" 14
                         "active_task" (jobj "turn_id" "u13")
                         "events" (vector (jobj "event" "task.status" "status" "cancelled" "turn_id" "u13"))))
      (assert (null (chat-stop-target view)))))
  (assert (equalp #("foo" "bar" "" "baz") (chat-plain-lines (format nil "foo bar~%~%baz") 3)))
  (let ((rows (vector (make-chat-row :bottom 30.0f0) (make-chat-row :bottom 70.0f0))))
    (assert (= 1 (chat-first-visible rows 30.0f0)))
    (assert (= 2 (chat-first-visible rows 100.0f0))))
  ;; chat-row-accent always returns a 3-element (R G B) list, including fallback branch.
  (iui:ensure-library)
  (dolist (kind '(:prompt :reply :tool :error :revision :other))
    (let ((accent (chat-row-accent kind)))
      (assert (and (listp accent) (= 3 (length accent)) (every #'integerp accent)))
      (destructuring-bind (r g b) accent
        (assert (and (<= 0 r 255) (<= 0 g 255) (<= 0 b 255))))))
  ;; call-on-desktop-thread returns values and propagates errors from background threads.
  (let ((saved-dispatch *desktop-dispatch*))
    (unwind-protect
         (progn
           (setf *desktop-dispatch*
                 (lambda (update)
                   (sb-thread:make-thread (lambda () (funcall update nil)) :name "test-mock-ui")))
           (let ((out nil)
                 (err-caught nil))
             (sb-thread:join-thread
              (sb-thread:make-thread
               (lambda () (setf out (call-on-desktop-thread (lambda () (+ 20 22)))))))
             (assert (= 42 out))
             (sb-thread:join-thread
              (sb-thread:make-thread
               (lambda ()
                 (handler-case
                     (call-on-desktop-thread (lambda () (error "boom-desktop-sync")))
                   (error (c) (setf err-caught (search "boom-desktop-sync" (princ-to-string c))))))))
             (assert err-caught)))
      (setf *desktop-dispatch* saved-dispatch)))
  ;; reload-desktop-file compiles, loads, and cleans up its temp FASL directory.
  (let* ((tmp-dir (sb-posix:mkdtemp "/tmp/infinity-view-reload-test.XXXXXX"))
         (good-file (concatenate 'string tmp-dir "/good.lisp"))
         (bad-file (concatenate 'string tmp-dir "/bad.lisp"))
         (before (directory "/tmp/infinity-desktop-fasl.*/")))
    (unwind-protect
         (progn
           (with-open-file (out good-file :direction :output :if-exists :supersede)
             (format out "(in-package #:infinity-desktop)~%(defparameter *reload-smoke-val* 99)~%"))
           (let ((res (reload-desktop-file good-file)))
             (assert (eq t (getf res :ok)))
             (assert (= 99 (symbol-value (find-symbol "*RELOAD-SMOKE-VAL*" :infinity-desktop))))
             (assert (= (length before) (length (directory "/tmp/infinity-desktop-fasl.*/")))))
           (with-open-file (out bad-file :direction :output :if-exists :supersede)
             (format out "(in-package #:infinity-desktop)~%(defun broken ("))
           (assert (handler-case (progn (reload-desktop-file bad-file) nil)
                     (error () t)))
           (assert (= (length before) (length (directory "/tmp/infinity-desktop-fasl.*/")))))
      (ignore-errors (delete-file good-file))
      (ignore-errors (delete-file bad-file))
      (ignore-errors (sb-posix:rmdir tmp-dir))))
  t)
