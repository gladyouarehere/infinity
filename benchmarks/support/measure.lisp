(defun monotonic-nanoseconds ()
  (multiple-value-bind (seconds nanoseconds) (sb-unix:clock-gettime sb-unix:clock-monotonic)
    (+ (* seconds 1000000000) nanoseconds)))

(defvar *measurements* nil)

(defun measure (label operation verify &optional prepare)
  (let ((samples nil))
    (dotimes (i 23)
      (when prepare (funcall prepare i))
      (let* ((start (monotonic-nanoseconds))
             (result (funcall operation i))
             (ticks (- (monotonic-nanoseconds) start)))
        (funcall verify result)
        (when (>= i 3)
          (push (/ ticks 1000000d0) samples))))
    (setf samples (sort samples #'<))
    (push (list label (/ (+ (nth 9 samples) (nth 10 samples)) 2) (nth 18 samples))
          *measurements*)))

(defun run-benchmark (title suite)
  (let ((dir (uiop:ensure-directory-pathname
              (uiop:run-program '("mktemp" "-d" "/tmp/infinity-benchmark.XXXXXXXX")
                                :output '(:string :stripped t)))))
    (unwind-protect (uiop:with-current-directory (dir) (funcall suite))
      (uiop:delete-directory-tree dir :validate t)))

  (format t "~&| ~18A | ~9@A | ~9@A |~%|--------------------|-----------|-----------|~%"
          title "Median ms" "p95 ms")
  (dolist (row (sort *measurements* #'< :key #'second))
    (apply #'format t "| ~18A | ~9,3F | ~9,3F |~%" row)))
