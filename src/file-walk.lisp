(in-package #:cl-user)

(eval-when (:compile-toplevel :load-toplevel :execute)
  (require :sb-posix))

(defun read-sorted-directory-names (directory &key include-hidden)
  "Return entry names and whether the directory could be read in full."
  (let ((handle nil) (names '()) (complete t))
    (unwind-protect
         (handler-case
             (progn
               (setf handle (sb-posix:opendir directory))
               (loop for entry = (sb-posix:readdir handle)
                     until (sb-alien:null-alien entry)
                     for name = (handler-case (sb-posix:dirent-name entry)
                                  (sb-int:character-decoding-error () (setf complete nil)))
                     when (and name (plusp (length name))
                               (if include-hidden
                                   (not (member name '("." "..") :test #'string=))
                                   (char/= (char name 0) #\.)))
                       do (push name names)))
           (sb-posix:syscall-error () (setf complete nil)))
      (when handle (sb-posix:closedir handle)))
    (values (sort names #'string<) complete)))

(defun walk-file-entries (root recursive callback)
  "Call (callback path kind) for each visible entry below ROOT.
Kind is :file or :directory; ROOT itself is never reported. Hidden names,
symlinks and special files are skipped, as are unreadable directories and
entries that vanish mid-walk, so one bad subtree cannot abort the listing.
Returns true when every directory and entry could be inspected. Paths are
native namestrings. The callback may exit nonlocally; directory handles are
still closed."
  (labels ((join (directory name)
             (cond ((string= directory ".") name)
                   ((and (plusp (length directory))
                         (char= (char directory (1- (length directory))) #\/))
                    (concatenate 'string directory name))
                   (t (concatenate 'string directory "/" name))))
           (walk (directory)
             (multiple-value-bind (names complete) (read-sorted-directory-names directory)
               (dolist (name names)
                 (let* ((path (join directory name))
                        (mode (handler-case (sb-posix:stat-mode (sb-posix:lstat path))
                                (error () (setf complete nil) nil))))
                   (cond ((null mode) nil)
                         ((sb-posix:s-isdir mode)
                          (funcall callback path :directory)
                          (when (and recursive (not (walk path)))
                            (setf complete nil)))
                         ((sb-posix:s-isreg mode)
                          (funcall callback path :file)))))
               complete)))
    (walk (if (stringp root) root (namestring root)))))

(defparameter *file-list-limit* 200)

(defun file-list-basename-match-p (matcher basename)
  (or (null matcher)
      (multiple-value-bind (start end) (funcall matcher basename 0)
        (declare (ignore end))
        (not (null start)))))

(defun file-list-tool (path pattern recursive)
  (let ((root (if (stringp path) path (namestring path))))
    (handler-case
        (let ((matcher (and pattern (compile-file-pattern pattern)))
              (entries '())
              (count 0)
              (truncated nil))
          (block listing
            (flet ((collect (entry-path kind)
                     (when (file-list-basename-match-p matcher
                                                       (subseq entry-path (1+ (or (position #\/ entry-path :from-end t) -1))))
                       (if (>= count *file-list-limit*)
                           (setf truncated t)
                           (progn
                             (push (jobj "path" entry-path
                                         "type" (if (eq kind :file) "file" "directory"))
                                   entries)
                             (incf count)))
                       (when truncated (return-from listing)))))
              (let ((mode (handler-case (sb-posix:stat-mode (sb-posix:lstat root))
                            (error () (error "No such file: ~A" root)))))
                (cond ((sb-posix:s-isreg mode) (collect root :file))
                      ((sb-posix:s-isdir mode)
                       (unless (walk-file-entries root recursive #'collect)
                         (setf truncated t)))
                      (t (error "Not a regular file or directory: ~A" root))))))
          (jobj "path" root
                "entries" (coerce (nreverse entries) 'vector)
                "count" count
                "truncated" (if truncated :true :false)))
      (error (condition)
        (jobj "path" root
              "error" (princ-to-string condition)
              "entries" #()
              "count" 0
              "truncated" :false)))))
