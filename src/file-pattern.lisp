(in-package #:cl-user)

;;; file-pattern: a small regular-expression compiler and matcher for file tools.
;;;
;;; Syntax (case-sensitive):
;;;   c          ordinary character matches itself
;;;   \c         literal c; \n, \t and \r are newline, tab and return
;;;   .          any character except newline
;;;   ^          start of string (index 0)
;;;   $          end of string
;;;   [abc]      one character from the set; ranges such as a-z are allowed
;;;   [^abc]     one character not in the set; ] first in the set is literal
;;;   * + ?      greedy repetition of the preceding atom: 0+, 1+, 0 or 1
;;;   \* etc.    backslash makes any metacharacter literal
;;; Groups, alternation, intervals and lazy quantifiers are rejected.
;;;
;;; (compile-file-pattern pattern) returns a matcher called as (string start).
;;; It searches forward from START and returns the first match's own start and
;;; exclusive end as (values match-start match-end), or nil. Failed states are
;;; memoized and each search has a step budget, so no pattern can backtrack
;;; exponentially; exceeding *file-pattern-step-limit* signals an error.

(defvar *file-pattern-step-limit* 4000000)

(defun file-pattern-escaped-char (pattern index end)
  "Return the escaped character at INDEX (just past the backslash) and the next index."
  (when (>= index end)
    (error "Trailing backslash in file pattern."))
  (values (case (char pattern index)
            (#\n #\Newline)
            (#\r #\Return)
            (#\t #\Tab)
            (otherwise (char pattern index)))
          (1+ index)))

(defun file-pattern-class-char (pattern index end)
  (if (char= (char pattern index) #\\)
      (file-pattern-escaped-char pattern (1+ index) end)
      (values (char pattern index) (1+ index))))

(defun file-pattern-class (pattern index end)
  "Parse a class whose [ is at INDEX-1; return a character test and the next index."
  (let ((negated (and (< index end) (char= (char pattern index) #\^))))
    (when negated (incf index))
    (let ((chars '()) (ranges '()))
      (when (and (< index end) (char= (char pattern index) #\]))
        (push #\] chars)
        (incf index))
      (loop while (and (< index end) (char/= (char pattern index) #\])) do
        (multiple-value-bind (first next)
            (file-pattern-class-char pattern index end)
          (setf index next)
          (if (and (< (1+ index) end)
                   (char= (char pattern index) #\-)
                   (char/= (char pattern (1+ index)) #\]))
              (multiple-value-bind (last after)
                  (file-pattern-class-char pattern (1+ index) end)
                (when (char> first last)
                  (error "Descending range in file pattern."))
                (push (cons first last) ranges)
                (setf index after))
              (push first chars))))
      (unless (and (< index end) (char= (char pattern index) #\]))
        (error "Unterminated character class in file pattern."))
      (values (lambda (ch)
                (let ((hit (or (member ch chars :test #'char=)
                               (some (lambda (range)
                                       (char<= (car range) ch (cdr range)))
                                     ranges))))
                  (if negated (not hit) (not (null hit)))))
              (1+ index)))))

(defun file-pattern-tokens (pattern)
  "Compile PATTERN into a vector of (kind value quantifier) tokens."
  (check-type pattern string)
  (when (> (length pattern) 512) (error "File patterns are limited to 512 characters."))
  (let ((tokens '()) (index 0) (end (length pattern)))
    (flet ((emit (kind value) (push (list kind value :one) tokens))
           (repeat (quantifier)
             (when (or (null tokens) (not (eq (third (first tokens)) :one)))
               (error "Quantifier without one preceding atom in file pattern."))
             (setf (third (first tokens)) quantifier)))
      (loop while (< index end) do
        (let* ((ch (char pattern index))
              (quantifier (case ch (#\* :star) (#\+ :plus) (#\? :opt))))
          (cond
            (quantifier (repeat quantifier) (incf index))
            ((find ch "()|{}")
             (error "Unsupported syntax ~S in file pattern." ch))
            ((char= ch #\\)
             (multiple-value-bind (literal next)
                 (file-pattern-escaped-char pattern (1+ index) end)
               (emit :char literal)
               (setf index next)))
            ((char= ch #\.) (emit :any nil) (incf index))
            ((char= ch #\^) (emit :bol nil) (incf index))
            ((char= ch #\$) (emit :eol nil) (incf index))
            ((char= ch #\[)
             (multiple-value-bind (test next)
                 (file-pattern-class pattern (1+ index) end)
               (emit :class test)
               (setf index next)))
            (t (emit :char ch) (incf index)))))
      (coerce (nreverse tokens) 'vector))))

(defun compile-file-pattern (pattern)
  "Return a matcher of (string start) yielding (values match-start match-end) or nil."
  (let* ((tokens (file-pattern-tokens pattern))
         (count (length tokens)))
    (when (every (lambda (token) (and (eq :char (first token)) (eq :one (third token)))) tokens)
      (let ((literal (map 'string #'second tokens)))
        (return-from compile-file-pattern
          (lambda (string start)
            (let ((at (search literal string :start2 start)))
              (when at (values at (+ at count))))))))
    (lambda (string start)
      (check-type string string)
      (unless (and (integerp start) (<= 0 start) (<= start (length string)))
        (error "Invalid start index ~S for file pattern." start))
      (let ((size (length string))
            (steps 0)
            (failed (make-hash-table :test 'equal)))
        (labels ((count-step ()
                   (when (> (incf steps) *file-pattern-step-limit*)
                     (error "File pattern matching step limit exceeded.")))
                 (advance (token position)
                   (count-step)
                   (ecase (first token)
                     (:bol (when (zerop position) position))
                     (:eol (when (= position size) position))
                     (:char (when (and (< position size)
                                       (char= (char string position) (second token)))
                              (1+ position)))
                     (:any (when (and (< position size)
                                      (char/= (char string position) #\Newline))
                             (1+ position)))
                     (:class (when (and (< position size)
                                        (funcall (second token) (char string position)))
                               (1+ position)))))
                 (match-at (index position)
                   (cond ((= index count) position)
                         ((gethash (cons index position) failed) nil)
                         (t
                          (count-step)
                          (let* ((token (aref tokens index))
                                 (next (1+ index))
                                 (quantifier (third token))
                                 (result
                                   (case quantifier
                                     (:one
                                      (let ((after (advance token position)))
                                        (and after (match-at next after))))
                                     (:opt
                                      (or (let ((after (advance token position)))
                                            (and after (match-at next after)))
                                          (match-at next position)))
                                     (otherwise
                                      ;; Longest first, then backtrack. A zero-width
                                      ;; match advances nothing, so it ends the loop.
                                      (let ((at position) (matched nil))
                                        (loop for after = (advance token at)
                                              while after do
                                                (setf matched t)
                                                (when (<= after at) (return))
                                                (setf at after))
                                        (when (or matched (eq quantifier :star))
                                          (loop for p from at
                                                downto (if (and (eq quantifier :plus) (> at position))
                                                           (1+ position)
                                                           position)
                                                thereis (match-at next p))))))))
                            (unless result
                              (setf (gethash (cons index position) failed) t))
                            result)))))
          (block found
            (loop for begin from start to size do
              (let ((result (match-at 0 begin)))
                (when result (return-from found (values begin result)))))
          nil))))))
