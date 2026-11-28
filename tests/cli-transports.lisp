(in-package :cl-user)

(defun write-mock-cli-script (dir name body)
  (let ((path (namestring (merge-pathnames name dir))))
    (with-open-file (out path :direction :output :if-exists :supersede :external-format :utf-8)
      (write-string body out))
    (sb-posix:chmod path #o755)
    path))

(defun run-cli-codex-tests (dir)
  (let* ((log-path (namestring (merge-pathnames "codex.log" dir)))
         (script
           (write-mock-cli-script
            dir "fake-codex.py"
            (format nil "#!/usr/bin/env python3
import json, os, sys, threading, time
log_path = ~S
pid = os.getpid()
lock = threading.Lock()
threads = {}
interrupted = set()

def emit(obj):
    with lock:
        sys.stdout.write(json.dumps(obj, ensure_ascii=False) + '\\n')
        sys.stdout.flush()

def log(entry):
    with open(log_path, 'a', encoding='utf-8') as f:
        f.write(json.dumps(entry) + '\\n')

tid_seq = 0
for raw in sys.stdin:
    line = raw.strip()
    if not line:
        continue
    msg = json.loads(line)
    method = msg.get('method')
    mid = msg.get('id')
    params = msg.get('params') or {}
    if method == 'initialize':
        log({'event': 'init', 'pid': pid, 'cwd': os.getcwd()})
        emit({'jsonrpc': '2.0', 'id': mid, 'result': {'server': 'fake-codex'}})
    elif method == 'initialized':
        pass
    elif method == 'model/list':
        emit({'jsonrpc': '2.0', 'id': mid, 'result': {'data': [
            {'id': 'gpt-6.2-sol', 'displayName': 'GPT-6.2-Sol', 'hidden': False,
             'supportedReasoningEfforts': [{'reasoningEffort': 'low'}, {'reasoningEffort': 'ultra'}]},
            {'id': 'hidden-model', 'displayName': 'Hidden', 'hidden': True, 'supportedReasoningEfforts': []}
        ]}})
    elif method == 'thread/start':
        tid_seq += 1
        tid = f'th-{tid_seq}'
        threads[tid] = {'dev': params.get('developerInstructions', ''), 'base': params.get('baseInstructions', '')}
        log({'event': 'thread_start', 'pid': pid, 'tid': tid, 'dev': threads[tid]['dev']})
        emit({'jsonrpc': '2.0', 'id': mid, 'result': {'thread': {'id': tid}}})
    elif method == 'turn/start':
        tid = params['threadId']
        prompt = params['input'][0]['text']
        turn_id = f'turn-{tid}'
        emit({'jsonrpc': '2.0', 'id': mid, 'result': {'turn': {'id': turn_id}}})
        def worker(tid=tid, turn_id=turn_id, prompt=prompt):
            if prompt == 'CRASH_NOW':
                os._exit(2)
            if prompt == 'ASK_APPROVAL':
                emit({'jsonrpc': '2.0', 'id': 9001, 'method': 'ExecCommandApproval', 'params': {'cmd': 'rm -rf /'}})
                time.sleep(0.05)
            if prompt == 'SLOW_CANCEL':
                emit({'jsonrpc': '2.0', 'method': 'item/agentMessage/delta', 'params': {'threadId': tid, 'delta': 'part'}})
                for _ in range(100):
                    if tid in interrupted:
                        emit({'jsonrpc': '2.0', 'method': 'turn/completed', 'params': {'threadId': tid, 'turn': {'status': 'interrupted'}}})
                        return
                    time.sleep(0.02)
            if prompt == 'SIBLING_OK':
                time.sleep(0.15)
                emit({'jsonrpc': '2.0', 'method': 'item/agentMessage/delta', 'params': {'threadId': tid, 'delta': f'sibling:{pid}'}})
                emit({'jsonrpc': '2.0', 'method': 'turn/completed', 'params': {'threadId': tid, 'turn': {'status': 'completed'}}})
                return
            dev = threads[tid]['dev']
            emit({'jsonrpc': '2.0', 'method': 'item/agentMessage/delta', 'params': {'threadId': tid, 'delta': f'λ:{pid}:{dev}:{prompt}'}})
            emit({'jsonrpc': '2.0', 'method': 'turn/completed', 'params': {'threadId': tid, 'turn': {'status': 'completed'}}})
        threading.Thread(target=worker, daemon=True).start()
    elif method == 'turn/interrupt':
        interrupted.add(params['threadId'])
        log({'event': 'interrupt', 'tid': params['threadId']})
        if mid is not None:
            emit({'jsonrpc': '2.0', 'id': mid, 'result': {}})
    elif method == 'thread/unsubscribe':
        if mid is not None:
            emit({'jsonrpc': '2.0', 'id': mid, 'result': {}})
    elif mid == 9001 and 'error' in msg:
        log({'event': 'approval_denied', 'code': msg['error'].get('code')})
" log-path))))
    (let ((*codex-cli-command* (list script)))
      (unwind-protect
           (progn
             (reset-codex-daemon)
             (let ((models (codex-models)))
               (check "Codex model/list filters hidden entries and keeps ultra effort"
                      (and (= 1 (length models))
                           (equal "codex" (gethash "provider" (aref models 0)))
                           (equal "gpt-6.2-sol" (gethash "id" (aref models 0)))
                           (find "ultra" (gethash "efforts" (aref models 0)) :test #'equal))))
             (flet ((call-codex (sys prompt)
                      (let ((chunks '()) (done nil))
                        (codex-transport
                         (jobj "model" "gpt-6.2-sol" "reasoning" (jobj "effort" "ultra")
                               "messages" (vector (jobj "role" "system" "content" sys)
                                                  (jobj "role" "user" "content" prompt)))
                         (lambda (k v)
                           (case k (:text (push v chunks)) (:done (setf done t)))))
                        (values (apply #'concatenate 'string (nreverse chunks)) done))))
               (multiple-value-bind (r1 d1) (call-codex "SYS1" "ASK_APPROVAL")
                 (multiple-value-bind (r2 d2) (call-codex "SYS2" "second")
                   (let* ((p1 (second (loop for start = 0 then (1+ pos)
                                            for pos = (position #\: r1 :start start)
                                            collect (subseq r1 start pos) while pos)))
                          (p2 (second (loop for start = 0 then (1+ pos)
                                            for pos = (position #\: r2 :start start)
                                            collect (subseq r2 start pos) while pos))))
                     (check "Codex reuses one warm daemon across fresh threads with changed system prompts"
                            (and d1 d2 (equal p1 p2)
                                 (search "λ:" r1) (search "SYS1:ASK_APPROVAL" r1)
                                 (search "SYS2:second" r2))))))
               ;; Concurrent subagent cancellation leaves sibling thread running on the same daemon.
               (let* ((tok1 (make-worker-cancellation))
                      (tok2 (make-worker-cancellation))
                      (err1 nil) (res2 nil)
                      (t1 (sb-thread:make-thread
                           (lambda ()
                             (let ((*worker-cancellation* tok1))
                               (handler-case (call-codex "S" "SLOW_CANCEL")
                                 (worker-cancelled-error (c) (setf err1 c)))))))
                      (t2 (sb-thread:make-thread
                           (lambda ()
                             (let ((*worker-cancellation* tok2))
                               (setf res2 (call-codex "S" "SIBLING_OK")))))))
                 (sleep 0.05)
                 (cancel-worker tok1)
                 (sb-thread:join-thread t1 :timeout 5)
                 (sb-thread:join-thread t2 :timeout 5)
                 (check "Codex turn/interrupt cancels one worker while sibling completes on shared daemon"
                        (and err1 (stringp res2) (search "sibling:" res2))))
               ;; Daemon crash auto-respawns cleanly on the next call.
               (let ((crashed nil))
                 (handler-case (call-codex "S" "CRASH_NOW")
                   (openrouter-error () (setf crashed t)))
                 (multiple-value-bind (recovered done) (call-codex "SYS3" "after-crash")
                   (check "Codex daemon auto-respawns after unexpected exit"
                          (and crashed done (search "SYS3:after-crash" recovered)))))
               (let ((log-text (with-open-file (in log-path)
                                 (let ((s (make-string (file-length in))))
                                   (read-sequence s in) s))))
                 (check "Codex server approval request was denied automatically"
                        (not (null (search "approval_denied" log-text)))))))
        (reset-codex-daemon)))))

(defun run-cli-agy-tests (dir)
  (let* ((log-path (namestring (merge-pathnames "agy.log" dir)))
         (script
           (write-mock-cli-script
            dir "fake-agy.py"
            (format nil "#!/usr/bin/env python3
import json, os, sys, threading, time
log_path = ~S
pid = os.getpid()
lock = threading.Lock()
sessions = {}
cancelled = set()

def emit(obj):
    with lock:
        sys.stdout.write(json.dumps(obj, ensure_ascii=False) + '\\n')
        sys.stdout.flush()

def log(entry):
    with open(log_path, 'a', encoding='utf-8') as f:
        f.write(json.dumps(entry) + '\\n')

sid_seq = 0
for raw in sys.stdin:
    line = raw.strip()
    if not line:
        continue
    msg = json.loads(line)
    method = msg.get('method')
    mid = msg.get('id')
    params = msg.get('params') or {}
    if method == 'initialize':
        emit({'jsonrpc': '2.0', 'id': mid, 'result': {'protocolVersion': 1}})
    elif method == 'session/new':
        sid_seq += 1
        sid = f'sess-{sid_seq}'
        append_sp = ((params.get('_meta') or {}).get('antigravity') or {}).get('systemPrompt', {}).get('append', '')
        sessions[sid] = {'model': 'gemini-4-neon-high', 'sp': append_sp}
        emit({'jsonrpc': '2.0', 'id': mid, 'result': {
            'sessionId': sid,
            'models': {
                'currentModelId': 'gemini-4-neon-high',
                'availableModels': [
                    {'modelId': 'gemini-4-neon-high', 'name': 'Gemini 4 Neon (High)'},
                    {'modelId': 'gemini-4-neon-xhigh', 'name': 'Gemini 4 Neon (XHigh)'}
                ]
            }
        }})
    elif method == 'session/set_model':
        sessions[params['sessionId']]['model'] = params['modelId']
        log({'event': 'set_model', 'model': params['modelId']})
        emit({'jsonrpc': '2.0', 'id': mid, 'result': {}})
    elif method == 'session/prompt':
        sid = params['sessionId']
        text = params['prompt'][0]['text']
        def worker(mid=mid, sid=sid, text=text):
            if text == 'PERM_CHECK':
                emit({'jsonrpc': '2.0', 'id': 8001, 'method': 'session/request_permission', 'params': {'sessionId': sid}})
                time.sleep(0.05)
            if text == 'SLOW_CANCEL':
                emit({'jsonrpc': '2.0', 'method': 'session/update', 'params': {
                    'sessionId': sid, 'update': {'sessionUpdate': 'agent_message_chunk', 'content': {'type': 'text', 'text': 'partial'}}}})
                for _ in range(100):
                    if sid in cancelled:
                        emit({'jsonrpc': '2.0', 'id': mid, 'result': {'stopReason': 'cancelled'}})
                        return
                    time.sleep(0.02)
            if text == 'SIBLING_OK':
                time.sleep(0.15)
            sp = sessions[sid]['sp'].splitlines()[0] if sessions[sid]['sp'] else ''
            m = sessions[sid]['model']
            emit({'jsonrpc': '2.0', 'method': 'session/update', 'params': {
                'sessionId': sid, 'update': {'sessionUpdate': 'agent_message_chunk', 'content': {'type': 'text', 'text': f'{pid}|{m}|{sp}|{text}'}}}})
            emit({'jsonrpc': '2.0', 'id': mid, 'result': {'stopReason': 'end_turn'}})
        threading.Thread(target=worker, daemon=True).start()
    elif method == 'session/cancel':
        cancelled.add(params['sessionId'])
        log({'event': 'cancel', 'sid': params['sessionId']})
    elif method == 'session/close':
        log({'event': 'close', 'sid': params['sessionId']})
        emit({'jsonrpc': '2.0', 'id': mid, 'result': {}})
    elif mid == 8001 and 'result' in msg:
        log({'event': 'perm_reply', 'outcome': msg['result'].get('outcome', {}).get('outcome')})
" log-path))))
    (let ((*agy-cli-command* (list script)))
      (unwind-protect
           (progn
             (reset-agy-daemon)
             (let ((models (agy-models)))
               (check "Antigravity collapses multi-effort variants into one entry with efforts and keeps catalog order"
                      (and (= 1 (length models))
                           (equal "agy" (gethash "provider" (aref models 0)))
                           (equal "gemini-4-neon" (gethash "id" (aref models 0)))
                           (equal "Gemini 4 Neon" (gethash "name" (aref models 0)))
                           (equalp #("high" "xhigh") (gethash "efforts" (aref models 0))))))
             (flet ((call-agy (model sys prompt &optional effort)
                      (let ((chunks '()) (done nil)
                            (req (jobj "model" model
                                       "messages" (vector (jobj "role" "system" "content" sys)
                                                          (jobj "role" "user" "content" prompt)))))
                        (when effort (setf (gethash "reasoning" req) (jobj "effort" effort)))
                        (agy-transport req
                                       (lambda (k v)
                                         (case k (:text (push v chunks)) (:done (setf done t)))))
                        (values (apply #'concatenate 'string (nreverse chunks)) done))))
               (multiple-value-bind (r1 d1) (call-agy "gemini-4-neon" "AGY1" "PERM_CHECK" "xhigh")
                 (multiple-value-bind (r2 d2) (call-agy "gemini-4-neon" "AGY2" "hi" "high")
                   (let ((p1 (subseq r1 0 (position #\| r1)))
                         (p2 (subseq r2 0 (position #\| r2))))
                     (check "Antigravity reuses warm daemon across sessions, resolves effort variants and runs set_model"
                            (and d1 d2 (equal p1 p2)
                                 (search "|gemini-4-neon-xhigh|AGY1|PERM_CHECK" r1)
                                 (search "|gemini-4-neon-high|AGY2|hi" r2))))))
               (let* ((tok1 (make-worker-cancellation))
                      (tok2 (make-worker-cancellation))
                      (err1 nil) (res2 nil)
                      (t1 (sb-thread:make-thread
                           (lambda ()
                             (let ((*worker-cancellation* tok1))
                               (handler-case (call-agy "gemini-4-neon-high" "S" "SLOW_CANCEL")
                                 (worker-cancelled-error (c) (setf err1 c)))))))
                      (t2 (sb-thread:make-thread
                           (lambda ()
                             (let ((*worker-cancellation* tok2))
                               (setf res2 (call-agy "gemini-4-neon-high" "S" "SIBLING_OK")))))))
                 (sleep 0.05)
                 (cancel-worker tok1)
                 (sb-thread:join-thread t1 :timeout 5)
                 (sb-thread:join-thread t2 :timeout 5)
                 (check "Antigravity session/cancel stops one worker while sibling completes on shared daemon"
                        (and err1 (stringp res2) (search "|SIBLING_OK" res2))))
               (let ((log-text (with-open-file (in log-path)
                                 (let ((s (make-string (file-length in))))
                                   (read-sequence s in) s))))
                 (check "Antigravity denies session/request_permission with outcome cancelled"
                        (not (null (search "\"outcome\": \"cancelled\"" log-text)))))))
        (reset-agy-daemon)))))

(defun run-cli-claude-tests (dir)
  (let* ((log-path (namestring (merge-pathnames "claude.log" dir)))
         (script
           (write-mock-cli-script
            dir "fake-claude.py"
            (format nil "#!/usr/bin/env python3
import json, os, sys, time
log_path = ~S
pid = os.getpid()
argv = sys.argv[1:]
with open(log_path, 'a', encoding='utf-8') as f:
    f.write(json.dumps({'event': 'spawn', 'pid': pid, 'argv': argv}) + '\\n')

def emit(obj):
    sys.stdout.write(json.dumps(obj, ensure_ascii=False) + '\\n')
    sys.stdout.flush()

sys_prompt = argv[argv.index('--system-prompt') + 1] if '--system-prompt' in argv else ''
for raw in sys.stdin:
    line = raw.strip()
    if not line:
        continue
    msg = json.loads(line)
    if msg.get('type') == 'control_request':
        emit({'type': 'control_response', 'response': {'subtype': 'success', 'request_id': msg.get('request_id'), 'response': {
            'models': [
                {'value': 'default', 'resolvedModel': 'claude-opus-5-5', 'displayName': 'Default (recommended)'},
                {'value': 'opus', 'resolvedModel': 'claude-opus-5-5', 'displayName': 'Opus 5.5', 'supportedEffortLevels': ['low', 'medium', 'high', 'xhigh', 'max']},
                {'value': 'sonnet', 'resolvedModel': 'claude-sonnet-5-5', 'displayName': 'Sonnet 5.5', 'supportedEffortLevels': ['low', 'medium', 'high', 'xhigh', 'max']},
                {'value': 'claude-opus-5', 'resolvedModel': 'claude-opus-5', 'displayName': 'Opus 5', 'supportedEffortLevels': ['low', 'high'], 'supportsThinkingOff': True}
            ]
        }}})
        continue
    text = msg['message']['content'][0]['text']
    if text == 'SLOW_CANCEL':
        emit({'type': 'stream_event', 'event': {'type': 'content_block_delta', 'delta': {'type': 'text_delta', 'text': '[[file]]{\"op\":\"list\"'}}})
        time.sleep(5)
        continue
    out = f'λ:{pid}:{sys_prompt}:{text}'
    emit({'type': 'stream_event', 'event': {'type': 'content_block_delta', 'delta': {'type': 'text_delta', 'text': out}}})
    emit({'type': 'result', 'subtype': 'success', 'is_error': False, 'result': out})
" log-path))))
    (let ((*claude-cli-command* (list script)))
      (unwind-protect
           (progn
             (shutdown-claude-worker)
             (let ((models (claude-models)))
               (check "Claude discovers versioned models (Opus 5.5, Sonnet 5.5, Opus 5) via initialize"
                      (and (= 3 (length models))
                           (equal "Opus 5.5" (gethash "name" (aref models 0)))
                           (equal "claude-opus-5-5" (gethash "resolved_model" (aref models 0)))
                           (equal "Sonnet 5.5" (gethash "name" (aref models 1)))
                           (equal "Opus 5" (gethash "name" (aref models 2)))
                           (find "none" (gethash "efforts" (aref models 2)) :test #'equal))))
             (flet ((call-claude (model effort msgs)
                      (let ((chunks '()) (done nil))
                        (claude-transport
                         (jobj "model" model
                               "reasoning" (if effort (jobj "effort" effort) :null)
                               "messages" (coerce msgs 'vector))
                         (lambda (k v)
                           (case k (:text (push v chunks)) (:done (setf done t)))))
                        (values (apply #'concatenate 'string (nreverse chunks)) done)))
                    (msg (role text) (jobj "role" role "content" text)))
               ;; Round 1 + Round 2 continuation reuses ONE warm Claude process — even with a foreground cancellation token!
               (let ((*worker-cancellation* (make-worker-cancellation)))
                 (multiple-value-bind (r1 d1)
                     (call-claude "sonnet" "high" (list (msg "system" "SP1") (msg "user" "round1")))
                   (multiple-value-bind (r2 d2)
                       (call-claude "sonnet" "high"
                                    (list (msg "system" "SP1") (msg "user" "round1")
                                          (msg "assistant" r1) (msg "user" "round2")))
                     ;; Changing system prompt respawns with a fresh PID.
                     (multiple-value-bind (r3 d3)
                         (call-claude "sonnet" "high" (list (msg "system" "SP2") (msg "user" "round3")))
                       (let ((p1 (second (loop for s = 0 then (1+ p) for p = (position #\: r1 :start s) collect (subseq r1 s p) while p)))
                             (p2 (second (loop for s = 0 then (1+ p) for p = (position #\: r2 :start s) collect (subseq r2 s p) while p)))
                             (p3 (second (loop for s = 0 then (1+ p) for p = (position #\: r3 :start s) collect (subseq r3 s p) while p))))
                         (check "Claude reuses warm process across tool/turn continuations with foreground Stop token and respawns on system-prompt change"
                                (and d1 d2 d3
                                     (equal p1 p2)
                                     (not (equal p1 p3))
                                     (search "SP1:round2" r2)
                                     (search "SP2:round3" r3))))))))
               ;; Subagent cancellation kills its isolated Claude child quickly without disturbing foreground.
               (let* ((tok (make-worker-cancellation))
                      (err nil)
                      (cmd *claude-cli-command*)
                      (th (sb-thread:make-thread
                           (lambda ()
                             (let ((*worker-cancellation* tok)
                                   (*cli-subagent-p* t)
                                   (*claude-cli-command* cmd))
                               (handler-case (call-claude "opus" "low" (list (msg "system" "S") (msg "user" "SLOW_CANCEL")))
                                 (worker-cancelled-error (c) (setf err c))))))))
                 (sleep 0.08)
                 (cancel-worker tok)
                 (sb-thread:join-thread th :timeout 5)
                 (check "Claude subagent cancellation kills its child immediately" (not (null err))))
               ;; Foreground cancellation also kills the active warm Claude worker immediately.
               (let* ((fg-tok (make-worker-cancellation))
                      (fg-err nil)
                      (cmd *claude-cli-command*)
                      (th (sb-thread:make-thread
                           (lambda ()
                             (let ((*worker-cancellation* fg-tok)
                                   (*claude-cli-command* cmd))
                               (handler-case (call-claude "opus" "low" (list (msg "system" "S") (msg "user" "SLOW_CANCEL")))
                                 (worker-cancelled-error (c) (setf fg-err c))))))))
                 (sleep 0.08)
                 (cancel-worker fg-tok)
                 (sb-thread:join-thread th :timeout 5)
                 (check "Claude foreground Stop cancellation kills the active warm worker immediately"
                        (not (null fg-err))))
               (let ((log-text (with-open-file (in log-path)
                                 (let ((s (make-string (file-length in))))
                                   (read-sequence s in) s))))
                 (check "Claude passes --tools \"\", --safe-mode, --system-prompt-snapshot off and --system-prompt"
                        (and (search "\"--tools\", \"\"" log-text)
                             (search "\"--safe-mode\"" log-text)
                             (search "\"--system-prompt-snapshot\", \"off\"" log-text)
                             (search "\"--system-prompt\"" log-text))))))
        (shutdown-claude-worker)))))

(defun run-cli-mixed-provider-test (dir)
  (let* ((codex-script
           (write-mock-cli-script
            dir "mix-codex.py"
            "#!/usr/bin/env python3
import json, sys
for raw in sys.stdin:
    line = raw.strip()
    if not line: continue
    m = json.loads(line)
    meth, mid, p = m.get('method'), m.get('id'), m.get('params') or {}
    if meth == 'initialize':
        print(json.dumps({'jsonrpc':'2.0','id':mid,'result':{}}), flush=True)
    elif meth == 'model/list':
        print(json.dumps({'jsonrpc':'2.0','id':mid,'result':{'data':[{'id':'gpt-6.2-sol','displayName':'GPT-6.2-Sol','hidden':False,'supportedReasoningEfforts':[]}]}}), flush=True)
    elif meth == 'thread/start':
        print(json.dumps({'jsonrpc':'2.0','id':mid,'result':{'thread':{'id':'t1'}}}), flush=True)
    elif meth == 'turn/start':
        print(json.dumps({'jsonrpc':'2.0','id':mid,'result':{'turn':{'id':'u1'}}}), flush=True)
        print(json.dumps({'jsonrpc':'2.0','method':'item/agentMessage/delta','params':{'threadId':p['threadId'],'delta':'codex-report'}}), flush=True)
        print(json.dumps({'jsonrpc':'2.0','method':'turn/completed','params':{'threadId':p['threadId'],'turn':{'status':'completed'}}}), flush=True)
    elif meth == 'thread/unsubscribe' and mid is not None:
        print(json.dumps({'jsonrpc':'2.0','id':mid,'result':{}}), flush=True)
"))
         (claude-script
           (write-mock-cli-script
            dir "mix-claude.py"
            "#!/usr/bin/env python3
import json, sys
for raw in sys.stdin:
    if not raw.strip(): continue
    m = json.loads(raw)
    if m.get('type') == 'control_request':
        print(json.dumps({'type':'control_response','response':{'subtype':'success','request_id':m.get('request_id'),'response':{'models':[{'value':'sonnet','resolvedModel':'claude-sonnet-5-5','displayName':'Sonnet 5.5','supportedEffortLevels':['low','high']}]}}}), flush=True)
        continue
    print(json.dumps({'type':'stream_event','event':{'type':'content_block_delta','delta':{'type':'text_delta','text':'claude-report'}}}), flush=True)
    print(json.dumps({'type':'result','subtype':'success','is_error':False,'result':'claude-report'}), flush=True)
"))
         (agy-script
           (write-mock-cli-script
            dir "mix-agy.py"
            "#!/usr/bin/env python3
import json, sys
calls = 0
for raw in sys.stdin:
    line = raw.strip()
    if not line: continue
    m = json.loads(line)
    meth, mid, p = m.get('method'), m.get('id'), m.get('params') or {}
    if meth == 'initialize':
        print(json.dumps({'jsonrpc':'2.0','id':mid,'result':{'protocolVersion':1}}), flush=True)
    elif meth == 'session/new':
        print(json.dumps({'jsonrpc':'2.0','id':mid,'result':{'sessionId':'s1','models':{'currentModelId':'gemini-4-neon-high','availableModels':[{'modelId':'gemini-4-neon-high','name':'Gemini 4 Neon (High)'}]}}}), flush=True)
    elif meth == 'session/prompt':
        calls += 1
        text = p['prompt'][0]['text']
        out = '[[delegate]]{\"tasks\":[\"check a\"]}[[/delegate]]' if calls == 1 else ('synthesized:' + ('claude-report' if 'claude-report' in text else 'missing'))
        print(json.dumps({'jsonrpc':'2.0','method':'session/update','params':{'sessionId':'s1','update':{'sessionUpdate':'agent_message_chunk','content':{'type':'text','text':out}}}}), flush=True)
        print(json.dumps({'jsonrpc':'2.0','id':mid,'result':{'stopReason':'end_turn'}}), flush=True)
    elif meth == 'session/close':
        print(json.dumps({'jsonrpc':'2.0','id':mid,'result':{}}), flush=True)
"))
         (dotenv (merge-pathnames "empty.env" dir))
         (saved-key (sb-ext:posix-getenv "OPENROUTER_API_KEY"))
         (saved-prov (sb-ext:posix-getenv "INFINITY_PROVIDER"))
         (saved-agy *agy-cli-command*)
         (saved-claude *claude-cli-command*)
         (saved-codex *codex-cli-command*))
    (with-open-file (out dotenv :direction :output :if-exists :supersede)
      (write-string "" out))
    (unwind-protect
         (progn
           (when saved-key (sb-posix:unsetenv "OPENROUTER_API_KEY"))
           (when saved-prov (sb-posix:unsetenv "INFINITY_PROVIDER"))
           (setf *agy-cli-command* (list agy-script)
                 *claude-cli-command* (list claude-script)
                 *codex-cli-command* (list codex-script))
           (reset-agy-daemon)
           (reset-codex-daemon)
           (shutdown-claude-worker)
           (multiple-value-bind (def-prov def-model providers transport load-models)
               (configure-providers dotenv)
             (check "Auto-detect enables agy, claude and codex without OPENROUTER_API_KEY"
                    (and (equal def-prov "agy")
                         (equal def-model "gemini-4-neon")
                         (equal providers '("agy" "claude" "codex"))))
             (let ((catalog (funcall load-models)))
               (check "Combined model catalog includes agy, claude and codex entries"
                      (and (find "agy" catalog :test #'equal :key (lambda (m) (gethash "provider" m)))
                           (find "claude" catalog :test #'equal :key (lambda (m) (gethash "provider" m)))
                           (find "codex" catalog :test #'equal :key (lambda (m) (gethash "provider" m))))))
             (let ((session (open-session dir)))
               (unwind-protect
                    (let* ((prompt (accept-prompt session "gemini-4-neon-high" "go" "low"
                                                  "sonnet" "low" "agy" "claude"))
                           (reply (run-model-step session prompt transport (constantly nil))))
                      (check "Mixed-provider delegation runs agy orchestrator with claude subagent"
                             (equal "synthesized:claude-report" (gethash "text" reply))))
                 (close-session session)))))
      (shutdown-cli-transports)
      (setf *agy-cli-command* saved-agy
            *claude-cli-command* saved-claude
            *codex-cli-command* saved-codex)
      (when saved-key (sb-posix:setenv "OPENROUTER_API_KEY" saved-key 1))
      (when saved-prov (sb-posix:setenv "INFINITY_PROVIDER" saved-prov 1)))))

(defun run-cli-transports-tests ()
  (check "Find an executable after a missing PATH entry"
         (equal "/usr/bin/sh" (find-in-path "sh" "/missing:/usr/bin")))
  (check "Reject directories during executable lookup" (null (find-in-path "tmp" "/")))
  (let ((directory
          (call-with-cli-directory
           (lambda (dir)
             (check "CLI directory is private"
                    (= #o700 (logand #o777 (sb-posix:stat-mode (sb-posix:stat dir)))))
             dir))))
    (check "CLI directory removed on return" (null (probe-file directory))))
  (flet ((message (role text) (jobj "role" role "content" text)))
    (multiple-value-bind (system prompt)
        (format-cli-conversation (vector (message "system" "first") (message "system" "second")
                                         (message "user" "  Grüße  ")))
      (check "Combine system instructions in order" (equal system (format nil "first~%~%second")))
      (check "Single user prompt passes through exactly" (equal prompt "  Grüße  ")))
    (check "Prior turns retain their roles and order"
           (equal (nth-value 1 (format-cli-conversation
                                (list (message "user" "hello") (message "assistant" "hi")
                                      (message "user" "continue"))))
                  (format nil "[Prior conversation]~%User: hello~%Assistant: hi~%~%[Current message]~%continue"))))
  (with-temp-dir (dir)
    (run-cli-codex-tests dir)
    (run-cli-agy-tests dir)
    (run-cli-claude-tests dir)
    (run-cli-mixed-provider-test dir)))
