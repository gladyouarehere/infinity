;;; Quoted CSV aggregation (data-transfer track, level 2).
;;; (solve-csv-totals IN-PATH OUT-PATH) reads a CSV whose columns may appear in
;;; any order and writes {region: {"orders": n, "units": n, "revenue_cents": n}}.
;;; Fields follow RFC 4180: a quoted field may contain commas, doubled quotes
;;; ("") and even embedded newlines.  Region keys keep their exact text.

(defun csvt-read-file (path)
  "Return the contents of PATH as a UTF-8 string."
  (with-open-file (s path :external-format :utf-8)
    (let ((text (make-string (file-length s))))
      (subseq text 0 (read-sequence text s)))))

(defun csvt-parse (text)
  "Parse CSV TEXT into a list of records, each a list of field strings."
  (let ((records '()) (fields '()) (field (make-string-output-stream))
        (quoted nil) (i 0) (n (length text)))
    (labels ((finish-field ()
               (push (get-output-stream-string field) fields)
               (setf field (make-string-output-stream)))
             (finish-record ()
               (finish-field)
               (push (nreverse fields) records)
               (setf fields '())))
      (loop while (< i n)
            for ch = (char text i)
            do (cond
                 (quoted
                  (cond ((char= ch #\")
                         (if (and (< (1+ i) n) (char= (char text (1+ i)) #\"))
                             (progn (write-char #\" field) (incf i 2))
                             (progn (setf quoted nil) (incf i))))
                        (t (write-char ch field) (incf i))))
                 ((char= ch #\") (setf quoted t) (incf i))
                 ((char= ch #\,) (finish-field) (incf i))
                 ((char= ch #\Newline) (finish-record) (incf i))
                 ((char= ch #\Return) (incf i))
                 (t (write-char ch field) (incf i))))
      (let ((last (get-output-stream-string field)))
        (unless (and (null fields) (string= last ""))
          (push last fields)
          (push (nreverse fields) records))))
    (nreverse records)))

(defun csvt-normalize-name (s)
  "Normalize a header cell: trim spaces/CR/BOM, downcase, hyphens to underscores."
  (string-downcase
   (substitute #\_ #\-
               (string-trim (list #\Space #\Tab #\Return #\Newline (code-char #xFEFF))
                            s))))

(defun csvt-integer (s)
  "Non-negative integer from S (surrounding whitespace allowed), else NIL."
  (let ((trimmed (string-trim (list #\Space #\Tab #\Return #\Newline) s)))
    (when (and (plusp (length trimmed))
               (every (lambda (c) (char<= #\0 c #\9)) trimmed))
      (parse-integer trimmed))))

(defun csvt-row-field (row i)
  "Field I of ROW, or NIL when ROW is short."
  (and i (< i (length row)) (nth i row)))

(defun csvt-aggregate (text)
  "Return the JSON totals object (a string) for CSV TEXT.
Columns are found by header name, so any column order works."
  (let* ((records (csvt-parse text))
         (header (and records (mapcar #'csvt-normalize-name (first records))))
         (ri (position "region" header :test #'string=))
         (ui (position "units" header :test #'string=))
         (price-i (position "price_cents" header :test #'string=))
         (table (make-hash-table :test #'equal)))
    (unless (and header ri ui price-i)
      (error "CSV header ~S lacks region, units or price_cents." header))
    (dolist (row (rest records))
      (unless (and (= 1 (length row)) (string= (first row) ""))
        (let* ((region (string-trim (list #\Space #\Tab #\Return)
                                    (or (csvt-row-field row ri) "")))
               (units (csvt-integer (or (csvt-row-field row ui) "")))
               (price (csvt-integer (or (csvt-row-field row price-i) ""))))
          (when (and units price (plusp (length region)))
            (let ((entry (gethash region table)))
              (unless entry
                (setf entry (list 0 0 0))
                (setf (gethash region table) entry))
              (incf (first entry))
              (incf (second entry) units)
              (incf (third entry) (* units price)))))))
    (let ((regions (sort (loop for region being the hash-keys of table collect region)
                         #'string<)))
      (with-output-to-string (s)
        (write-char #\{ s)
        (loop for region in regions
              for entry = (gethash region table)
              for firstp = t then nil
              do (unless firstp (write-char #\, s))
                 (write-string (json-encode region) s)
                 (format s ":{\"orders\":~d,\"units\":~d,\"revenue_cents\":~d}"
                         (first entry) (second entry) (third entry)))
        (write-char #\} s)))))

(defun solve-csv-totals (in-path out-path)
  "Aggregate quoted CSV IN-PATH by region and write JSON totals to OUT-PATH.
Returns the JSON text that was written."
  (let ((json (csvt-aggregate (csvt-read-file in-path))))
    (with-open-file (s out-path :direction :output :if-exists :supersede
                              :external-format :utf-8)
      (write-string json s))
    json))
