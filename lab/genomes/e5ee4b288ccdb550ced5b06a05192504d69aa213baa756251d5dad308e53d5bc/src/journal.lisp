(in-package #:cl-user)

(eval-when (:compile-toplevel :load-toplevel :execute)
  (require :sb-posix))

(sb-alien:define-alien-routine ("flock" journal-flock) sb-alien:int
  (fd sb-alien:int) (operation sb-alien:int))

(defstruct (session (:constructor %make-session (stream)))
  id
  stream
  (mutex (sb-thread:make-mutex :name "journal writer"))
  (changed (sb-thread:make-waitqueue :name "journal changed"))
  (events (make-array 16 :adjustable t :fill-pointer 0))
  (next-call-seq 0))

(defun journal-call-seq-number (call-id)
  (when (and (stringp call-id)
             (>= (length call-id) 2)
             (char= #\c (char call-id 0))
             (every #'digit-char-p (subseq call-id 1)))
    (parse-integer call-id :start 1)))

(defun note-session-call-id-locked (session call-id)
  (let ((n (journal-call-seq-number call-id)))
    (when (and n (> n (session-next-call-seq session)))
      (setf (session-next-call-seq session) n))))

(defun allocate-session-call-id (session)
  (sb-thread:with-mutex ((session-mutex session))
    (format nil "c~D" (incf (session-next-call-seq session)))))

(defun session-cursor (session)
  (length (session-events session)))

(defun close-session (session)
  "Release the exclusive writer lock; the session's records remain readable."
  (sb-thread:with-mutex ((session-mutex session))
    (let ((stream (session-stream session)))
      (when (open-stream-p stream) (close stream))
      (sb-thread:condition-broadcast (session-changed session)))))

(defun open-journal-stream (path)
  (ensure-directories-exist path)
  (let ((fd (sb-posix:open path (logior sb-posix:o-rdwr sb-posix:o-creat sb-posix:o-append) #o600))
        (owned-by-stream nil))
    (unwind-protect
         (progn
           (sb-posix:fcntl fd sb-posix:f-setfd 1) ; FD_CLOEXEC
           (unless (zerop (journal-flock fd 6)) ; LOCK_EX | LOCK_NB on Linux
             (error "Cannot lock journal ~A (errno ~D); only one writer may open it."
                    path (sb-alien:get-errno)))
           (prog1 (sb-sys:make-fd-stream fd :pathname path :auto-close t :input t :output t
                                        :element-type '(unsigned-byte 8))
             (setf owned-by-stream t)))
      (unless owned-by-stream (sb-posix:close fd)))))

(defun journal-name-p (value)
  (and (stringp value) (plusp (length value))))

(defun replay-journal (session)
  (let ((stream (session-stream session))
        (line (make-array 256 :element-type '(unsigned-byte 8) :adjustable t :fill-pointer 0))
        (committed 0))
    (loop for byte = (read-byte stream nil nil) while byte do
      (if (/= byte 10)
          (vector-push-extend byte line)
          (let ((id (1+ (session-cursor session))))
            (handler-case
                (let* ((event (json-decode (sb-ext:octets-to-string line :external-format :utf-8)))
                       (name (gethash "event" event))
                       (session-id (gethash "session_id" event)))
                  (unless (and (journal-name-p name) (journal-name-p session-id)
                               (eql (gethash "id" event) id) (eql (gethash "version" event) 1)
                               (integerp (gethash "timestamp" event))
                               (if (= id 1) (string= name "session.opened")
                                   (and (string= session-id (session-id session))
                                        (string/= name "session.opened"))))
                    (error "Invalid record metadata"))
                  (when (= id 1) (setf (session-id session) session-id))
                  (when (member name '("command.started" "command.finished") :test #'string=)
                    (note-session-call-id-locked session (gethash "call_id" event)))
                  (vector-push-extend event (session-events session)))
              (error (condition) (error "Corrupt journal at line ~D: ~A" id condition)))
            (incf committed (1+ (length line)))
            (setf (fill-pointer line) 0))))
    ;; LF is the commit marker. Never decode a torn UTF-8 character, or append behind one.
    (when (plusp (length line))
      (sb-posix:ftruncate (sb-sys:fd-stream-fd stream) committed)
      (sb-posix:fsync (sb-sys:fd-stream-fd stream)))
    (file-position stream :end)))

(defun record-event-locked (session name &rest fields)
  "Append and sync before publishing; caller must hold (SESSION-MUTEX SESSION)."
  (let ((stream (session-stream session)) (event (apply #'jobj fields)))
    (unless (open-stream-p stream) (error "Session is closed"))
    (unless (and (journal-name-p name)
                 (if (zerop (session-cursor session)) (string= name "session.opened")
                     (string/= name "session.opened")))
      (error "Invalid journal event name: ~S" name))
    (dolist (key '("event" "id" "session_id" "version" "timestamp"))
      (when (nth-value 1 (gethash key event)) (error "Reserved journal field: ~A" key)))
    (setf (gethash "event" event) name
          (gethash "id" event) (1+ (session-cursor session))
          (gethash "session_id" event) (session-id session)
          (gethash "version" event) 1
          (gethash "timestamp" event) (- (get-universal-time) 2208988800)) ; Unix seconds
    (let ((bytes (sb-ext:string-to-octets (json-encode event) :external-format :utf-8))
          (committed nil))
      (unwind-protect
           (progn
             (write-sequence bytes stream)
             (write-byte 10 stream)
             (finish-output stream)
             (sb-posix:fsync (sb-sys:fd-stream-fd stream))
             (when (member name '("command.started" "command.finished") :test #'string=)
               (note-session-call-id-locked session (gethash "call_id" event)))
             (vector-push-extend event (session-events session))
             (setf committed t)
             (sb-thread:condition-broadcast (session-changed session)))
        ;; After an I/O failure only replay can tell whether this line made it.
        (unless committed (close stream :abort t))))
    event))

(defun record-event (session name &rest fields)
  "Append and sync before publishing; treat returned event data as read-only."
  (sb-thread:with-mutex ((session-mutex session))
    (apply #'record-event-locked session name fields)))

(defun open-session (directory)
  "Create or replay DIRECTORY/journal.jsonl. Call CLOSE-SESSION before reopening."
  (let* ((path (sb-ext:parse-native-namestring
                (concatenate 'string (sb-ext:native-namestring directory :as-file t) "/journal.jsonl")))
         (stream (open-journal-stream path))
         (session (%make-session stream))
         (ready nil))
    (unwind-protect
         (progn
           (replay-journal session)
           (when (zerop (session-cursor session))
             (setf (session-id session)
                   (with-open-file (uuid "/proc/sys/kernel/random/uuid") (read-line uuid)))
             (record-event session "session.opened"))
           (setf ready t)
           session)
      (unless ready (close stream :abort t)))))
