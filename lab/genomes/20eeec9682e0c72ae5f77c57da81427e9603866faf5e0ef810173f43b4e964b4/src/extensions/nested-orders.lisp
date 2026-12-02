;;; Nested orders aggregation (data track, level 5).
;;; (solve-nested-orders in-path out-path) reads a JSON list of orders, sums
;;; item totals (qty*unit_cents minus floor(qty*unit_cents*discount_pct/100))
;;; per customer tier and qty per sku over orders with status "paid", and
;;; writes {"paid_revenue_cents_by_tier":..., "paid_units_by_sku":...}.

(defun read-file-string (path)
  (with-open-file (s path :external-format :utf-8)
    (let ((str (make-string (file-length s))))
      (subseq str 0 (read-sequence str s)))))

(defun solve-nested-orders (in-path out-path)
  "Aggregate paid orders into the nested-orders summary and write it to OUT-PATH."
  (let ((orders (json-decode (read-file-string in-path)))
        (tiers (jobj))
        (skus (jobj)))
    (loop for o across orders
          when (equal (gethash "status" o) "paid")
          do (let ((tier (gethash "tier" (gethash "customer" o))))
               (unless (nth-value 1 (gethash tier tiers)) (setf (gethash tier tiers) 0))
               (loop for it across (gethash "items" o)
                     do (let* ((q (gethash "qty" it))
                               (u (gethash "unit_cents" it))
                               (p (gethash "discount_pct" it 0))
                               (gross (* q u))
                               (disc (floor (* gross p) 100))
                               (sku (gethash "sku" it)))
                          (incf (gethash tier tiers) (- gross disc))
                          (unless (nth-value 1 (gethash sku skus)) (setf (gethash sku skus) 0))
                          (incf (gethash sku skus) q)))))
    (let ((out (jobj "paid_revenue_cents_by_tier" tiers "paid_units_by_sku" skus)))
      (with-open-file (s out-path :direction :output :if-exists :supersede :external-format :utf-8)
        (write-string (json-encode out) s))
      (json-encode out))))
