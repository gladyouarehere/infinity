;;;; sales-totals-rejects.lisp -- reusable capability: sales CSV totals plus rejected line numbers.
;;;;
;;;; Line-based: line 1 is the header; blank/whitespace-only lines are skipped (neither counted
;;;; nor rejected). Region is trimmed and lowercased. A data row is rejected when units or
;;;; price_cents is not all ASCII digits (after trimming); rejected rows are not counted.
;;;; Usage (from the workspace root, ONE eval call):
;;;;   (sales-totals-rejects-write "data/sales.csv" "totals.json")
;;;; Output: {"totals":{REGION:{"orders":n,"units":sum,"revenue_cents":sum}},"rejected_lines":[...]}

(defun sales2-digits-p (s)
  "True when S is a non-empty string of ASCII digits only."
  (and (stringp s) (plusp (length s)) (every (lambda (c) (char<= #\0 c #\9)) s)))

(defun sales2-split-lines (text)
  "Split TEXT on newlines, dropping a trailing carriage return from each line."
  (let ((acc '()) (start 0))
    (loop for p = (position #\Newline text :start start)
          do (push (string-right-trim '(#\Return) (subseq text start (or p (length text)))) acc)
             (if p (setf start (1+ p)) (return)))
    (nreverse acc)))

(defun sales-totals-rejects-compute (csv)
  "Return (values totals-hash rejected-line-numbers-sorted) for the CSV at CSV."
  (let* ((text (sales-read-file csv))
         (text (if (and (plusp (length text)) (= (char-code (char text 0)) 65279))
                   (subseq text 1) text))
         (totals (make-hash-table :test 'equal))
         (rejected '())
         (cols nil) (ri nil) (ui nil) (pc nil))
    (loop for line in (sales2-split-lines text)
          for lineno from 1
          for trimmed = (sales-trim line)
          unless (string= trimmed "")
            do (let ((fields (mapcar #'sales-trim (sales-split-commas trimmed))))
                 (if (null cols)
                     (progn
                       (setf cols (mapcar #'string-downcase fields)
                             ri (position "region" cols :test #'equal)
                             ui (position "units" cols :test #'equal)
                             pc (position "price_cents" cols :test #'equal))
                       (unless (and ri ui pc)
                         (error "sales CSV ~A lacks region/units/price_cents columns: ~S" csv cols)))
                     (let ((region (string-downcase (or (nth ri fields) "")))
                           (u (nth ui fields))
                           (p (nth pc fields)))
                       (if (and (sales2-digits-p u) (sales2-digits-p p))
                           (let* ((units (parse-integer u))
                                  (price (parse-integer p))
                                  (entry (or (gethash region totals)
                                             (setf (gethash region totals)
                                                   (let ((h (make-hash-table :test 'equal)))
                                                     (setf (gethash "orders" h) 0
                                                           (gethash "units" h) 0
                                                           (gethash "revenue_cents" h) 0)
                                                     h)))))
                             (incf (gethash "orders" entry))
                             (incf (gethash "units" entry) units)
                             (incf (gethash "revenue_cents" entry) (* units price)))
                           (push lineno rejected))))))
    (values totals (sort rejected #'<))))

(defun sales-totals-rejects-write (&optional (csv "data/sales.csv") (out "totals.json"))
  "Write {\"totals\":...,\"rejected_lines\":[...]} for CSV to OUT. Returns the JSON string."
  (multiple-value-bind (totals rejected) (sales-totals-rejects-compute csv)
    (let* ((top (make-hash-table :test 'equal))
           (json nil))
      (setf (gethash "totals" top) totals
            (gethash "rejected_lines" top) (coerce rejected 'vector))
      (setf json (json-encode top))
      (with-open-file (o out :direction :output :if-exists :supersede
                             :if-does-not-exist :create :external-format :utf-8)
        (write-string json o)
        (terpri o))
      json)))
