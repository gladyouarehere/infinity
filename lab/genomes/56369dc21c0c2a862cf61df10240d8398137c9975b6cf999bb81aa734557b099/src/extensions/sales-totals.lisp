;;;; sales-totals.lisp -- reusable capability: summarize a sales CSV per region into JSON.
;;;;
;;;; CSV header: region,product,units,price_cents (order of columns found by name).
;;;; Handles quoted fields (commas and doubled "" inside quotes), CRLF or LF line
;;;; endings, a UTF-8 BOM, and blank lines.
;;;; Usage (from the workspace root, ONE eval call):
;;;;   (sales-totals-write "data/sales.csv" "totals.json")
;;;; Output: {"REGION":{"orders":n,"units":sum_units,"revenue_cents":sum(units*price_cents)},...}

(defun sales-split-commas (line)
  "Split one CSV LINE into fields, honoring double-quoted fields with \"\" escapes.
Unquoted fields are trimmed of surrounding spaces, tabs and CR characters."
  (let ((fields '()) (buf (make-string-output-stream)) (inq nil) (quoted nil)
        (i 0) (n (length line)))
    (flet ((finish ()
             (let ((s (get-output-stream-string buf)))
               (push (if quoted s (string-trim '(#\Space #\Tab #\Return) s)) fields)
               (setf quoted nil))))
      (loop while (< i n)
            do (let ((c (char line i)))
                 (cond (inq
                        (cond ((and (char= c #\") (< (1+ i) n) (char= (char line (1+ i)) #\"))
                               (write-char #\" buf) (incf i))
                              ((char= c #\") (setf inq nil))
                              (t (write-char c buf))))
                       ((char= c #\") (setf inq t quoted t))
                       ((char= c #\,) (finish))
                       ((member c '(#\Return #\Newline)) nil)
                       (t (write-char c buf))))
               (incf i))
      (finish))
    (nreverse fields)))

(defun sales-strip-bom (line)
  "Remove a leading UTF-8 byte-order mark character from LINE, if present."
  (if (and (> (length line) 0) (= (char-code (char line 0)) #xFEFF))
      (subseq line 1)
      line))

(defun sales-totals-from-csv (path)
  "Return a hash table region -> hash table with orders, units, revenue_cents for the CSV at PATH."
  (let ((result (make-hash-table :test 'equal))
        (cols nil)
        (first-line t))
    (with-open-file (in path :direction :input :external-format :utf-8)
      (loop for raw = (read-line in nil nil)
            while raw
            do (let* ((line (if first-line (sales-strip-bom raw) raw))
                      (fields (progn (setf first-line nil) (sales-split-commas line))))
                 (cond ((or (null fields)
                            (every (lambda (f) (string= f "")) fields))
                        nil)
                       ((null cols) (setf cols fields))
                       (t
                        (flet ((col (name)
                                 (let ((p (position name cols :test #'equal)))
                                   (unless p (error "sales CSV missing column ~A" name))
                                   (parse-integer (nth p fields)))))
                          (let* ((region (nth (position "region" cols :test #'equal) fields))
                                 (units (col "units"))
                                 (price (col "price_cents"))
                                 (entry (or (gethash region result)
                                            (setf (gethash region result)
                                                  (let ((h (make-hash-table :test 'equal)))
                                                    (setf (gethash "orders" h) 0
                                                          (gethash "units" h) 0
                                                          (gethash "revenue_cents" h) 0)
                                                    h)))))
                            (incf (gethash "orders" entry))
                            (incf (gethash "units" entry) units)
                            (incf (gethash "revenue_cents" entry) (* units price)))))))))
    result))

(defun sales-totals-write (&optional (csv "data/sales.csv") (out "totals.json"))
  "Compute per-region totals for CSV and write them as JSON to OUT. Returns the JSON string."
  (let ((json (json-encode (sales-totals-from-csv csv))))
    (with-open-file (o out :direction :output :if-exists :supersede
                           :if-does-not-exist :create :external-format :utf-8)
      (write-string json o)
      (terpri o))
    json))
