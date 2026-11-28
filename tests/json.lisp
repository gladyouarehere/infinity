(in-package #:cl-user)

(defun run-json-tests ()
  (let* ((doc (json-decode "{\"a\":[{},[],false,null,true,{\"nest\":[42]}],\"\":\"\"}"))
         (a (gethash "a" doc)))
    (check "nested object and array" (equalp #(42) (gethash "nest" (aref a 5))))
    (check "empty object" (and (hash-table-p (aref a 0)) (zerop (hash-table-count (aref a 0)))))
    (check "empty array distinct from empty string" (and (vectorp (aref a 1))
                                                          (not (stringp (aref a 1)))
                                                          (zerop (length (aref a 1)))
                                                          (equal "" (gethash "" doc))))
    (check "false, null and true remain distinct" (equalp #(:false :null :true) (subseq a 2 5)))
    (check "object round trip" (equalp doc (json-decode (json-encode doc)))))
  (check "JSON whitespace" (eq :true (json-decode (format nil "~C~Ctrue~C " #\Tab #\Return #\Newline))))
  (let* ((escaped "\"\\\"\\\\\\/\\b\\f\\n\\r\\t\\u0000\"")
         (plain (map 'string #'code-char '(34 92 47 8 12 10 13 9 0)))
         (encoded (json-encode plain)))
    (check "all JSON string escapes" (string= plain (json-decode escaped)))
    (check "encoder escapes controls" (and (every (lambda (c) (>= (char-code c) 32)) encoded)
                                          (string= plain (json-decode encoded)))))
  (check "raw Unicode, BMP escape and surrogate pair"
         (string= "雪雪🚀" (json-decode "\"雪\\u96eA\\uD83D\\uDE80\"")))
  (check "escaped Unicode object key" (equalp #(1) (gethash "🚀" (json-decode "{\"\\ud83d\\ude80\":[1]}"))))
  (check "Unicode string and escaped key round trip"
         (string= "雪🚀" (gethash "\"" (json-decode (json-encode (jobj "\"" "雪🚀"))))))
  (let ((values (json-decode "[-0,0.5,-12.25e-1,17E+2,1e0,123456789012345678901234567890]")))
    (check "integer, decimal and exponent numbers"
           (every #'= values #(0 0.5d0 -1.225d0 1700 1 123456789012345678901234567890))))
  (let ((values #(10000000000000000000000 -0.125d0 1.25f0 1d-120)))
    (check "encoded numbers use JSON notation" (every #'= values (json-decode (json-encode values)))))
  (flet ((invalid-p (thunk) (handler-case (progn (funcall thunk) nil) (error () t))))
    (dolist (bad '("" "   " "false true" "nul" "False" "[1,]" "[,1]" "[1 2]" "[" "[}"
                   "{\"a\":1,}" "{a:1}" "{\"a\"1}" "{\"a\":}" "{}!" "01" "-01" "+1" "-"
                   "1." ".1" "1e" "1e+" "1e+-2" "1/2" "NaN" "Infinity" "1d0" "#.(+ 1 2)"
                   "\"abc" "\"x\\" "\"\\x\"" "\"\\u12\"" "\"\\u00xz\"" "\"\\udc00\""
                   "\"\\ud800\"" "\"\\ud800\\u0061\""))
      (check (format nil "reject malformed JSON ~S" bad) (invalid-p (lambda () (json-decode bad)))))
    (check "reject raw newline in string"
           (invalid-p (lambda () (json-decode (format nil "\"a~%b\"")))))
    (check "reject non-JSON whitespace"
           (invalid-p (lambda () (json-decode (format nil "~Cnull" (code-char 12))))))
    (check "reject double-float overflow cleanly as a JSON error"
           (handler-case (progn (json-decode "1e309") nil)
             (error (c) (search "double-float range" (princ-to-string c)))))
    (check "zero with huge exponent decodes cleanly to zero"
           (= 0.0d0 (json-decode "0e10000")))
    (check "reject unrepresentable Lisp value" (invalid-p (lambda () (json-encode '(1 2)))))
    (check "reject nonfinite float" (invalid-p (lambda () (json-encode sb-ext:double-float-positive-infinity))))))
