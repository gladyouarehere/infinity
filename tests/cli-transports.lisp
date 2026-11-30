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
tool_responses = {}
experimental = False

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
        experimental = params.get('capabilities', {}).get('experimentalApi') is True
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
        threads[tid] = params
        log({'event': 'thread_start', 'pid': pid, 'tid': tid, 'dev': params['developerInstructions']})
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
            if prompt == 'Create codex-note.txt containing Hello from Codex.':
                thread = threads[tid]
                spec = next((s for s in thread.get('dynamicTools', []) if s.get('name') == 'infinity_file_write'), {})
                def call(mid, call_id, path, target_tid=tid, target_turn=turn_id, tool='infinity_file_write'):
                    emit({'jsonrpc': '2.0', 'id': mid, 'method': 'item/tool/call', 'params': {
                        'threadId': target_tid, 'turnId': target_turn, 'callId': call_id, 'tool': tool,
                        'arguments': {'path': path, 'content': 'Hello from Codex.'}
                    }})
                call(9101, 'unknown-thread', 'wrong-thread.txt', target_tid='unknown')
                call(9102, 'write', 'wrong-turn.txt', target_turn='wrong')
                call(9103, 'unknown-tool', 'unknown-tool.txt', tool='infinity_missing')
                call(9104, 'write', 'codex-note.txt')
                call(9104, 'duplicate-rpc', 'duplicate-rpc.txt')
                call(9105, 'write', 'duplicate-call.txt')
                for _ in range(200):
                    if all(mid in tool_responses for mid in range(9101, 9106)):
                        break
                    time.sleep(0.01)
                result = tool_responses.get(9104, {})
                items = result.get('contentItems', [{}])
                ok = (experimental and spec.get('description') and spec.get('inputSchema', {}).get('type') == 'object'
                      and thread.get('cwd') == os.getcwd() and thread.get('sandbox') == 'read-only'
                      and thread.get('approvalPolicy') == 'never' and '[[delegate]]' in thread.get('baseInstructions', '')
                      and result.get('success') is True and bool(items) and items[0].get('type') == 'inputText'
                      and str(items[0].get('text')).startswith('{')
                      and all(tool_responses.get(mid, {}).get('success') is False for mid in (9101, 9102, 9103, 9105)))
                emit({'jsonrpc': '2.0', 'method': 'item/agentMessage/delta', 'params': {
                    'threadId': tid, 'turnId': turn_id, 'delta': 'Created.' if ok else 'Unexpected tool response.'
                }})
                emit({'jsonrpc': '2.0', 'method': 'turn/completed', 'params': {
                    'threadId': tid, 'turn': {'id': turn_id, 'status': 'completed'}
                }})
                call(9106, 'late', 'late.txt')
                return
            if prompt == 'SLOW_CANCEL':
                emit({'jsonrpc': '2.0', 'method': 'item/agentMessage/delta', 'params': {'threadId': tid, 'delta': 'part'}})
                for _ in range(100):
                    if tid in interrupted:
                        emit({'jsonrpc': '2.0', 'method': 'turn/completed', 'params': {'threadId': tid, 'turn': {'id': turn_id, 'status': 'interrupted'}}})
                        return
                    time.sleep(0.02)
            if prompt == 'SIBLING_OK':
                time.sleep(0.15)
                emit({'jsonrpc': '2.0', 'method': 'item/agentMessage/delta', 'params': {'threadId': tid, 'delta': f'sibling:{pid}'}})
                emit({'jsonrpc': '2.0', 'method': 'turn/completed', 'params': {'threadId': tid, 'turn': {'id': turn_id, 'status': 'completed'}}})
                return
            dev = threads[tid]['developerInstructions']
            emit({'jsonrpc': '2.0', 'method': 'item/agentMessage/delta', 'params': {'threadId': tid, 'delta': f'λ:{pid}:{dev}:{prompt}'}})
            emit({'jsonrpc': '2.0', 'method': 'turn/completed', 'params': {'threadId': tid, 'turn': {'id': turn_id, 'status': 'completed'}}})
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
    elif mid in range(9101, 9107):
        tool_responses[mid] = msg.get('result', {})
        if mid == 9106 and tool_responses[mid].get('success') is False:
            log({'event': 'late_tool_denied'})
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
             (with-temp-dir (workspace)
               (uiop:with-current-directory (workspace)
                 (let ((session (open-session workspace)))
                   (unwind-protect
                        (let ((*active-tool-session* session)
                              (*active-tool-context* (list "task_id" "foreground" "turn_id" "codex-native")))
                          (let ((reply
                                  (with-output-to-string (out)
                                    (call-with-file-tools
                                     #'codex-transport
                                     (jobj "model" "gpt-6.2-sol"
                                           "messages" (vector (jobj "role" "user" "content"
                                                                    "Create codex-note.txt containing Hello from Codex.")))
                                     (lambda (text) (write-string text out))))))
                            (check "Codex native tool returns real scoped write result"
                                   (and (equal "Created." reply)
                                        (probe-file "codex-note.txt")
                                        (equal "Hello from Codex." (uiop:read-file-string "codex-note.txt"))
                                        (notany #'probe-file '("wrong-thread.txt" "wrong-turn.txt" "unknown-tool.txt"
                                                               "duplicate-rpc.txt" "duplicate-call.txt" "late.txt"))))
                            (let ((finished (remove-if-not
                                             (lambda (event) (equal "command.finished" (gethash "event" event)))
                                             (session-events session))))
                              (check "Codex native tool writes exactly one successful command.finished event"
                                     (and (= 1 (length finished))
                                          (let ((event (elt finished 0)))
                                            (and (equal "file" (gethash "command" event))
                                                 (equal "write" (gethash "op" event))
                                                 (equal "ok" (gethash "status" event))
                                                 (equal "codex-native" (gethash "turn_id" event)))))))))
                     (close-session session)))))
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
                        (not (null (search "approval_denied" log-text))))
                 (check "Codex rejects native calls after turn completion"
                        (not (null (search "late_tool_denied" log-text)))))))
        (reset-codex-daemon)))))

(defun run-cli-agy-tests (dir)
  (let* ((log-path (namestring (merge-pathnames "agy.log" dir)))
         (script
           (write-mock-cli-script
            dir "fake-agy.py"
            (format nil "#!/usr/bin/env python3
import json, os, select, subprocess, sys, threading, time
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

def mcp_send(peer, message):
    peer.stdin.write(json.dumps({'jsonrpc': '2.0', **message}) + '\\n')
    peer.stdin.flush()

def mcp_call(peer, mid, method, params=None):
    mcp_send(peer, {'id': mid, 'method': method, 'params': params or {}})
    assert select.select([peer.stdout], [], [], 3)[0], method
    reply = json.loads(peer.stdout.readline())
    assert reply['id'] == mid, reply
    return reply['result']

def mcp_open(servers):
    server, = servers
    assert server['name'] == 'infinity' and server['env'] == [], server
    peer = subprocess.Popen([server['command'], *server['args']],
                            stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                            text=True, encoding='utf-8')
    try:
        init = mcp_call(peer, 1, 'initialize', {'protocolVersion': '2024-11-05',
                         'capabilities': {}, 'clientInfo': {'name': 'fake-agy', 'version': '1'}})
        assert 'tools' in init['capabilities'], init
        mcp_send(peer, {'method': 'notifications/initialized'})
        tools = mcp_call(peer, 2, 'tools/list')['tools']
        assert any(tool['name'] == 'infinity_file_write' and tool['inputSchema'] for tool in tools), tools
    except Exception:
        peer.kill()
        peer.wait()
        raise
    return peer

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
        try:
            servers = params['mcpServers']
            peer = mcp_open(servers) if servers else None
        except Exception as error:
            emit({'jsonrpc': '2.0', 'id': mid, 'error': {'code': -32000, 'message': str(error)}})
            continue
        sessions[sid] = {'model': 'gemini-4-neon-high', 'sp': append_sp, 'peer': peer}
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
            peer = sessions[sid]['peer']
            if text in ('PERM_CHECK', 'MCP_CHECK'):
                emit({'jsonrpc': '2.0', 'id': 8001, 'method': 'session/request_permission', 'params': {
                    'sessionId': sid, 'toolCall': {'kind': 'read', 'title': 'Built-in read'}}})
                time.sleep(0.05)
            try:
                assert bool(peer) == (text == 'MCP_CHECK'), text
                if peer:
                    result = mcp_call(peer, 3, 'tools/call', {'name': 'infinity_file_write', 'arguments': {
                        'path': 'agy-native.txt', 'content': 'written through Antigravity'}})
                    assert not result.get('isError'), result
            except Exception as error:
                emit({'jsonrpc': '2.0', 'id': mid, 'error': {'code': -32000, 'message': str(error)}})
                return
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
        peer = sessions.pop(params['sessionId'])['peer']
        if peer:
            peer.stdin.close()
            try:
                peer.wait(timeout=2)
            except subprocess.TimeoutExpired:
                peer.kill()
                peer.wait()
            peer.stdout.close()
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
               (uiop:with-current-directory (dir)
                 (let* ((session (open-session #P".infinity/"))
                        (*active-tool-session* session)
                        (request (jobj "model" "gemini-4-neon-high"
                                       "messages" (vector (jobj "role" "user" "content" "MCP_CHECK")))))
                   (unwind-protect
                        (let ((reply (with-output-to-string (out)
                                       (call-with-file-tools #'agy-transport request
                                                             (lambda (text) (write-string text out))))))
                          (check "Antigravity MCP lists tools and writes via Infinity"
                                 (and (search "|MCP_CHECK" reply)
                                      (probe-file "agy-native.txt")
                                      (equal "written through Antigravity" (uiop:read-file-line "agy-native.txt"))))
                          (check "Antigravity MCP write is journaled"
                                 (find-if (lambda (event)
                                            (and (equal "command.finished" (gethash "event" event))
                                                 (equal "file" (gethash "command" event))
                                                 (equal "write" (gethash "op" event))
                                                 (equal "ok" (gethash "status" event))))
                                          (session-events session))))
                     (close-session session))))
               (let ((log-text (with-open-file (in log-path)
                                 (let ((s (make-string (file-length in))))
                                   (read-sequence s in) s))))
                 (check "Antigravity denies built-in reads in both text and MCP sessions"
                        (let* ((marker "\"outcome\": \"cancelled\"")
                               (first (search marker log-text)))
                          (and first (search marker log-text :start2 (+ first (length marker)))))))))
        (reset-agy-daemon)))))

(defun run-cli-claude-tests (dir)
  (let* ((log-path (namestring (merge-pathnames "claude.log" dir)))
         (script
           (write-mock-cli-script
            dir "fake-claude.py"
            (format nil "#!/usr/bin/env python3
import json, os, subprocess, sys, time
log_path = ~S
pid = os.getpid()
argv = sys.argv[1:]
with open(log_path, 'a', encoding='utf-8') as f:
    f.write(json.dumps({'event': 'spawn', 'pid': pid, 'argv': argv}) + '\\n')

def emit(obj):
    sys.stdout.write(json.dumps(obj, ensure_ascii=False) + '\\n')
    sys.stdout.flush()

def mcp_call(peer, mid, method, params):
    peer.stdin.write(json.dumps({'jsonrpc': '2.0', 'id': mid, 'method': method, 'params': params}) + '\\n')
    peer.stdin.flush()
    reply = json.loads(peer.stdout.readline())
    assert reply['id'] == mid, reply
    return reply['result']

sys_prompt = argv[argv.index('--system-prompt') + 1] if '--system-prompt' in argv else ''
mcp_config = json.loads(argv[argv.index('--mcp-config') + 1]) if '--mcp-config' in argv else None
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
    if mcp_config and text == 'MCP_CHECK':
        server = mcp_config['mcpServers']['infinity']
        peer = subprocess.Popen([server['command'], *server['args']],
                                stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                text=True, encoding='utf-8')
        try:
            init = mcp_call(peer, 1, 'initialize', {'protocolVersion': '2024-11-05',
                                                     'capabilities': {}, 'clientInfo': {'name': 'fake-claude', 'version': '1'}})
            peer.stdin.write(json.dumps({'jsonrpc': '2.0', 'method': 'notifications/initialized'}) + '\\n')
            peer.stdin.flush()
            tools = mcp_call(peer, 2, 'tools/list', {})['tools']
            written = mcp_call(peer, 3, 'tools/call', {'name': 'infinity_file_write', 'arguments': {
                'path': 'claude-native.txt', 'content': 'written through Claude'}})
            ok = ('tools' in init['capabilities'] and not written.get('isError')
                  and any(tool['name'] == 'infinity_file_write' for tool in tools)
                  and '--safe-mode' not in argv)
            out = 'claude-mcp-ok' if ok else 'claude-mcp-fail'
        finally:
            peer.stdin.close()
            try:
                peer.wait(timeout=2)
            except subprocess.TimeoutExpired:
                peer.kill()
                peer.wait()
            peer.stdout.close()
        emit({'type': 'stream_event', 'event': {'type': 'content_block_delta', 'delta': {'type': 'text_delta', 'text': out}}})
        emit({'type': 'result', 'subtype': 'success', 'is_error': False, 'result': out})
        continue
    if text == 'SLOW_CANCEL':
        emit({'type': 'stream_event', 'event': {'type': 'content_block_delta', 'delta': {'type': 'text_delta', 'text': '[[file]]{\"op\":\"list\"'}}})
        time.sleep(5)
        continue
    out = f'λ:{pid}:{sys_prompt}:{text}'
    total = round(globals().get('total', 0.0) + 0.001, 6)
    emit({'type': 'stream_event', 'event': {'type': 'content_block_delta', 'delta': {'type': 'text_delta', 'text': out}}})
    emit({'type': 'rate_limit_event', 'rate_limit_info': {'status': 'allowed', 'unifiedWindows': {'five_hour': {'utilization': 0.5}}}})
    emit({'type': 'result', 'subtype': 'success', 'is_error': False, 'result': out, 'total_cost_usd': total,
          'usage': {'input_tokens': 10, 'cache_read_input_tokens': 100, 'cache_creation_input_tokens': 5, 'output_tokens': 7}})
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
             (flet ((call-claude (model effort msgs &optional on-text)
                      (let ((chunks '()) (done nil) (usages '()))
                        (claude-transport
                         (jobj "model" model
                               "reasoning" (if effort (jobj "effort" effort) :null)
                               "messages" (coerce msgs 'vector))
                         (lambda (k v)
                           (case k
                             (:text (push v chunks) (when on-text (funcall on-text)))
                             (:usage (push v usages))
                             (:done (setf done t)))))
                        (values (apply #'concatenate 'string (nreverse chunks)) done (nreverse usages))))
                    (msg (role text) (jobj "role" role "content" text)))
               ;; Round 1 + Round 2 continuation reuses ONE warm Claude process — even with a foreground cancellation token!
               (let ((*worker-cancellation* (make-worker-cancellation)))
                 (multiple-value-bind (r1 d1 u1)
                     (call-claude "sonnet" "high" (list (msg "system" "SP1") (msg "user" "round1")))
                   (multiple-value-bind (r2 d2 u2)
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
                                     (search "SP2:round3" r3)))
                         (check "Claude journals each answer's tokens, the cost it added and the subscription window"
                                (let ((u (gethash "usage" (first u2))))
                                  (and (= 1 (length u1) (length u2))
                                       (equal "claude" (gethash "provider" (first u2)))
                                       (= 115 (gethash "prompt_tokens" u))
                                       (= 100 (gethash "cached_tokens" (gethash "prompt_tokens_details" u)))
                                       (= 7 (gethash "completion_tokens" u))
                                       (< (abs (- 0.001 (gethash "cost" u))) 1d-9)
                                       (= 0.5 (gethash "utilization" (gethash "five_hour" (gethash "unifiedWindows" (gethash "rate_limit" u)))))))))))))
               ;; Subagent cancellation kills its isolated Claude child quickly without disturbing foreground.
               (let* ((tok (make-worker-cancellation))
                      (err nil)
                      (ready (sb-thread:make-semaphore))
                      (cmd *claude-cli-command*)
                      (th (sb-thread:make-thread
                           (lambda ()
                             (let ((*worker-cancellation* tok)
                                   (*cli-subagent-p* t)
                                   (*claude-cli-command* cmd))
                               (handler-case
                                   (call-claude "opus" "low" (list (msg "system" "S") (msg "user" "SLOW_CANCEL"))
                                                (lambda () (sb-thread:signal-semaphore ready)))
                                 (worker-cancelled-error (c) (setf err c))))))))
                 (unwind-protect
                      (check "Claude subagent enters the blocked turn before cancellation"
                             (sb-thread:wait-on-semaphore ready :timeout 5))
                   (cancel-worker tok))
                 (sb-thread:join-thread th :timeout 5)
                 (check "Claude subagent cancellation kills its child immediately" (not (null err))))
               ;; Use a continuation so this checks a warm worker, not a racing spawn.
               (let* ((initial (list (msg "system" "S") (msg "user" "warmup")))
                      (reply (call-claude "opus" "low" initial))
                      (turn (append initial (list (msg "assistant" reply) (msg "user" "SLOW_CANCEL"))))
                      (fg-tok (make-worker-cancellation))
                      (fg-err nil)
                      (ready (sb-thread:make-semaphore))
                      (cmd *claude-cli-command*)
                      (th (sb-thread:make-thread
                           (lambda ()
                             (let ((*worker-cancellation* fg-tok)
                                   (*claude-cli-command* cmd))
                               (handler-case
                                   (call-claude "opus" "low" turn
                                                (lambda () (sb-thread:signal-semaphore ready)))
                                 (worker-cancelled-error (c) (setf fg-err c))))))))
                 (unwind-protect
                      (check "Claude foreground enters the blocked turn before cancellation"
                             (sb-thread:wait-on-semaphore ready :timeout 5))
                   (cancel-worker fg-tok))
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
                             (search "\"--system-prompt\"" log-text))))
               (uiop:with-current-directory (dir)
                 (let* ((session (open-session #P".infinity/"))
                        (*active-tool-session* session))
                   (unwind-protect
                        (let ((reply (with-output-to-string (out)
                                       (call-with-file-tools
                                        #'claude-transport
                                        (jobj "model" "sonnet"
                                              "messages" (vector (msg "system" "S")
                                                                 (msg "user" "MCP_CHECK")))
                                        (lambda (text) (write-string text out))))))
                          (check "Claude MCP lists and writes through Infinity without safe mode"
                                 (and (search "claude-mcp-ok" reply)
                                      (equal "written through Claude"
                                             (uiop:read-file-line "claude-native.txt"))))
                          (check "Claude MCP write is journaled"
                                 (find-if (lambda (event)
                                            (and (equal "command.finished" (gethash "event" event))
                                                 (equal "file" (gethash "command" event))
                                                 (equal "write" (gethash "op" event))
                                                 (equal "ok" (gethash "status" event))))
                                          (session-events session))))
                     (close-session session))))))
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
