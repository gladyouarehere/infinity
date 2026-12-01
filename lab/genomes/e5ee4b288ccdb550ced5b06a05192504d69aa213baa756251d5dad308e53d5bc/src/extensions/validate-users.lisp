(defun vu-lines (path)
  "Non-empty lines of PATH with CR removed."
  (with-open-file (s path :external-format :utf-8)
    (loop for l = (read-line s nil) while l
          for m = (string-right-trim '(#\Return) l)
          unless (string= m "") collect m)))

(defun vu-split (s)
  "Split S on commas keeping empty fields."
  (loop with start = 0 for p = (position #\, s :start start)
        collect (subseq s start p) while p do (setf start (1+ p))))

(defun vu-email-ok (e)
  "Email rule."
  (let ((at (position #\@ e)))
    (and at (= 1 (count #\@ e)) (> at 0)
         (let* ((d (subseq e (1+ at))) (n (length d)))
           (and (> n 2)
                (loop for i from 1 below (1- n) thereis (char= (char d i) #\.)))))))

(defun vu-age-ok (a)
  "Age rule: digits only, 13..120."
  (and (plusp (length a)) (every (lambda (c) (char<= #\0 c #\9)) a)
       (<= 13 (parse-integer a) 120)))

(defun solve-validate-users (&optional (in "data/users.csv") (cfile "data/countries.txt") (out "validation.json"))
  "Validate users and write validation.json."
  (let ((codes (mapcar (lambda (s) (string-trim " " s)) (vu-lines cfile)))
        valid (errs nil))
    (dolist (l (cdr (vu-lines in)))
      (let* ((f (vu-split l)) (id (parse-integer (string-trim " " (first f))))
             (bad (append (unless (vu-age-ok (third f)) '("age"))
                          (unless (member (fourth f) codes :test #'string=) '("country"))
                          (unless (vu-email-ok (second f)) '("email")))))
        (if bad (push (cons id bad) errs) (push id valid))))
    (with-open-file (o out :direction :output :if-exists :supersede)
      (format o "{\"valid_ids\":[~{~a~^,~}],\"errors\":{~{~a~^,~}}}"
              (sort valid #'<)
              (mapcar (lambda (e) (format nil "\"~a\":[~{\"~a\"~^,~}]" (car e) (cdr e)))
                      (sort errs #'< :key #'car))))
    t))
