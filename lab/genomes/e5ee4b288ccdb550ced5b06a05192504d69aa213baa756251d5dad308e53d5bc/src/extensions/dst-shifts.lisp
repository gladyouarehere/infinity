;;; DST-aware worked minutes per employee and ISO week (data track, level 11).
;;; (solve-dst-shifts in-path out-path) reads employee,start,end CSV rows with
;;; Berlin wall-clock times, converts to UTC honouring the EU DST rules
;;; (CEST from 02:00 on last Sunday of March to 03:00 on last Sunday of October,
;;; local clock), sums elapsed minutes per employee per ISO week of the start
;;; date, and writes {employee: {"YYYY-Www": minutes}} to OUT-PATH.

(defun dst-split (s ch)
  (let ((pos (position ch s)))
    (if pos
        (cons (subseq s 0 pos) (dst-split (subseq s (1+ pos)) ch))
        (list s))))

(defun dst-read (path)
  (with-open-file (s path :external-format :utf-8)
    (let ((str (make-string (file-length s))))
      (subseq str 0 (read-sequence str s)))))

(defun dst-days-of (y m d)
  "Days since 1970-01-01 of the civil date Y-M-D."
  (floor (- (encode-universal-time 0 0 0 d m y 0) 2208988800) 86400))

(defun dst-year (days)
  (nth-value 5 (decode-universal-time (+ (* days 86400) 2208988800) 0)))

(defun dst-last-sunday (y m)
  "Days since epoch of the last Sunday of month M (3 or 10) in year Y."
  (let ((d31 (dst-days-of y m 31)))
    (- d31 (mod (+ d31 4) 7))))

(defun dst-parse-local (str)
  "Wall-clock minutes since epoch (as if UTC) for \"YYYY-MM-DD HH:MM\"."
  (let* ((parts (dst-split str #\Space))
         (d (dst-split (first parts) #\-))
         (tm (dst-split (second parts) #\:)))
    (+ (* 1440 (dst-days-of (parse-integer (first d))
                            (parse-integer (second d))
                            (parse-integer (third d))))
       (* 60 (parse-integer (first tm)))
       (parse-integer (second tm)))))

(defun dst-to-utc (local)
  "UTC minutes since epoch for a Berlin wall-clock LOCAL value."
  (let* ((y (dst-year (floor local 1440)))
         (s (+ (* 1440 (dst-last-sunday y 3)) 60))
         (e (+ (* 1440 (dst-last-sunday y 10)) 60))
         (cet (- local 60)))
    (if (and (>= cet s) (< cet e)) (- local 120) cet)))

(defun dst-iso-week (days)
  "ISO week label like 2026-W09 for the date at DAYS since epoch."
  (let* ((wd (1+ (mod (+ days 3) 7)))
         (thu (+ (- days wd) 4))
         (y (dst-year thu))
         (jan1 (dst-days-of y 1 1)))
    (format nil "~D-W~2,'0D" y (1+ (floor (- thu jan1) 7)))))

(defun solve-dst-shifts (in-path out-path)
  "Write per-employee, per-ISO-week elapsed minutes to OUT-PATH; return the JSON text."
  (let* ((lines (remove "" (mapcar (lambda (l) (string-trim '(#\Space #\Tab #\Return) l))
                                   (dst-split (dst-read in-path) #\Newline))
                        :test #'string=))
         (result (jobj)))
    (dolist (line (rest lines))
      (let* ((f (mapcar (lambda (x) (string-trim '(#\Space #\Tab #\Return) x))
                        (dst-split line #\,)))
             (emp (first f))
             (ls (dst-parse-local (second f)))
             (le (dst-parse-local (third f)))
             (week (dst-iso-week (floor ls 1440)))
             (mins (- (dst-to-utc le) (dst-to-utc ls)))
             (table (or (gethash emp result)
                        (setf (gethash emp result) (jobj)))))
        (incf (gethash week table 0) mins)))
    (let ((txt (json-encode result)))
      (with-open-file (s out-path :direction :output :if-exists :supersede :external-format :utf-8)
        (write-string txt s))
      txt)))
