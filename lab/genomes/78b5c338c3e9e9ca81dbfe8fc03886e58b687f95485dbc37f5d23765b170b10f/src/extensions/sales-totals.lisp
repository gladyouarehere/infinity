;;;; sales-totals.lisp -- reusable capability: summarize a sales CSV per region into JSON.
;;;;
;;;; CSV header: region,product,units,price_cents (order of columns found by name).
;;;; Usage (from the workspace root, ONE eval call):
;;;;   (sales-totals-write "data/sales.csv" "totals.json")
;;;; Output: {"REGION":{"orders":n,"units":sum_units,"revenue_cents":sum(units*price_cents)},...}

(defun sales-split-commas (line)
  "Split LINE on commas, trimming surrounding whitespace from each field."
  (let ((fields '()) (start 0))
    (loop for i from 0 to (length line)
          do (when (or (= i (length line)) (char= (char line i) #\,))
               (push (string-trim '(#\Space #\Tab #\Return) (subseq line start i)) fields)
               (setf start (1+ i))))
    (nreverse fields)))

(defun sales-totals-from-csv (path)
  "Return a hash table region -> hash table with orders, units, revenue_cents for the CSV at PATH."
  (let ((result (make-hash-table :test 'equal))
        (cols nil))
    (with-open-file (in path :direction :input :external-format :utf-8)
      (loop for line = (read-line in nil nil)
            while line
            do (let ((fields (sales-split-commas line)))
                 (cond ((or (null fields) (equal (first fields) "")) nil)
                       ((null cols) (setf cols fields))
                       (t
                        (flet ((col (name)
                                 (parse-integer (nth (position name cols :test #'equal) fields))))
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
