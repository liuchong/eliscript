;;; bootstrap-emitter-oracle.el --- Normalize seed emission output -*- lexical-binding: t; -*-

;;; Code:

(let* ((tests-directory
        (file-name-directory (or load-file-name buffer-file-name)))
       (project-directory
        (file-name-directory (directory-file-name tests-directory))))
  (add-to-list 'load-path tests-directory)
  (add-to-list 'load-path (expand-file-name "compiler" project-directory)))

(setq coding-system-for-read 'utf-8-unix
      coding-system-for-write 'utf-8-unix)
(set-terminal-coding-system 'utf-8-unix)

(require 'json)
(require 'bootstrap-tests)

(let ((fixture (getenv "ELISCRIPT_EMITTER_FIXTURE")))
  (unless fixture
    (error "ELISCRIPT_EMITTER_FIXTURE is required"))
  (princ
   (eliscript-bootstrap-tests-ascii-json
    (eliscript-bootstrap-tests-serialize-json
     (eliscript-bootstrap-tests-emitter-results fixture)))))

;;; bootstrap-emitter-oracle.el ends here
