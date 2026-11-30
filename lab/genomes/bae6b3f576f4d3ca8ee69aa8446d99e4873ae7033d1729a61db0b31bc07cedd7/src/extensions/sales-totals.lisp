;;;; sales-totals.lisp -- reusable capability: summarize a sales CSV per region into JSON.
;;;;
;;;; CSV: header row names the columns (region, product, units, price_cents) in any order.
;;;; Handles RFC-4180 quoting (quoted commas, doubled "" quotes, embedded newlines),
;;;; CRLF or LF line endings, a UTF-8 BOM, blank lines and surrounding whitespace.
;;;; Usage (from the workspace root, ONE eval call):
;;;;   (sales-totals-write "data/sales.csv" "totals.json")
;;;; Output: {"REGION":{"orders":n,"units":sum_units,"revenue_cents":sum(units*price_cents)},...}

(defun sales-split-commas (line)
  "Split one CSV LINE into trimmed fields, honouring double-quoted fields."
  (first (sales-parse-csv line)))

(defun sales-trim (s)
  (string-trim '(#\Space #\Tab #\Return #\Newline) s))

(defun sales-parse-csv (text)
  "Parse TEXT as CSV. Return a list of rows, each a list of trimmed field strings.
Blank rows are dropped."
  (let ((rows '()) (row '()) (field (make-string-output-stream))
        (quoted nil) (i 0) (n (length text)))
    (labels ((end-field ()
               (push (sales-trim (get-output-stream-string field)) row))
             (end-row ()
               (end-field)
               (let ((r (reverse row)))
                 (unless (every (lambda (f) (string= f "")) r)
                   (push r rows)))
               (setf row '())))
      (loop while (< i n)
            do (let ((c (char text i)))
                 (cond (quoted
                        (cond ((and (char= c #\") (< (1+ i) n) (char= (char text (1+ i)) #\"))
                               (write-char #\" field)
                               (incf i))
                              ((char= c #\") (setf quoted nil))
                              (t (write-char c field))))
                       ((char= c #\") (setf quoted t))
                       ((char= c #\,) (end-field))
                       ((char= c #\Return) nil)
                       ((char= c #\Newline) (end-row))
                       (t (write-char c field))))
               (incf i))
      ;; Flush a final row that has no trailing newline.
      (let ((rest (get-output-stream-string field)))
        (when (or row (plusp (length rest)))
          (write-string rest field)
          (end-row))))
    (nreverse rows)))

(defun sales-read-file (path)
  (with-open-file (in path :direction :input :external-format :utf-8)
    (let* ((s (make-string (file-length in)))
           (n (read-sequence s in)))
      (subseq s 0 n))))

(defun sales-totals-from-csv (path)
  "Return a hash table region -> hash table with orders, units, revenue_cents for the CSV at PATH."
  (let* ((text (sales-read-file path))
         (text (if (and (plusp (length text)) (= (char-code (char text 0)) 65279))
                   (subseq text 1) text))
         (rows (sales-parse-csv text))
         (result (make-hash-table :test 'equal)))
    (when rows
      (let* ((cols (mapcar #'string-downcase (first rows)))
             (ri (position "region" cols :test #'equal))
             (ui (position "units" cols :test #'equal))
             (pc (position "price_cents" cols :test #'equal)))
        (unless (and ri ui pc)
          (error "sales CSV ~A lacks region/units/price_cents columns: ~S" path cols))
        (dolist (fields (rest rows))
          (let* ((region (nth ri fields))
                 (units (parse-integer (nth ui fields)))
                 (price (parse-integer (nth pc fields)))
                 (entry (or (gethash region result)
                            (setf (gethash region result)
                                  (let ((h (make-hash-table :test 'equal)))
                                    (setf (gethash "orders" h) 0
                                          (gethash "units" h) 0
                                          (gethash "revenue_cents" h) 0)
                                    h)))))
            (incf (gethash "orders" entry))
            (incf (gethash "units" entry) units)
            (incf (gethash "revenue_cents" entry) (* units price))))))
    result))

(defun sales-totals-write (&optional (csv "data/sales.csv") (out "totals.json"))
  "Compute per-region totals for CSV and write them as JSON to OUT. Returns the JSON string."
  (let ((json (json-encode (sales-totals-from-csv csv))))
    (with-open-file (o out :direction :output :if-exists :supersede
                           :if-does-not-exist :create :external-format :utf-8)
      (write-string json o)
      (terpri o))
    json))
