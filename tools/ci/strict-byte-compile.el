;;; strict-byte-compile.el --- Strict byte compilation split by core and Org editor layers -*- lexical-binding: t; -*-

;;; Commentary:

;; Run strict Emacs Lisp byte compilation (`byte-compile-error-on-warn' = t)
;; for either the core non-Org layer (`--scope core', default), the Org
;; editor layer (`--scope org'), or both (`--scope all'), cleaning any `.elc'
;; files before and after compilation.

;;; Code:

(require 'bytecomp)

(defconst eliscript-strict-byte-compile--core-tests
  '("tests/eliscript-tests.el"
    "tests/eliscript-analyzer-depth-tests.el"
    "tests/eliscript-lower-depth-tests.el"
    "tests/eliscript-emitter-depth-tests.el"
    "tests/eliscript-ir-await-cache-tests.el"
    "tests/eliscript-reader-preprocess-tests.el"
    "tests/eliscript-number-spelling-tests.el"
    "tests/eliscript-transient-depth-tests.el"
    "tests/eliscript-portable-depth-tests.el"
    "tests/eliscript-project-tests.el"
    "tests/eliscript-mode-tests.el"
    "tests/eliscript-worker-tests.el"
    "tests/bootstrap-tests.el"
    "tests/eliscript-clean-tests.el"
    "tests/eliscript-syntax-tests.el")
  "Core non-Org ERT test files checked under strict byte compilation.")

(defconst eliscript-strict-byte-compile--org-tests
  '("tests/eliscript-org-tests.el")
  "Org editor ERT test files requiring full Emacs with Org-mode.")

(defun eliscript-strict-byte-compile--dir-files (root subdir)
  "Return sorted `.el' file paths relative to ROOT inside SUBDIR."
  (let ((dir (expand-file-name subdir root))
        (prefix (file-name-as-directory subdir)))
    (mapcar (lambda (name) (concat prefix name))
            (sort (directory-files dir nil "\\.el\\'") #'string<))))

(defun eliscript-strict-byte-compile--files (root scope)
  "Return the ordered list of `.el' paths under ROOT for SCOPE."
  (let ((core-files
         (append (eliscript-strict-byte-compile--dir-files root "compiler")
                 (eliscript-strict-byte-compile--dir-files root "editor")
                 '("tools/clean.el" "tools/ci/strict-byte-compile.el")
                 (eliscript-strict-byte-compile--dir-files root "tools/worker")
                 eliscript-strict-byte-compile--core-tests))
        (org-files
         (append (eliscript-strict-byte-compile--dir-files root "tools/org")
                 eliscript-strict-byte-compile--org-tests)))
    (cond
     ((string= scope "core") core-files)
     ((string= scope "org") org-files)
     ((string= scope "all") (append core-files org-files))
     (t (error "Unknown strict-byte-compile scope: %s" scope)))))

(defun eliscript-strict-byte-compile--clean-elc (directory)
  "Recursively delete `.elc' files under DIRECTORY, pruning ignored roots."
  (when (and (file-directory-p directory) (not (file-symlink-p directory)))
    (dolist (name (directory-files directory nil "\\`[^.]\\|^\\.[^.]"))
      (let ((full (expand-file-name name directory)))
        (cond
         ((file-symlink-p full) nil)
         ((file-directory-p full)
          (unless (member name '(".git" "node_modules" "_worktree"))
            (eliscript-strict-byte-compile--clean-elc full)))
         ((string-suffix-p ".elc" name)
          (delete-file full)))))))

(defun eliscript-strict-byte-compile--parse-args (args)
  "Parse command-line ARGS and return the selected scope string."
  (let ((scope "core"))
    (while args
      (let ((arg (pop args)))
        (cond
         ((string= arg "--") nil)
         ((string= arg "--scope")
          (unless args
            (error "Option --scope requires an argument (core, org, or all)"))
          (setq scope (pop args)))
         ((string-prefix-p "--scope=" arg)
          (setq scope (substring arg (length "--scope="))))
         (t
          (error "Unknown option for strict-byte-compile: %s" arg)))))
    (unless (member scope '("core" "org" "all"))
      (error "Invalid --scope %S (expected core, org, or all)" scope))
    scope))

(defun eliscript-strict-byte-compile-run (root scope)
  "Strictly byte-compile SCOPE files inside ROOT and return non-nil on pass."
  (eliscript-strict-byte-compile--clean-elc root)
  (let ((failed nil)
        (default-directory (file-name-as-directory root))
        (load-path (append (mapcar (lambda (sub) (expand-file-name sub root))
                                   '("compiler" "editor" "tools" "tools/org" "tools/worker"))
                           load-path))
        (byte-compile-error-on-warn t))
    (unwind-protect
        (dolist (file (eliscript-strict-byte-compile--files root scope))
          (condition-case err
              (unless (batch-byte-compile-file (expand-file-name file root))
                (setq failed t))
            (error
             (message "%s: %s" file (error-message-string err))
             (setq failed t))))
      (eliscript-strict-byte-compile--clean-elc root))
    (not failed)))

(when (and noninteractive (not (bound-and-true-p byte-compile-current-file)))
  (let* ((script (file-truename (or load-file-name buffer-file-name)))
         (root (directory-file-name
                (expand-file-name "../.." (file-name-directory script))))
         (args command-line-args-left)
         (ok nil))
    (setq command-line-args-left nil)
    (condition-case err
        (let ((scope (eliscript-strict-byte-compile--parse-args args)))
          (setq ok (eliscript-strict-byte-compile-run root scope)))
      (error
       (message "strict-byte-compile: %s" (error-message-string err))
       (setq ok nil)))
    (kill-emacs (if ok 0 1))))

(provide 'eliscript-strict-byte-compile)
;;; strict-byte-compile.el ends here
