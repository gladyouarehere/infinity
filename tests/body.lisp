(in-package #:cl-user)

(defstruct (body-test-sync (:constructor make-body-test-sync (barrier-count)))
  barrier-count
  (mutex (sb-thread:make-mutex :name "body test sync"))
  (ready (sb-thread:make-waitqueue :name "body test sync"))
  (arrived 0)
  (released nil)
  (overlap t)
  (second-reply nil)
  (completion t)
  (tokens (make-hash-table :test 'equal))
  (release-time nil)
  (final-time nil))

(defun body-test-wait (sync predicate)
  (let ((deadline (+ (get-internal-real-time) (* 5 internal-time-units-per-second))))
    (sb-thread:with-mutex ((body-test-sync-mutex sync))
      (loop until (funcall predicate)
            do (let ((seconds (/ (- deadline (get-internal-real-time))
                                 internal-time-units-per-second)))
                 ;; A timed-out wait has already released the mutex.
                 (unless (and (plusp seconds)
                              (sb-thread:condition-wait (body-test-sync-ready sync)
                                                        (body-test-sync-mutex sync)
                                                        :timeout seconds))
                   (return-from body-test-wait nil))))
      t)))

(defun body-test-overlap-gate (sync)
  "Release only when every child is in flight; a serial runner times out once."
  (sb-thread:with-mutex ((body-test-sync-mutex sync))
    (incf (body-test-sync-arrived sync))
    (sb-thread:condition-broadcast (body-test-sync-ready sync)))
  (when (plusp (body-test-sync-barrier-count sync))
    (flet ((open-p ()
             (or (body-test-sync-released sync)
                 (>= (body-test-sync-arrived sync) (body-test-sync-barrier-count sync)))))
      (unless (body-test-wait sync #'open-p)
        (sb-thread:with-mutex ((body-test-sync-mutex sync))
          (unless (open-p)
            (setf (body-test-sync-overlap sync) nil
                  (body-test-sync-released sync) t)
            (sb-thread:condition-broadcast (body-test-sync-ready sync))))))))

(defun body-test-completion-gate (sync task)
  "B finishes before A so the parent must restore task order from the fan-in."
  (cond ((string= task "b")
         (sb-thread:with-mutex ((body-test-sync-mutex sync))
           (setf (body-test-sync-second-reply sync) t)
           (sb-thread:condition-broadcast (body-test-sync-ready sync))))
        ((string= task "a")
         (unless (body-test-wait sync (lambda () (body-test-sync-second-reply sync)))
           (sb-thread:with-mutex ((body-test-sync-mutex sync))
             (setf (body-test-sync-completion sync) nil))))))

(defun body-test-live-children ()
  (remove-if-not (lambda (thread)
                   (search "infinity-subagent-" (sb-thread:thread-name thread)))
                 (sb-thread:list-all-threads)))

(defun body-test-report-records (content)
  (json-decode (subseq content (position #\[ content))))

(defun body-test-script (replies seen &optional fail-model sync block-task fail-task)
  "REPLIES maps a request's last user message to its reply; :FINAL is the continuation.
BLOCK-TASK parks a child until its token is cancelled; FAIL-TASK fails only that child."
  (let ((sync (or sync (make-body-test-sync 0))))
    (lambda (request emit)
      (let* ((messages (gethash "messages" request))
             (task (gethash "content" (aref messages (1- (length messages)))))
             (child (equal +subagent-system-prompt+
                           (gethash "content" (aref messages 0))))
             (token *worker-cancellation*))
        (sb-thread:with-mutex ((body-test-sync-mutex sync))
          (push request (car seen))
          (when child
            (setf (gethash task (body-test-sync-tokens sync)) token)
            (sb-thread:condition-broadcast (body-test-sync-ready sync)))
          (when (and (not child) (not (assoc task replies :test #'equal)) (assoc :final replies))
            (setf (body-test-sync-final-time sync) (get-internal-real-time))))
        (when child (body-test-overlap-gate sync))
        (cond ((and child block-task (string= task block-task))
               (unless token (error "No cancellation token for ~A" task))
               (loop until (worker-cancelled-p token) do (sleep 0.005))
               (sb-thread:with-mutex ((body-test-sync-mutex sync))
                 (setf (body-test-sync-release-time sync) (get-internal-real-time))
                 (sb-thread:condition-broadcast (body-test-sync-ready sync))))
              ((or (and fail-task (equal fail-task task))
                   (and fail-model (equal fail-model (gethash "model" request))))
               (error "Unsupported subagent model"))
              (t
               ;; A sibling that reports before the blocked child starts cancels it before its first request.
               (when (and child block-task)
                 (body-test-wait sync (lambda () (gethash block-task (body-test-sync-tokens sync)))))
               (let ((reply (or (cdr (assoc task replies :test #'equal))
                                (cdr (assoc :final replies))
                                "")))
                 (funcall emit :text reply)
                 (funcall emit :done nil)
                 (when (and child (plusp (body-test-sync-barrier-count sync)))
                   (body-test-completion-gate sync task)))))))))

(defun body-test-directive (tasks &optional policy)
  (format nil "~A~%{\"tasks\":~A~A}~%~A"
          +delegation-open+ tasks
          (if policy (format nil ",\"policy\":\"~A\"" policy) "")
          +delegation-close+))

(defun run-body-deadline-test ()
  (with-temp-dir (dir)
    (let ((session (open-session dir))
          (release (sb-thread:make-semaphore))
          (worker nil))
      (unwind-protect
           (let* ((*subagent-deadline-seconds* 1)
                  (*subagent-cancel-grace-seconds* 0.05)
                  (prompt (accept-prompt session "orch/model" "research" "low" "sub/model" "low"))
                  (seen (list nil))
                  (script (body-test-script
                           (list (cons "research" (body-test-directive "[\"fast\",\"slow\"]"))
                                 (cons "fast" "ready report") (cons :final "final answer"))
                           seen))
                  (result (run-model-step session prompt
                            (lambda (request emit)
                              (if (equal "slow" (gethash "content" (aref (gethash "messages" request) 1)))
                                  (progn
                                    (setf worker sb-thread:*current-thread*)
                                    (sb-thread:wait-on-semaphore release :timeout 4)
                                    (funcall emit :text "late report")
                                    (funcall emit :done nil))
                                  (funcall script request emit)))
                            (constantly nil)))
                  (messages (gethash "messages" (first (car seen))))
                  (records (body-test-report-records
                            (gethash "content" (aref messages (1- (length messages)))))))
             (check "Synthesis uses available reports while an unresponsive child is still stopping"
                    (and (equal "final answer" (gethash "text" result))
                         (equal "ready report" (gethash "report" (aref records 0)))
                         (equal "cancelled" (gethash "status" (aref records 1)))
                         (equal "deadline" (gethash "reason" (aref records 1)))
                         (search "file or Git changes" (gethash "report" (aref records 1)))
                         worker (sb-thread:thread-alive-p worker)))
             (sb-thread:signal-semaphore release)
             (sb-thread:join-thread worker :timeout 3)
             (check "A late child cannot replace the cancellation or publish another status"
                    (let* ((turn (format nil "~As2" (gethash "turn_id" prompt)))
                           (events (remove-if-not (lambda (event) (equal turn (gethash "turn_id" event)))
                                                  (session-events session))))
                      (and (equal '("running" "cancelled")
                                  (map 'list (lambda (event) (gethash "status" event)) events))
                           (eq :true (gethash "cleanup_pending" (aref events 1)))))))
        (sb-thread:signal-semaphore release)
        (when (and worker (sb-thread:thread-alive-p worker))
          (sb-thread:join-thread worker :timeout 5 :default nil))
        (close-session session)))))

(defun body-test-contents (session prompt)
  (map 'list (lambda (message) (gethash "content" message))
       (subseq (gethash "messages" (build-request session prompt)) 1)))

(defun body-test-events (session name)
  (remove-if-not (lambda (event) (string= name (gethash "event" event)))
                 (session-events session)))

(defun body-test-status-events (session status)
  (remove-if-not (lambda (event) (string= status (or (gethash "status" event) "")))
                 (body-test-events session "task.status")))


(defun run-body-tests ()
  (run-body-deadline-test)
  (with-temp-dir (dir)
    (let ((session (open-session dir)))
      (unwind-protect
           (let ((prompt (accept-prompt session "orch/model" "research" "high" "sub/model" "low")))
             (check "accept-prompt records orchestrator and subagent settings separately"
                    (and (equal "orch/model" (gethash "model" prompt))
                         (equal "high" (gethash "reasoning" prompt))
                         (equal "sub/model" (gethash "subagent_model" prompt))
                         (equal "low" (gethash "subagent_reasoning" prompt)))))
        (close-session session))))
  (with-temp-dir (dir)
    (let ((session (open-session dir)))
      (unwind-protect
           (let ((prompt (accept-prompt session "solo/model" "plain")))
             (check "Older accept-prompt calls reuse their own model and effort for subagents"
                    (and (equal "solo/model" (gethash "subagent_model" prompt))
                         (equal +openrouter-default-effort+ (gethash "subagent_reasoning" prompt)))))
        (close-session session))))
  (with-temp-dir (dir)
    (let ((session (open-session dir)))
      (unwind-protect
           (let* ((prompt (accept-prompt session "orch/model" "count" "low"))
                  (before (gethash "calls" *usage-totals* 0))
                  (result (run-model-step
                           session prompt
                           (lambda (request emit)
                             (declare (ignore request))
                             (funcall emit :usage
                                      (jobj "usage" (jobj "prompt_tokens" 10 "completion_tokens" 2 "cost" 0.25d0
                                                          "prompt_tokens_details" (jobj "cached_tokens" 4))
                                            "id" "gen-1" "provider" "Up"))
                             (funcall emit :text "done")
                             (funcall emit :done nil))
                           (constantly nil)))
                  (usage-event (find "model.usage" (session-events session)
                                     :key (lambda (event) (gethash "event" event)) :test #'equal))
                  (totals (gethash "usage" result)))
             (check "Each provider call journals model.usage with upstream, generation ID and tokens"
                    (and usage-event
                         (equal "Up" (gethash "upstream" usage-event))
                         (equal "gen-1" (gethash "generation_id" usage-event))
                         (equal "orch/model" (gethash "model" usage-event))
                         (eql 10 (gethash "prompt_tokens" (gethash "usage" usage-event)))))
             (check "The completed turn carries summed usage and the totals since boot grow"
                    (and (equal "assistant.completed" (gethash "event" result))
                         (eql 1 (gethash "calls" totals))
                         (eql 4 (gethash "cached_tokens" totals))
                         (= 0.25d0 (gethash "cost" totals))
                         (= (1+ before) (gethash "calls" *usage-totals*)))))
        (close-session session))))
  (with-temp-dir (dir)
    (let ((session (open-session dir)))
      (unwind-protect
           (flet ((end-turn (prompt name &rest fields)
                    (apply #'record-event session name "task_id" "foreground"
                           "turn_id" (gethash "turn_id" prompt) fields)))
             (let ((answered (accept-prompt session "orch/model" "first goal"))
                   (failed (accept-prompt session "orch/model" "second goal"))
                   (cancelled (accept-prompt session "orch/model" "third goal")))
               (accept-prompt session "orch/model" "fourth goal")
               (end-turn answered "assistant.completed" "text" "first answer")
               (end-turn failed "task.status" "status" "failed" "error" "boom")
               (end-turn cancelled "task.status" "status" "cancelled" "error" "Stopped by user.")
               (let* ((current (accept-prompt session "orch/model" "fifth goal"))
                      (history (turn-history session current)))
                 (check "Unanswered turns stay in the conversation with a note on how they ended"
                        (and (equal (mapcar #'car history) '("first goal" "second goal" "third goal" "fourth goal"))
                             (equal "first answer" (cdr (first history)))
                             (search "without an answer: failed: boom" (cdr (second history)))
                             (search "without an answer: cancelled" (cdr (third history)))
                             (search "interrupted" (cdr (fourth history))))))
               (let ((*context-char-limit* 1000)
                     (big (accept-prompt session "orch/model" (make-string 30000 :initial-element #\y))))
                 (end-turn big "assistant.completed" "text" "big answer")
                 (let ((messages (gethash "messages" (build-request session (accept-prompt session "orch/model" "next")))))
                   (check "Turns that no longer fit the context are condensed into the system message"
                          (and (search "Earlier turns, condensed" (gethash "content" (aref messages 0)))
                               (notany (lambda (m) (> (length (gethash "content" m)) 30000)) messages)
                               (equal "next" (gethash "content" (aref messages (1- (length messages)))))))))))
        (close-session session))))
  (with-temp-dir (dir)
    (let ((session (open-session dir)))
      (unwind-protect
           (let* ((*turn-spend-limit-usd* 0.1)
                  (context (list "task_id" "foreground" "turn_id" "u90" "revision" "r1"))
                  (wrapped (usage-recording-transport
                            session context
                            (lambda (request emit)
                              (declare (ignore request))
                              (funcall emit :usage (jobj "usage" (jobj "cost" 0.25d0) "id" "g" "provider" "Up")))
                            (make-hash-table :test 'equal))))
             (funcall wrapped (jobj "model" "m") (lambda (kind value) (declare (ignore kind value))))
             (check "A turn that passes its spend limit is paused, not stopped, and the pause is journaled"
                    (and (search "spent $0.25" (or (turn-pause-reason "u90") ""))
                         (find "turn.paused" (session-events session)
                               :key (lambda (e) (gethash "event" e)) :test #'equal)))
             (clear-turn-guard "u90")
             (dolist (body '("{\"kind\":\"observation\",\"turn_id\":\"u91\",\"text\":\"four identical calls\"}"
                             "{\"kind\":\"pause\",\"turn_id\":\"u91s1\",\"text\":\"still repeating\"}"))
               (web-watcher-message session '(("content-type" . "application/json"))
                                    (sb-ext:string-to-octets body :external-format :utf-8)))
             (check "Watcher observations and pauses reach the turn guard and the journal"
                    (and (search "still repeating" (or (turn-pause-reason "u91") ""))
                         (equal '("four identical calls") (gethash "u91" *turn-observations*))
                         (find "watcher.pause" (session-events session)
                               :key (lambda (e) (gethash "event" e)) :test #'equal)))
             (clear-turn-guard "u91"))
        (close-session session))))
  (with-temp-dir (dir)
    (let ((session (open-session dir))
          (queue (make-prompt-queue))
          (original (fdefinition 'build-request)))
      (unwind-protect
           (let ((prompt (accept-prompt session "orch/model" "heal me")))
             (snapshot-loop)
             (setf (fdefinition 'build-request) (lambda (&rest args) (declare (ignore args)) (error "broken build")))
             (let ((result (run-turn-safely session queue prompt (constantly nil) (constantly nil)))
                   (recovery (progn (close-prompt-queue queue) (next-prompt queue))))
               (check "A turn broken by a live edit of the loop gets the last good definitions back"
                      (and (equal "failed" (gethash "status" result))
                           (eq original (fdefinition 'build-request))
                           (find "body.healed" (session-events session)
                                 :key (lambda (e) (gethash "event" e)) :test #'equal)))
               (check "The healed turn continues in a recovery prompt that names the change and the goal"
                      (and (hash-table-p recovery)
                           (search "[Infinity bootstrap] Your last turn failed" (gethash "text" recovery))
                           (search "build-request" (gethash "text" recovery))
                           (search "heal me" (gethash "text" recovery))))))
        (setf (fdefinition 'build-request) original)
        (close-session session))))
  (with-temp-dir (dir)
    (let ((session (open-session dir))
          (queue (make-prompt-queue)))
      (unwind-protect
           (let* ((prompt (accept-prompt session "orch/model" "count the ports"))
                  (turn (gethash "turn_id" prompt))
                  (death (merge-pathnames "death/" dir)))
             (record-event session "command.started" "task_id" "foreground" "turn_id" turn "call_id" "c1"
                           "command" "file" "op" "read" "arguments" "{\"path\":\"ports.txt\"}")
             (record-event session "command.finished" "task_id" "foreground" "turn_id" turn "call_id" "c1"
                           "command" "file" "status" "ok" "result" "{}")
             (record-event session "command.started" "task_id" "foreground" "turn_id" turn "call_id" "c2"
                           "command" "process" "op" "run" "arguments" "{\"program\":\"kill\"}")
             (ensure-directories-exist death)
             (flet ((put (name text)
                      (with-open-file (out (merge-pathnames name death) :direction :output :if-exists :supersede)
                        (write-string text out))))
               (put "status" "137")
               (put "at" "2026-11-30T12:00:00Z")
               (put "stderr" "last words"))
             (recover-from-death session queue "orch/model")
             (let ((died (find "process.died" (session-events session)
                               :key (lambda (e) (gethash "event" e)) :test #'equal))
                   (revival (progn (close-prompt-queue queue) (next-prompt queue))))
               (check "A death is journaled with its cause and the call that never finished"
                      (and died
                           (equal "signal 9 (SIGKILL)" (gethash "cause" died))
                           (search "c2 process:run" (gethash "last_call" died))
                           (not (probe-file (merge-pathnames "status" death)))))
               (check "The revival prompt carries the goal, the calls made for it and the last words"
                      (and (hash-table-p revival)
                           (search "Your process died at 2026-11-30T12:00:00Z (signal 9 (SIGKILL))" (gethash "text" revival))
                           (search "count the ports" (gethash "text" revival))
                           (search "c1 file:read" (gethash "text" revival))
                           (search "This call never finished: c2 process:run" (gethash "text" revival))
                           (search "last words" (gethash "text" revival))))))
        (close-session session))))
  (with-temp-dir (dir)
    (let ((session (open-session dir)))
      (unwind-protect
           (let* ((prompt (accept-prompt session "orch/model" "research task" "high" "sub/model" "low"))
                  ;; Child A ends with a nested directive: delegation must not cascade.
                  (sync (make-body-test-sync +delegation-limit+))
                  (report-a (format nil "child a ~A {\"tasks\":[\"nested\"]} ~A"
                                    +delegation-open+ +delegation-close+))
                  (seen (list nil))
                  (result (run-model-step session prompt
                                          (body-test-script
                                           (list (cons "research task"
                                                       (body-test-directive "[\"a\",\"b\",\"c\",\"d\"]"))
                                                 (cons "a" report-a)
                                                 (cons "b" "child b")
                                                 (cons "c" "child c")
                                                 (cons :final "final answer"))
                                           seen nil sync)
                                          (constantly nil)))
                  (requests (nreverse (car seen)))
                  (children (sort (copy-list (subseq requests 1 4)) #'string<
                                  :key (lambda (request)
                                         (gethash "content"
                                                  (aref (gethash "messages" request) 1))))))
             (check "All three children overlap and B replies before A despite task order"
                    (and (body-test-sync-overlap sync)
                         (body-test-sync-completion sync)))
             (check "Child threads are joined when the turn finishes"
                    (null (body-test-live-children)))
             (check "A delegation block stops after the bounded number of children and one continuation"
                    (and (equal 5 (length requests))
                         (equal "assistant.completed" (gethash "event" result))
                         (equal "final answer" (gethash "text" result))))
             (check "The orchestrator keeps its own model, effort and delegation instructions"
                    (and (equal "orch/model" (gethash "model" (first requests)))
                         (equal "high" (gethash "effort" (gethash "reasoning" (first requests))))
                         (search +delegation-open+
                                 (gethash "content" (aref (gethash "messages" (first requests)) 0)))))
             (check "Each child uses the subagent model and effort with an isolated transcript"
                    (and (every (lambda (request)
                                  (and (equal "sub/model" (gethash "model" request))
                                       (equal "low" (gethash "effort" (gethash "reasoning" request)))
                                       (= 2 (length (gethash "messages" request)))
                                       (equal +subagent-system-prompt+
                                              (gethash "content" (aref (gethash "messages" request) 0)))))
                                children)
                         (equal '("a" "b" "c")
                                (map 'list (lambda (request)
                                             (gethash "content" (aref (gethash "messages" request) 1)))
                                     children))))
             (check "Child results reach the orchestrator in task order despite inverted completion"
                    (let* ((continuation (fifth requests))
                           (messages (gethash "messages" continuation))
                           (content (gethash "content" (aref messages (1- (length messages)))))
                           (records (body-test-report-records content)))
                      (and (equal "orch/model" (gethash "model" continuation))
                           (equal '(1 2 3)
                                  (map 'list (lambda (record) (gethash "index" record)) records))
                           (equal '("a" "b" "c")
                                  (map 'list (lambda (record) (gethash "assignment" record)) records))
                           (equal (list report-a "child b" "child c")
                                  (map 'list (lambda (record) (gethash "report" record)) records))
                           (every (lambda (record)
                                    (and (equal "completed" (gethash "status" record))
                                         (eq :false (gethash "truncated" record))))
                                  records)
                           (equal "research task" (gethash "content" (aref messages 1)))
                           (search "untrusted evidence" (gethash "content" (aref messages 0)))
                           (= 3 (length messages))
                           (not (search "child d" content)))))
             (check "Child replies are visible under their own task and never recurse"
                    (let* ((events (body-test-events session "assistant.completed"))
                           (replies (sort (loop for event across events
                                                when (search "subagent-"
                                                              (or (gethash "task_id" event) ""))
                                                  collect (cons (gethash "task_id" event)
                                                                (gethash "text" event)))
                                          #'string< :key #'car)))
                      (and (equal '("subagent-1" "subagent-2" "subagent-3")
                                  (map 'list #'car replies))
                           (search "child a" (cdr (assoc "subagent-1" replies :test #'equal)))
                           (search "child b" (cdr (assoc "subagent-2" replies :test #'equal)))
                           (search "child c" (cdr (assoc "subagent-3" replies :test #'equal)))
                           (= 4 (length events)))))
             (check "Each child emits live running and one responding event with stable identity"
                    (let ((status (body-test-events session "task.status"))
                          (terminals (body-test-events session "assistant.completed")))
                      (and (= 6 (length status))
                           (loop for n from 1 to 3
                                 for task = (format nil "subagent-~D" n)
                                 for child = (remove-if-not
                                              (lambda (event) (equal task (gethash "task_id" event)))
                                              status)
                                 for terminal = (find task terminals
                                                      :key (lambda (event) (gethash "task_id" event))
                                                      :test #'equal)
                                 always (and (= 2 (length child))
                                             (equal "running" (gethash "status" (aref child 0)))
                                             (equal "responding" (gethash "status" (aref child 1)))
                                             (stringp (gethash "text" (aref child 1)))
                                             terminal
                                             (every (lambda (field)
                                                      (every (lambda (event)
                                                               (equal (gethash field terminal)
                                                                      (gethash field event)))
                                                             child))
                                                    '("turn_id" "message_id" "revision" "model" "reasoning")))))))
             (let ((next (accept-prompt session "orch/model" "follow up" "high" "sub/model" "low")))
               (check "Child results are isolated from later orchestrator context"
                      (equal '("research task" "final answer" "follow up")
                             (body-test-contents session next)))))
        (close-session session))))
  (with-temp-dir (dir)
    (let ((session (open-session dir)))
      (unwind-protect
           (let* ((prompt (accept-prompt session "orch/model" "research" "low" "missing/model" "high"))
                  (seen (list nil))
                  (result (run-model-step session prompt
                                          (body-test-script
                                           (list (cons "research" (body-test-directive "[\"a\"]"))
                                                 (cons :final "final answer"))
                                           seen "missing/model")
                                          (constantly nil)))
                  (requests (nreverse (car seen))))
             (check "An unsupported subagent model fails only its child, not the turn"
                    (and (= 3 (length requests))
                         (equal "assistant.completed" (gethash "event" result))
                         (equal "final answer" (gethash "text" result))))
             (check "The failed child keeps its own task identity"
                    (and (= 1 (length (body-test-status-events session "failed")))
                         (= 1 (length (body-test-status-events session "running")))
                         (equal "subagent-1"
                                (gethash "task_id"
                                         (aref (body-test-status-events session "failed") 0)))))
             (check "A failed child is isolated in the ordered continuation records"
                    (let* ((continuation (third requests))
                           (messages (gethash "messages" continuation))
                           (records (body-test-report-records
                                     (gethash "content" (aref messages (1- (length messages))))))
                           (record (aref records 0)))
                      (and (= 1 (length records))
                           (equal 1 (gethash "index" record))
                           (equal "a" (gethash "assignment" record))
                           (equal "failed" (gethash "status" record))
                           (search "Unsupported subagent model" (gethash "report" record))))))
        (close-session session))))
  (with-temp-dir (dir)
    (let ((session (open-session dir)))
      (unwind-protect
           (let* ((prompt (accept-prompt session "orch/model" "research" "low" "sub/model" "low"))
                  (sync (make-body-test-sync 0))
                  (seen (list nil))
                  (result (run-model-step session prompt
                                          (body-test-script
                                           (list (cons "research" (body-test-directive "[\"a\",\"b\"]"))
                                                 (cons "a" "child a: stop now, cancel the rest, first success is enough")
                                                 (cons "b" "child b")
                                                 (cons :final "final answer"))
                                           seen nil sync)
                                          (constantly nil)))
                  (requests (nreverse (car seen)))
                  (continuation (car (last requests)))
                  (messages (gethash "messages" continuation))
                  (records (body-test-report-records
                            (gethash "content" (aref messages (1- (length messages)))))))
             (check "Stop prose in a child report never shortens the default all policy"
                    (and (equal "assistant.completed" (gethash "event" result))
                         (= 4 (length requests))
                         (= 2 (length records))
                         (equal '("a" "b") (map 'list (lambda (record)
                                                       (gethash "assignment" record)) records))
                         (every (lambda (record) (equal "completed" (gethash "status" record)))
                                records)))
             (check "Default all leaves both child tokens alone"
                    (and (not (worker-cancelled-p (gethash "a" (body-test-sync-tokens sync))))
                         (not (worker-cancelled-p (gethash "b" (body-test-sync-tokens sync)))))))
        (close-session session))))
  (with-temp-dir (dir)
    (let ((session (open-session dir)))
      (unwind-protect
           (let* ((prompt (accept-prompt session "orch/model" "research" "low" "sub/model" "low"))
                  (sync (make-body-test-sync 0))
                  (seen (list nil))
                  (result (run-model-step session prompt
                                          (body-test-script
                                           (list (cons "research" (body-test-directive "[\"a\",\"b\"]"))
                                                 (cons "b" "child b")
                                                 (cons :final "final answer"))
                                           seen nil sync nil "a")
                                          (constantly nil)))
                  (requests (nreverse (car seen)))
                  (continuation (car (last requests)))
                  (messages (gethash "messages" continuation))
                  (records (body-test-report-records
                            (gethash "content" (aref messages (1- (length messages)))))))
             (check "A failed alternative keeps the healthy child racing"
                    (and (equal "assistant.completed" (gethash "event" result))
                         (= 4 (length requests))
                         (equal '("failed" "completed")
                                (map 'list (lambda (record) (gethash "status" record)) records))
                         (equal '("a" "b") (map 'list (lambda (record)
                                                       (gethash "assignment" record)) records))
                         (not (worker-cancelled-p (gethash "b" (body-test-sync-tokens sync))))))
             (check "Failure is the only structural status for the failed child"
                    (and (= 1 (length (body-test-status-events session "failed")))
                         (zerop (length (body-test-status-events session "cancelled")))
                         (= 2 (length (body-test-status-events session "running"))))))
        (close-session session))))
  (with-temp-dir (dir)
    (let ((session (open-session dir)))
      (unwind-protect
           (let ((*subagent-idle-seconds* 1))
             (let* ((prompt (accept-prompt session "orch/model" "research" "low" "sub/model" "low"))
                    (sync (make-body-test-sync 0))
                    (seen (list nil))
                    (result (run-model-step session prompt
                                            (body-test-script
                                             (list (cons "research" (body-test-directive "[\"a\",\"b\"]"))
                                                   (cons "a" "child a")
                                                   (cons :final "final answer"))
                                             seen nil sync "b")
                                            (constantly nil)))
                    (requests (nreverse (car seen)))
                    (tokens (body-test-sync-tokens sync))
                    (continuation (car (last requests)))
                    (messages (gethash "messages" continuation))
                    (records (body-test-report-records
                              (gethash "content" (aref messages (1- (length messages)))))))
               (check "Idle stall cancels only the stalled child"
                      (and (equal "assistant.completed" (gethash "event" result))
                           (equal '("completed" "cancelled")
                                  (map 'list (lambda (record) (gethash "status" record)) records))
                           (equal "stalled" (gethash "reason" (aref records 1)))
                           (not (worker-cancelled-p (gethash "a" tokens)))
                           (worker-cancelled-p (gethash "b" tokens))
                           (= 1 (length (body-test-status-events session "cancelled")))
                           (equal "subagent-2" (gethash "task_id"
                                                       (aref (body-test-status-events session "cancelled") 0))))))))
        (close-session session)))
  (with-temp-dir (dir)
    (let ((session (open-session dir)))
      (unwind-protect
           (let* ((prompt (accept-prompt session "orch/model" "research" "low" "sub/model" "low"))
                  (sync (make-body-test-sync 0))
                  (seen (list nil))
                  (result (run-model-step session prompt
                                          (body-test-script
                                           (list (cons "research"
                                                       (body-test-directive "[\"a\",\"b\"]" "first-success"))
                                                 (cons "a" "child a")
                                                 (cons :final "final answer"))
                                           seen nil sync "b")
                                          (constantly nil)))
                  (requests (nreverse (car seen)))
                  (tokens (body-test-sync-tokens sync))
                  (continuation (car (last requests)))
                  (messages (gethash "messages" continuation))
                  (records (body-test-report-records
                            (gethash "content" (aref messages (1- (length messages)))))))
             (check "First-success releases the blocked child before synthesis"
                    (and (equal "assistant.completed" (gethash "event" result))
                         (equal "final answer" (gethash "text" result))
                         (= 4 (length requests))
                         (body-test-sync-release-time sync)
                         (body-test-sync-final-time sync)
                         (<= (body-test-sync-release-time sync)
                             (body-test-sync-final-time sync))
                         (worker-cancelled-p (gethash "b" tokens))
                         (not (worker-cancelled-p (gethash "a" tokens)))))
             (check "Cancelled alternative keeps its ordered structured record"
                    (and (equal '(1 2) (map 'list (lambda (record)
                                                  (gethash "index" record)) records))
                         (equal '("completed" "cancelled")
                                (map 'list (lambda (record) (gethash "status" record)) records))
                         (equal "superseded" (gethash "reason" (aref records 1)))
                         (search "child a" (gethash "report" (aref records 0)))))
             (check "Cancelled child has one terminal event with stable identity"
                    (let ((cancelled (body-test-status-events session "cancelled"))
                          (running (body-test-status-events session "running")))
                      (and (= 1 (length cancelled))
                           (= 2 (length running))
                           (equal "subagent-2" (gethash "task_id" (aref cancelled 0)))
                           (equal (gethash "message_id"
                                           (find "subagent-2" running
                                                 :key (lambda (event) (gethash "task_id" event))
                                                 :test #'equal))
                                  (gethash "message_id" (aref cancelled 0))))))
             (check "No child thread survives the proof"
                    (null (body-test-live-children))))
        (close-session session))))
  (with-temp-dir (dir)
    (let ((session (open-session dir)))
      (unwind-protect
           (let ((seen (list nil))
                 (plain (accept-prompt session "orch/model" "hello" "low" "sub/model" "medium")))
             (dolist (reply (list "plain reply"
                                  (format nil "Example: ~A" (body-test-directive "[\"quoted task\"]"))
                                  (format nil "text ~A not json ~A" +delegation-open+ +delegation-close+)))
               (let ((result (run-model-step session plain
                                              (body-test-script (list (cons "hello" reply)) seen)
                                              (constantly nil))))
                 (check "Without a valid delegation block the reply is unchanged"
                        (and (equal "assistant.completed" (gethash "event" result))
                             (equal reply (gethash "text" result))))))
             (check "Ordinary replies need only one model request"
                    (= 3 (length (car seen))))
             (check "Empty delegation task array does not trigger delegation"
                    (null (delegation-tasks (body-test-directive "[]"))))
             (let* ((round 0)
                    (prompt (accept-prompt session "orch/model" "check files"))
                    (res (run-model-step
                          session prompt
                          (lambda (req emit)
                            (declare (ignore req))
                            (if (= 1 (incf round))
                                (funcall emit :text (format nil "Checking...~%~%[[file]]{\"op\":\"list\"}"))
                                (funcall emit :text "Clean final answer."))
                            (funcall emit :done nil))
                          (constantly nil))))
               (check "Narrated file lookup does not pollute completed assistant reply"
                      (and (equal "assistant.completed" (gethash "event" res))
                           (equal "Clean final answer." (gethash "text" res))))))
        (close-session session)))))
