;;; eliscript-ir-emitter.el --- Direct ECMAScript emission from IR -*- lexical-binding: t; -*-

;;; Commentary:

;; This backend consumes analyzed IR without reconstructing reader-shaped
;; forms.  It intentionally shares only formatting and symbol helpers with the
;; compatibility form emitter so both backends keep byte-identical output.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'eliscript-emitter)
(require 'eliscript-ir)
(require 'eliscript-source-map)

(defvar eliscript-ir-emitter--record-source-spans nil)
(defvar eliscript-ir-emitter--binding-temporaries nil)
(defvar eliscript-ir-emitter--tdz-state nil)
(defvar eliscript-ir-emitter--await-cache nil
  "Node-identity await results owned by one module emission, including nil.")
(defun eliscript-ir-emitter--tdz-scope (parent)
  (cons (make-hash-table :test #'equal) parent))
(defun eliscript-ir-emitter--tdz-find (scope name)
  (let ((missing (make-symbol "missing")) record found)
    (while (and scope (not found))
      (setq record (gethash name (car scope) missing))
      (if (eq record missing) (setq scope (cdr scope)) (setq found t)))
    (when found record)))
(defun eliscript-ir-emitter--tdz-pattern (node scope)
  (let ((pending (list node)))
    (while pending
      (let* ((item (pop pending)) (kind (eliscript-ir-node-kind item))
             (children (eliscript-ir-node-children item)))
        (pcase kind
          ('binding-name (puthash (eliscript-emitter--binding-name (eliscript-ir-node-value item)) nil (car scope)))
          ('map-binding-entry (push (car children) pending))
          ((or 'array-binding-pattern 'map-binding-pattern)
           (dolist (child (reverse children)) (push child pending))))))))

(defun eliscript-ir-emitter--tdz-bind (node scope)
  (if (eliscript-ir-property node :pattern)
      (eliscript-ir-emitter--tdz-pattern (car (eliscript-ir-node-children node)) scope)
    (puthash (eliscript-emitter--binding-name (eliscript-ir-node-value node)) nil (car scope))))
(defun eliscript-ir-emitter--tdz-pattern-defaults (node scope state)
  (eliscript-ir-emitter--tdz-walk node scope state (list (list :pattern-defaults node scope))))

(defun eliscript-ir-emitter--tdz-defaults (node scope state)
  (when (eliscript-ir-property node :pattern)
    (eliscript-ir-emitter--tdz-pattern-defaults (car (eliscript-ir-node-children node)) scope state)))
(defun eliscript-ir-emitter--tdz-statements (nodes)
  "Return top-level statement NODES with module declarations flattened."
  (let ((pending (list nodes)) statements)
    (while pending
      (let ((siblings (pop pending)))
        (when siblings
          (let ((node (car siblings)))
            (push (cdr siblings) pending)
            (if (eq (eliscript-ir-node-kind node) 'module-declaration)
                (push (eliscript-ir-node-children node) pending)
              (push node statements))))))
    (nreverse statements)))

(defun eliscript-ir-emitter--tdz-predeclare (statements scope state)
  (dolist (node statements)
    (let ((name (eliscript-ir-node-value node)))
      (pcase (eliscript-ir-node-kind node)
        ('variable-declaration
         (let ((record (eliscript-emitter--tdz-declare state name (eliscript-ir-property node :mutable))))
           (puthash node record (plist-get state :declarations))
           (puthash (eliscript-emitter--binding-name name) record (car scope))))
        ('function-declaration
         (let ((key (eliscript-emitter--binding-name name)))
           (puthash key (eliscript-emitter--tdz-function state key) (car scope))
           (when (eliscript-ir-property node :portable)
             (push key (plist-get state :exported)))))
        ('export-declaration
         (dolist (reference (eliscript-ir-node-children node))
           (push (eliscript-emitter--binding-name (eliscript-ir-node-value reference)) (plist-get state :exported))))
        ('import-declaration
         (setf (plist-get state :imports) t)
         (dolist (child (eliscript-ir-node-children node))
           (puthash (eliscript-emitter--binding-name (eliscript-ir-node-value child)) nil (car scope))))))
    (setf (plist-get state :position) (1+ (plist-get state :position)))))

(defun eliscript-ir-emitter--tdz-walk (node scope state &optional jobs)
  "Resolve TDZ references in source order with explicit scope actions."
  (let ((pending (or jobs (list (list :walk node scope)))))
    (while pending
      (let* ((job (pop pending)) (item (nth 1 job)) (current (nth 2 job))
             (kind (eliscript-ir-node-kind item)) (children (eliscript-ir-node-children item)) tasks)
        (pcase (car job)
          (:bind (eliscript-ir-emitter--tdz-bind item current))
          (:defaults
           (when (eliscript-ir-property item :pattern)
             (push (list :pattern-defaults (car children) current) pending)))
          (:pattern-defaults
           (pcase kind
             ('map-binding-entry
              (setq tasks (append (and (> (length children) 2) (list (list :walk (nth 2 children) current)))
                                  (list (list :pattern-defaults (car children) current)))))
             ((or 'array-binding-pattern 'map-binding-pattern)
              (setq tasks (mapcar (lambda (child) (list :pattern-defaults child current)) children)))))
          (:walk
           (pcase kind
             ((or 'reference 'assignment-pair)
              (let ((record (eliscript-ir-emitter--tdz-find current (eliscript-emitter--tdz-root (eliscript-ir-node-value item)))))
                (cond ((eliscript-emitter--tdz-variable-p record)
                       (eliscript-emitter--tdz-site state (if (eq kind 'reference) :read :write) record item))
                      ((and record (eq kind 'reference))
                       (eliscript-emitter--tdz-reference state record))))
              (setq tasks (mapcar (lambda (child) (list :walk child current)) children)))
             ('raw-javascript (eliscript-emitter--tdz-raw state))
             ((or 'function-declaration 'function-expression)
              (let* ((count (eliscript-ir-property item :parameter-count)) (parameters (seq-take children count))
                     (child (eliscript-ir-emitter--tdz-scope current)))
                (setq tasks (append (mapcar (lambda (parameter) (list :defaults parameter current)) parameters)
                                    (mapcar (lambda (parameter) (list :bind parameter child)) parameters)
                                    (mapcar (lambda (body) (list :walk body child)) (nthcdr count children))))))
             ((or 'lexical-bindings 'binding-loop)
              (let* ((count (eliscript-ir-property item :binding-count)) (bindings (seq-take children count))
                     (sequential (eliscript-ir-property item :sequential)) (child (eliscript-ir-emitter--tdz-scope current))
                     reversed)
                (dolist (binding bindings)
                  (let ((outer (if sequential child current))
                        (values (if (eliscript-ir-property binding :pattern) (cdr (eliscript-ir-node-children binding))
                                  (eliscript-ir-node-children binding))))
                    (dolist (value values) (push (list :walk value outer) reversed))
                    (push (list :defaults binding outer) reversed)
                    (when sequential (push (list :bind binding child) reversed))))
                (unless sequential (dolist (binding bindings) (push (list :bind binding child) reversed)))
                (dolist (body (nthcdr count children)) (push (list :walk body child) reversed))
                (setq tasks (nreverse reversed))))
             ('catch-clause
              (let ((child (eliscript-ir-emitter--tdz-scope current)))
                (setq tasks (append (list (list :defaults (car children) current) (list :bind (car children) child))
                                    (mapcar (lambda (body) (list :walk body child)) (cdr children))))))
             ((or 'quoted-literal 'import-declaration 'export-declaration) nil)
             (_ (setq tasks (mapcar (lambda (child) (list :walk child current)) children))))))
        (dolist (task (reverse tasks)) (push task pending))))))

(defun eliscript-ir-emitter--tdz-prepare (program)
  (let ((state (eliscript-emitter--tdz-state-create))
        (scope (eliscript-ir-emitter--tdz-scope nil))
        (statements (eliscript-ir-emitter--tdz-statements (eliscript-ir-program-body program))))
    (eliscript-ir-emitter--tdz-predeclare statements scope state)
    ;; No lookup can resolve to a tracked module variable in this case. In
    ;; particular a function-only runtime needs no second walk of every body.
    (when (plist-get state :variables)
      (let ((position 0))
        (dolist (node statements)
          (setf (plist-get state :owner)
                (if (eq (eliscript-ir-node-kind node) 'function-declaration)
                    (eliscript-emitter--binding-name (eliscript-ir-node-value node))
                  position))
          (setq position (1+ position))
          (eliscript-ir-emitter--tdz-walk node scope state)))
      (eliscript-emitter--tdz-finalize state))
    state))



(defconst eliscript-ir-emitter--literal-runtime-import
  "import { hashMap as __eliscript_hash_map, hashSet as __eliscript_hash_set, keyword as __eliscript_keyword, list as __eliscript_list, queue as __eliscript_queue, symbol as __eliscript_symbol, vector as __eliscript_vector } from \"eliscript/runtime/literals.mjs\";\n"
  "Generated import for canonical language literal construction.")

(defconst eliscript-ir-emitter--collection-runtime-import
  "import { count as __eliscript_count, nth as __eliscript_nth } from \"eliscript/runtime/core/collection.mjs\";\n"
  "Generated import for protocol-driven collection operations.")

(defconst eliscript-ir-emitter--list-runtime-import
  "import { cons as __eliscript_cons, first as __eliscript_first, rest as __eliscript_rest } from \"eliscript/runtime/core/list.mjs\";\n"
  "Generated import for canonical persistent List operations.")

(defconst eliscript-ir-emitter--value-runtime-import
  "import { equalValues as __eliscript_equal } from \"eliscript/runtime/core/value.mjs\";\n"
  "Generated import for canonical language value equality.")

(defconst eliscript-ir-emitter--binding-runtime
    "import { bindingGet as __eliscript_binding_get } from \"eliscript/runtime/binding.mjs\";\nconst __eliscript_binding_missing = Symbol(\"eliscript.binding.missing\");\n")

(defun eliscript-ir-emitter--locate (node output)
  "Mark OUTPUT with NODE's source span when source-map recording is active."
  (if eliscript-ir-emitter--record-source-spans
      (eliscript-source-map-mark output (eliscript-ir-node-span node))
    output))

(defun eliscript-ir-emitter--emit-binding-name (node)
  "Emit the binding name represented by NODE with its source location."
  (eliscript-ir-emitter--locate
   node
   (eliscript-emitter--binding-name (eliscript-ir-node-value node))))

(defun eliscript-ir-emitter--emit-array-binding-pattern (node)
  "Emit array binding pattern NODE."
  (let* ((children (eliscript-ir-emitter--children node))
         (rest (eliscript-ir-property node :rest))
         (last-index (1- (length children)))
         (index 0)
         parts
         last-hole)
    (dolist (child children)
      (setq last-hole (eq (eliscript-ir-node-kind child) 'binding-hole))
      (push
       (cond
        ((and rest (= index last-index))
         (concat "..."
                 (eliscript-ir-emitter--emit-binding-pattern-node child)))
        (last-hole "")
        (t (eliscript-ir-emitter--emit-binding-pattern-node child)))
       parts)
      (setq index (1+ index)))
    (eliscript-ir-emitter--locate
     node
     (format "[%s%s]"
             (string-join (nreverse parts) ", ")
             (if (and last-hole (not rest)) "," "")))))

(defun eliscript-ir-emitter--map-binding-pattern-p (node)
  "Return non-nil when binding wrapper NODE owns a map pattern."
  (and (eliscript-ir-property node :pattern)
       (eq (eliscript-ir-node-kind
            (car (eliscript-ir-emitter--children node)))
           'map-binding-pattern)))

(defun eliscript-ir-emitter--binding-temporary (node)
  "Return the stable generated source binding for map wrapper NODE."
  (or (cdr (assq node eliscript-ir-emitter--binding-temporaries))
      (let ((name (eliscript-emitter--fresh-name)))
        (push (cons node name) eliscript-ir-emitter--binding-temporaries)
        name)))

(defun eliscript-ir-emitter--emit-map-binding-pattern (node source)
  "Emit declarations that bind map pattern NODE from SOURCE exactly once."
  (let* ((children (eliscript-ir-emitter--children node))
         (entry-count (eliscript-ir-property node :entry-count))
         (entries (cl-subseq children 0 entry-count))
         (as (and (eliscript-ir-property node :as)
                  (nth entry-count children)))
         parts)
    (when as
      (push (format "let %s = %s;"
                    (eliscript-ir-emitter--emit-binding-name as) source)
            parts))
    (dolist (entry entries)
      (let* ((entry-children (eliscript-ir-emitter--children entry))
             (target (nth 0 entry-children))
             (key (nth 1 entry-children))
             (default (and (eliscript-ir-property entry :default)
                           (nth 2 entry-children)))
             (temporary (eliscript-emitter--fresh-name))
             (resolved
              (format "(%s === __eliscript_binding_missing ? %s : %s)"
                      temporary
                      (if default
                          (eliscript-ir-emitter-emit-expression default)
                        "null")
                      temporary)))
        (push
         (format "const %s = __eliscript_binding_get(%s, %s, __eliscript_binding_missing);"
                 temporary source
                 (eliscript-ir-emitter-emit-expression key))
         parts)
        (push
         (eliscript-ir-emitter--emit-pattern-setup target resolved)
         parts)))
    (string-join (nreverse parts) "\n")))

(defun eliscript-ir-emitter--emit-pattern-setup (pattern source)
  "Emit mutable bindings for structural PATTERN initialized from SOURCE."
  (pcase (eliscript-ir-node-kind pattern)
    ('binding-name
     (format "let %s = %s;"
             (eliscript-ir-emitter--emit-binding-name pattern) source))
    ('array-binding-pattern
     (format "let %s = %s;"
             (eliscript-ir-emitter--emit-array-binding-pattern pattern)
             source))
    ('map-binding-pattern
     (eliscript-ir-emitter--emit-map-binding-pattern pattern source))
    (_ (eliscript-emitter--fail
        "invalid IR binding setup node: %S"
        (eliscript-ir-node-kind pattern)))))

(defun eliscript-ir-emitter--emit-binding-setup (binding)
  "Emit map declarations owned by binding wrapper BINDING."
  (if (eliscript-ir-emitter--map-binding-pattern-p binding)
      (eliscript-ir-emitter--emit-map-binding-pattern
       (car (eliscript-ir-emitter--children binding))
       (eliscript-ir-emitter--binding-temporary binding))
    ""))

(defun eliscript-ir-emitter--emit-binding-setups (bindings)
  "Emit map declarations for BINDINGS, skipping scalar and vector targets."
  (string-join
   (cl-remove-if
    #'string-empty-p
    (mapcar #'eliscript-ir-emitter--emit-binding-setup bindings))
   "\n"))

(defun eliscript-ir-emitter--binding-default-value (binding)
  "Return omitted initializer text for binding wrapper BINDING."
  (if (and (eliscript-ir-property binding :pattern)
           (not (eliscript-ir-emitter--map-binding-pattern-p binding)))
      "[]"
    "null"))

(defun eliscript-ir-emitter--emit-binding-pattern-node (node)
  "Emit structural binding pattern NODE."
  (pcase (eliscript-ir-node-kind node)
    ('binding-name (eliscript-ir-emitter--emit-binding-name node))
    ('binding-hole "")
    ('array-binding-pattern
     (eliscript-ir-emitter--emit-array-binding-pattern node))
    ('map-binding-pattern
     (eliscript-emitter--fail
      "map binding patterns require a generated source binding"))
    (_ (eliscript-emitter--fail
        "invalid IR binding pattern node: %S"
        (eliscript-ir-node-kind node)))))

(defun eliscript-ir-emitter--emit-binding-target (node)
  "Emit scalar or structured binding wrapper NODE."
  (if (eliscript-ir-emitter--map-binding-pattern-p node)
      (eliscript-ir-emitter--binding-temporary node)
    (if (eliscript-ir-property node :pattern)
      (eliscript-ir-emitter--emit-binding-pattern-node
       (car (eliscript-ir-emitter--children node)))
      (eliscript-ir-emitter--emit-binding-name node))))

(defun eliscript-ir-emitter--binding-initializer (node)
  "Return lexical binding NODE's initializer child, or nil."
  (let ((children (eliscript-ir-emitter--children node)))
    (car (if (eliscript-ir-property node :pattern)
             (cdr children)
           children))))

(defun eliscript-ir-emitter--emit-parameter (node)
  "Emit function parameter binding NODE."
  (let ((name (eliscript-ir-emitter--emit-binding-target node))
        (pattern (eliscript-ir-property node :pattern)))
    (pcase (eliscript-ir-property node :parameter-kind)
      ('optional
       (concat name " = "
               (if pattern
                   (eliscript-ir-emitter--binding-default-value node)
                 "null")))
      ('rest (concat "..." name))
      (_ name))))

(defun eliscript-ir-emitter--children (node)
  "Return NODE's child list."
  (or (eliscript-ir-node-children node) nil))

(defun eliscript-ir-emitter--require-arity (node minimum &optional maximum)
  "Require NODE to have between MINIMUM and MAXIMUM children."
  (eliscript-emitter--require-arity
   (symbol-name (or (eliscript-ir-node-value node)
                    (eliscript-ir-node-kind node)))
   (eliscript-ir-emitter--children node)
   minimum maximum))

(defun eliscript-ir-emitter--emit-arguments (nodes)
  "Emit comma-separated argument NODES."
  (mapconcat #'eliscript-ir-emitter-emit-expression nodes ", "))

(defun eliscript-ir-emitter--emit-callee (node)
  "Emit NODE in a position where ECMAScript expects a callable value."
  (let ((output (eliscript-ir-emitter-emit-expression node)))
    (cond
     ((and (eq (eliscript-ir-node-kind node) 'reference)
           (eliscript-emitter--qualified-apply-callee-p (eliscript-ir-node-value node)))
      (format "__eliscript_at(%s, \"apply\")" (substring output 0 -6)))
     ((eq (eliscript-ir-node-kind node) 'reference) output)
     (t (format "(%s)" output)))))

(defun eliscript-ir-emitter--boolean-p (node)
  "Whether NODE is proven to produce a JavaScript boolean."
  (pcase (eliscript-ir-node-kind node)
    ('literal (memq (eliscript-ir-node-value node) '(t false)))
    ('raw-javascript
     (let* ((nodes (eliscript-ir-emitter--children node))
            (source (and (= (length nodes) 1)
                         (eq (eliscript-ir-node-kind (car nodes)) 'literal)
                         (eliscript-ir-node-value (car nodes)))))
       (and (stringp source)
            (string-match-p "\\`!![A-Za-z_$][A-Za-z0-9_$]*\\'"
                            (string-trim source)))))
    ((or 'invoke 'conditional)
     (eliscript-ir-emitter--primitive-boolean-expression-p node))
    ('intrinsic
     (memq (eliscript-ir-node-value node)
           '(not = /= not= < <= > >= eq equal nil? undefined? null nullish?)))
    ('short-circuit
     (let ((nodes (eliscript-ir-emitter--children node)))
       (and nodes (cl-every #'eliscript-ir-emitter--boolean-p nodes))))))

(defun eliscript-ir-emitter--emit-test (node)
  "Emit logical tests iteratively, preserving Lisp truth at every leaf."
  (let ((pending (list (cons :node node))) parts)
    (while pending
      (let* ((task (pop pending)) (value (cdr task)))
        (if (eq (car task) :text) (push value parts)
          (let ((kind (eliscript-ir-node-kind value)) (children (eliscript-ir-emitter--children value)))
            (cond
             ((eq kind 'short-circuit)
              (let ((and-p (eq (eliscript-ir-node-value value) 'and)))
                (if (null children)
                    (push (eliscript-ir-emitter--locate value (if and-p "true" "false")) parts)
                  (push (cons :text ")") pending)
                  (let ((rest (reverse children)))
                    (while rest
                      (push (cons :node (pop rest)) pending)
                      (when rest (push (cons :text (if and-p " && " " || ")) pending))))
                  (push (cons :text (eliscript-ir-emitter--locate value "(")) pending))))
             ((and (eq kind 'intrinsic) (eq (eliscript-ir-node-value value) 'not) (= (length children) 1))
              (push (cons :text ")") pending)
              (push (cons :node (car children)) pending)
              (push (cons :text (eliscript-ir-emitter--locate value "!(")) pending))
             (t
              (let ((output (eliscript-ir-emitter-emit-expression value)))
                (push (if (eliscript-ir-emitter--boolean-p value) output
                        (concat "__eliscript_truthy(" output ")")) parts))))))))
    (apply #'concat (nreverse parts))))

(defun eliscript-ir-emitter--context-sequential-safe-p (bindings &optional parallel)
  "Whether BINDINGS can share one scope without TDZ or capture changes.
With PARALLEL, reject references to any of the new bindings."
  (if (if parallel (null bindings) (<= (length bindings) 1)) nil
  (let ((names (make-hash-table :test #'equal)) (index 0)
        (safe t))
    (dolist (binding bindings)
      (let ((name (eliscript-symbol-binding-name (eliscript-ir-node-value binding))))
        (if (gethash name names) (setq safe nil)
          (puthash name (1+ index) names)))
      (setq index (1+ index)))
    (setq index 0)
    (while (and safe (< index (length bindings)))
      (let* ((initializer (eliscript-ir-emitter--binding-initializer (nth index bindings)))
             (pending (and initializer (list initializer))))
        (while (and safe pending)
          (let* ((node (pop pending)) (kind (eliscript-ir-node-kind node)))
            (if (eq kind 'raw-javascript) (setq safe nil)
              (when (memq kind '(reference assignment-pair))
                (let* ((name (eliscript-symbol-reference-name (eliscript-ir-node-value node)))
                       (root (car (split-string name "\\.")))
                       (position (gethash root names)))
                  (when (and position (or parallel (> position index))) (setq safe nil))))
              (let ((children (eliscript-ir-emitter--children node)))
                (when (and (eq kind 'invoke)
                           (eliscript-ir-emitter--primitive-invocation-operator children t))
                  (setq children (cdr children)))
                (dolist (child children) (push child pending)))))))
      (setq index (1+ index)))
    safe)))

(defun eliscript-ir-emitter--emit-context-let (bindings body sequential returning)
  "Emit simple BINDINGS and BODY in statement or RETURNING context.
Initializers live outside the new binding scope, avoiding lexical TDZ.
Independent sequential bindings share a scope; uncertain groups stay nested."
  (if (null bindings)
      (if returning (eliscript-ir-emitter--emit-returning-body body)
        (eliscript-ir-emitter--emit-statement-body body))
    (if (eliscript-ir-emitter--context-sequential-safe-p bindings (not sequential))
        (let ((declarations
               (mapcar (lambda (binding)
                         (let ((initializer (eliscript-ir-emitter--binding-initializer binding)))
                           (concat "let " (eliscript-ir-emitter--emit-binding-target binding) " = "
                                   (if initializer (eliscript-ir-emitter-emit-expression initializer) "null") ";")))
                       bindings)))
          (concat "{\n" (eliscript-emitter--indent
                         (string-join (append declarations
                                              (list (if returning (eliscript-ir-emitter--emit-returning-body body)
                                                      (eliscript-ir-emitter--emit-statement-body body)))) "\n")) "\n}"))
    (let* ((group (if sequential (list (car bindings)) bindings))
           (temporaries (mapcar (lambda (_) (eliscript-emitter--fresh-name)) group))
           initializers declarations)
      (cl-mapc
       (lambda (binding temporary)
         (let ((initializer (eliscript-ir-emitter--binding-initializer binding)))
           (push (format "const %s = %s;" temporary
                         (if initializer
                             (eliscript-ir-emitter-emit-expression initializer)
                           "null")) initializers)))
       group temporaries)
      (cl-mapc
       (lambda (binding temporary)
         (push (format "let %s = %s;"
                       (eliscript-ir-emitter--emit-binding-target binding)
                       temporary) declarations))
       group temporaries)
      (push (eliscript-ir-emitter--emit-context-let
             (and sequential (cdr bindings)) body sequential returning)
            declarations)
      (concat "{\n"
              (eliscript-emitter--indent
               (string-join
                (append (nreverse initializers)
                        (list (concat "{\n"
                                      (eliscript-emitter--indent
                                       (string-join (nreverse declarations) "\n"))
                                      "\n}"))) "\n"))
              "\n}")))))

(defun eliscript-ir-emitter--emit-context-cond (clauses returning)
  "Emit conditional CLAUSES with discarded or RETURNING values."
  (let ((result (if returning "return null;" "")) frames)
    ;; Emit tests and bodies in source order, then assemble their already
    ;; emitted tails without consuming Lisp depth for sibling clauses.
    (while clauses
      (let* ((clause (pop clauses))
             (nodes (eliscript-ir-emitter--children clause))
             (test (car nodes)) (body (cdr nodes)))
        (if (and (eq (eliscript-ir-node-kind test) 'literal)
                 (eq (eliscript-ir-node-value test) t))
            (setq result (eliscript-ir-emitter--locate
                          clause
                          (if returning (eliscript-ir-emitter--emit-returning-body body)
                            (eliscript-ir-emitter--emit-statement-body body)))
                  clauses nil)
          (let ((condition (eliscript-ir-emitter--emit-test test))
                (consequent (if returning (eliscript-ir-emitter--emit-returning-body body)
                              (eliscript-ir-emitter--emit-statement-body body))))
            (push (list clause condition consequent) frames)))))
    (dolist (frame frames)
      (setq result
            (eliscript-ir-emitter--locate
             (nth 0 frame)
             (concat "if (" (nth 1 frame) ") {\n"
                     (eliscript-emitter--indent (nth 2 frame))
                     "\n} else {\n" (eliscript-emitter--indent result) "\n}"))))
    result))

(defun eliscript-ir-emitter--emit-context (node returning)
  "Emit NODE with explicit continuations for ordinary conditional trees."
  (if (and (memq (eliscript-ir-node-kind node) '(conditional lexical-bindings sequence))
           (not (eliscript-ir-emitter--contains-await-p node)))
      (eliscript-emitter--run-depth-plan #'eliscript-ir-emitter--depth-plan :context node returning)
    (eliscript-ir-emitter--emit-context-recursive node returning)))

(defun eliscript-ir-emitter--depth-plan (mode value options)
  "Describe the next ordinary IR emission step, preserving all child order."
  (pcase mode
    (:value (list :value value))
    (:test
     (let ((kind (eliscript-ir-node-kind value)) (children (eliscript-ir-emitter--children value)))
       (cond
        ((eq kind 'short-circuit)
         (let ((and-p (eq (eliscript-ir-node-value value) 'and)))
           (if (null children) (list :value (eliscript-ir-emitter--locate value (if and-p "true" "false")))
             (list :children (mapcar (lambda (node) (list :test node nil)) children)
                   (lambda (results) (list :value (concat (eliscript-ir-emitter--locate value "(")
                                                           (string-join results (if and-p " && " " || ")) ")")))))))
        ((and (eq kind 'intrinsic) (eq (eliscript-ir-node-value value) 'not) (= (length children) 1))
         (list :children (list (list :test (car children) nil))
               (lambda (results) (list :value (concat (eliscript-ir-emitter--locate value "!(") (car results) ")")))))
        (t (list :children (list (list :expression value nil))
                 (lambda (results) (list :value (if (eliscript-ir-emitter--boolean-p value) (car results)
                                                  (concat "__eliscript_truthy(" (car results) ")")))))))))
    (:expression
     (if (and (eliscript-ir-node-p value) (eq (eliscript-ir-node-kind value) 'conditional))
         (let ((children (eliscript-ir-emitter--children value)))
           (list :children
                 (list (list :test (nth 0 children) nil)
                       (list :expression (nth 1 children) nil)
                       (if (nth 2 children) (list :expression (nth 2 children) nil)
                         (list :value "null" nil)))
                 (lambda (results)
                   (list :value
                         (eliscript-ir-emitter--locate
                          value (format "(%s ? %s : %s)"
                                        (nth 0 results)
                                        (nth 1 results) (nth 2 results)))))))
       (list :value (eliscript-ir-emitter--emit-expression-recursive value))))
    (:body
     (if (null value) (list :value (if options "return null;" ""))
       (let ((remaining value) specs)
         (while remaining
           (push (list :context (car remaining) (and options (null (cdr remaining)))) specs)
           (setq remaining (cdr remaining)))
         (list :children (nreverse specs)
               (lambda (results) (list :value (string-join results "\n")))))))
    (:initializer
     (let ((initializer (eliscript-ir-emitter--binding-initializer value)))
       (if initializer
           (list :children (list (list :expression initializer nil))
                 (lambda (results) (list :value (car results))))
         (list :value (eliscript-ir-emitter--binding-default-value value)))))
    (:declaration
     (let ((name (eliscript-ir-emitter--emit-binding-target value)))
       (list :children (list (list :initializer value nil))
             (lambda (results) (list :value (concat "let " name " = " (car results) ";"))))))
    (:context-let
     (let ((bindings (nth 0 value)) (body (nth 1 value)) (sequential (nth 2 value)))
       (cond
        ((null bindings) (list :children (list (list :body body options))
                               (lambda (results) (list :value (car results)))))
        ((eliscript-ir-emitter--context-sequential-safe-p bindings (not sequential))
         (list :children (append (mapcar (lambda (binding) (list :declaration binding nil)) bindings)
                                 (list (list :body body options)))
               (lambda (results)
                 (list :value (concat "{\n" (eliscript-emitter--indent (string-join results "\n")) "\n}")))))
        (t
         (let* ((group (if sequential (list (car bindings)) bindings))
                (temporaries (mapcar (lambda (_binding) (eliscript-emitter--fresh-name)) group)))
           (list :children (mapcar (lambda (binding) (list :initializer binding nil)) group)
                 (lambda (results)
                   (let ((initializers (cl-mapcar (lambda (temporary text) (format "const %s = %s;" temporary text)) temporaries results))
                         (declarations (cl-mapcar (lambda (binding temporary)
                                                  (format "let %s = %s;" (eliscript-ir-emitter--emit-binding-target binding) temporary)) group temporaries)))
                     (list :children (list (list :context-let (list (and sequential (cdr bindings)) body sequential) options))
                           (lambda (tail)
                             (list :value
                                   (concat "{\n" (eliscript-emitter--indent
                                                   (string-join
                                                    (append initializers
                                                            (list (concat "{\n" (eliscript-emitter--indent
                                                                                 (string-join (append declarations tail) "\n")) "\n}"))) "\n")) "\n}"))))))))))))
    (:context
     (let ((kind (eliscript-ir-node-kind value)) (children (eliscript-ir-emitter--children value)))
       (cond
        ((eliscript-ir-emitter--contains-await-p value)
         (list :value (eliscript-ir-emitter--emit-context-recursive value options)))
        ((eq kind 'sequence)
         (list :children (list (list :body children options))
               (lambda (results) (list :value (eliscript-ir-emitter--locate value (car results))))))
        ((eq kind 'conditional)
         (list :children
               (list (list :test (nth 0 children) nil)
                     (list :context (nth 1 children) options)
                     (if (nth 2 children) (list :context (nth 2 children) options)
                       (list :value (if options "return null;" "") nil)))
               (lambda (results)
                 (list :value
                       (eliscript-ir-emitter--locate
                        value
                        (concat "if (" (nth 0 results) ") {\n"
                                (eliscript-emitter--indent (nth 1 results)) "\n}"
                                (if (or options (nth 2 children))
                                    (concat " else {\n" (eliscript-emitter--indent (nth 2 results)) "\n}") "")))))))
        ((and (eq kind 'lexical-bindings)
              (cl-every (lambda (binding) (not (eliscript-ir-property binding :pattern)))
                        (seq-take children (eliscript-ir-property value :binding-count))))
         (let ((split (eliscript-ir-emitter--split-counted-children value :binding-count)))
           (list :children (list (list :context-let (list (car split) (cadr split) (eliscript-ir-property value :sequential)) options))
                 (lambda (results) (list :value (eliscript-ir-emitter--locate value (car results)))))))
        (t (list :value (eliscript-ir-emitter--emit-context-recursive value options))))))
    (_ (error "unknown IR emission continuation mode: %S" mode))))

(defun eliscript-ir-emitter--emit-context-recursive (node returning)
  "Emit NODE with its value discarded or RETURNING from the current function."
  (let ((kind (eliscript-ir-node-kind node))
        (nodes (eliscript-ir-emitter--children node)))
    (eliscript-ir-emitter--locate
     node
     (cond
      ;; Keep asynchronous expression boundaries and their promise scheduling.
      ((eliscript-ir-emitter--contains-await-p node)
       (concat (if returning "return " "")
               (eliscript-ir-emitter-emit-expression node) ";"))
      ((eq kind 'sequence)
       (if returning (eliscript-ir-emitter--emit-returning-body nodes)
         (eliscript-ir-emitter--emit-statement-body nodes)))
      ((eq kind 'conditional)
       (concat "if (" (eliscript-ir-emitter--emit-test (car nodes)) ") {\n"
               (eliscript-emitter--indent
                (eliscript-ir-emitter--emit-context (nth 1 nodes) returning))
               "\n}"
               (if (or returning (nth 2 nodes))
                   (concat " else {\n"
                           (eliscript-emitter--indent
                            (if (nth 2 nodes)
                                (eliscript-ir-emitter--emit-context (nth 2 nodes) returning)
                              "return null;")) "\n}") "")))
      ((eq kind 'conditional-sugar)
       (concat "if ("
               (if (eq (eliscript-ir-node-value node) 'when)
                   (eliscript-ir-emitter--emit-test (car nodes))
                 (concat "(!" (eliscript-ir-emitter--emit-test (car nodes)) ")"))
               ") {\n"
               (eliscript-emitter--indent
                (if returning (eliscript-ir-emitter--emit-returning-body (cdr nodes))
                  (eliscript-ir-emitter--emit-statement-body (cdr nodes))))
               "\n}" (if returning " else {\n  return null;\n}" "")))
      ((eq kind 'conditional-chain)
       (eliscript-ir-emitter--emit-context-cond nodes returning))
      ((eq kind 'loop)
       (concat "while (" (eliscript-ir-emitter--emit-test (car nodes)) ") {\n"
               (eliscript-emitter--indent
                (eliscript-ir-emitter--emit-statement-body (cdr nodes)))
               "\n}" (if returning "\nreturn null;" "")))
      ((and (eq kind 'try-expression)
            (not (eliscript-ir-emitter--contains-raw-javascript-p node)))
       (eliscript-ir-emitter--emit-try-block node returning))
      ((and (eq kind 'lexical-bindings)
            (cl-every (lambda (binding)
                        (not (eliscript-ir-property binding :pattern)))
                      (seq-take nodes (eliscript-ir-property node :binding-count))))
       (pcase-let ((`(,bindings ,body)
                    (eliscript-ir-emitter--split-counted-children node :binding-count)))
         (eliscript-ir-emitter--emit-context-let
          bindings body (eliscript-ir-property node :sequential) returning)))
      (t (concat (if returning "return " "")
                 (eliscript-ir-emitter-emit-expression node) ";"))))))

(defun eliscript-ir-emitter--emit-returning-body (nodes)
  "Emit NODES as a block body that returns its final value."
  (if (null nodes) "return null;"
    (string-join
     (append (mapcar (lambda (node) (eliscript-ir-emitter--emit-context node nil))
                     (butlast nodes))
             (list (eliscript-ir-emitter--emit-context (car (last nodes)) t)))
     "\n")))

(defun eliscript-ir-emitter--emit-statement-body (nodes)
  "Emit NODES as statements whose values are discarded."
  (mapconcat (lambda (node) (eliscript-ir-emitter--emit-context node nil))
             nodes "\n"))

(defun eliscript-ir-emitter--some-node (value predicate excluded)
  "Search VALUE in preorder, pruning EXCLUDED kinds after the predicate."
  (let ((pending (list value)) found)
    (while (and pending (not found))
      (let ((item (pop pending)))
        (cond
         ((eliscript-ir-node-p item)
          (setq found (funcall predicate item))
          (unless (or found (memq (eliscript-ir-node-kind item) excluded))
            (push (eliscript-ir-emitter--children item) pending)))
         ((consp item)
          (push (cdr item) pending) (push (car item) pending)))))
    found))

(defun eliscript-ir-emitter--contains-raw-javascript-p (node)
  "Return non-nil when NODE contains any raw JavaScript form."
  (eliscript-ir-emitter--some-node
   node (lambda (item) (eq (eliscript-ir-node-kind item) 'raw-javascript)) nil))

(defun eliscript-ir-emitter--walk-program (program visitor)
  "Call VISITOR in the original IR preorder using explicit sibling frames."
  (unless (eliscript-ir-program-p program) (error "Expected an IR program: %S" program))
  (let ((pending (list (eliscript-ir-program-body program))))
    (while pending
      (let ((siblings (pop pending)))
        (when siblings
          (let ((node (car siblings)))
            (push (cdr siblings) pending)
            (funcall visitor node)
            (push (eliscript-ir-node-children node) pending)))))))

(defun eliscript-ir-emitter--cached-await-p (value cache)
  "Find await in VALUE, remembering completed node results in CACHE.

The explicit continuations retain preorder short circuiting: a later sibling
is never inspected after an earlier await, and a nested function is pruned.
Only IR nodes are cached; list tails remain ordinary sibling continuations."
  (let ((pending (list (cons :visit value)))
        (missing (make-symbol "uncomputed-await"))
        results)
    (while pending
      (let* ((task (pop pending)) (item (cdr task)))
        (pcase (car task)
          (:visit
           (cond
            ((eliscript-ir-node-p item)
             (let ((known (gethash item cache missing)))
               (if (not (eq known missing))
                   (push known results)
                 (pcase (eliscript-ir-node-kind item)
                   ('await-expression (puthash item t cache) (push t results))
                   ('function-expression (puthash item nil cache) (push nil results))
                   (_
                    (push (cons :cache item) pending)
                    (push (cons :visit (eliscript-ir-emitter--children item)) pending))))))
            ((consp item)
             (push (cons :tail (cdr item)) pending)
             (push (cons :visit (car item)) pending))
            (t (push nil results))))
          (:tail
           (unless (car results)
             (pop results)
             (push (cons :visit item) pending)))
          (:cache (puthash item (car results) cache)))))
    (car results)))

(defun eliscript-ir-emitter--contains-await-p (value)
  "Find await in the current function without recursive host calls."
  (if eliscript-ir-emitter--await-cache
      (eliscript-ir-emitter--cached-await-p value eliscript-ir-emitter--await-cache)
    (eliscript-ir-emitter--some-node value
      (lambda (node) (eq (eliscript-ir-node-kind node) 'await-expression)) '(function-expression))))

(defun eliscript-ir-emitter--emit-iife
    (parameters body arguments asynchronous)
  "Emit an IIFE with PARAMETERS, BODY, ARGUMENTS, and ASYNCHRONOUS mode."
  (if asynchronous
      (format "(await (async (%s) => {\n%s\n})(%s))"
              parameters body arguments)
    (format "((%s) => {\n%s\n})(%s)" parameters body arguments)))

(defun eliscript-ir-emitter--emit-do (nodes)
  "Emit NODES as one value-producing expression."
  (pcase (length nodes)
    (0 "null")
    (1 (eliscript-ir-emitter-emit-expression (car nodes)))
    (_ (eliscript-ir-emitter--emit-iife
        ""
        (eliscript-emitter--indent
         (eliscript-ir-emitter--emit-returning-body nodes))
        ""
        (eliscript-ir-emitter--contains-await-p nodes)))))

(defun eliscript-ir-emitter--split-counted-children (node property)
  "Split NODE children using count PROPERTY."
  (let* ((children (eliscript-ir-emitter--children node))
         (count (eliscript-ir-property node property)))
    (list (cl-subseq children 0 count)
          (nthcdr count children))))

(defun eliscript-ir-emitter--emit-function (node)
  "Emit function expression NODE."
  (pcase-let ((`(,parameters ,body)
               (eliscript-ir-emitter--split-counted-children
                node :parameter-count)))
    (format "(%s(%s) => {\n%s\n})"
            (if (eliscript-ir-property node :async) "async " "")
            (mapconcat
             (lambda (parameter)
               (eliscript-ir-emitter--emit-parameter parameter))
             parameters ", ")
            (eliscript-emitter--indent
             (eliscript-ir-emitter--emit-function-body parameters body)))))

(defun eliscript-ir-emitter--contains-recur-target-p (value target-kind)
  "Find a current-function recur without entering nested function bodies."
  (eliscript-ir-emitter--some-node value
    (lambda (node) (and (eq (eliscript-ir-node-kind node) 'recur)
                        (eq (eliscript-ir-property node :target-kind) target-kind)))
    '(recur function-expression)))

(defun eliscript-ir-emitter--emit-rebinding-target (binding temporary)
  "Assign TEMPORARY to mutable BINDING, including a destructuring target."
  (let ((target (eliscript-ir-emitter--emit-binding-target binding)))
    (if (eliscript-ir-property binding :pattern)
        (format "(%s = %s);" target temporary)
      (format "%s = %s;" target temporary))))

(defun eliscript-ir-emitter--emit-recur-tail (node target)
  "Emit tail-position recur NODE for TARGET."
  (unless (eq (eliscript-ir-property node :target-kind)
              (plist-get target :kind))
    (eliscript-emitter--fail "recur target does not match its enclosing loop"))
  (let* ((arguments (eliscript-ir-emitter--children node))
         (bindings (plist-get target :bindings))
         (temporaries
          (mapcar (lambda (_argument) (eliscript-emitter--fresh-name))
                  arguments))
         parts)
    (cl-mapc
     (lambda (temporary argument)
       (push
        (format "const %s = %s;"
                temporary
                (eliscript-ir-emitter-emit-expression argument))
        parts))
     temporaries arguments)
    (cl-mapc
     (lambda (binding temporary)
       (push
        (eliscript-ir-emitter--emit-rebinding-target binding temporary)
        parts))
     bindings temporaries)
    (push (format "continue %s;" (plist-get target :label)) parts)
    (eliscript-ir-emitter--locate
     node (string-join (nreverse parts) "\n"))))

(defun eliscript-ir-emitter--emit-tail-body (nodes target)
  "Emit NODES so their final value returns or recurs to TARGET."
  (if (null nodes)
      "return null;"
    (let ((initial (butlast nodes))
          (final (car (last nodes))))
      (string-join
       (append
        (mapcar
         (lambda (node)
           (concat (eliscript-ir-emitter-emit-expression node) ";"))
         initial)
        (list (eliscript-ir-emitter--emit-tail-node final target)))
       "\n"))))

(defun eliscript-ir-emitter--emit-tail-cond (clauses target)
  "Emit conditional CLAUSES in recur-aware tail position for TARGET."
  (let ((result "return null;") frames)
    (while clauses
      (let* ((clause (pop clauses))
             (children (eliscript-ir-emitter--children clause))
             (test (car children)) (body (cdr children)))
        (if (and (eq (eliscript-ir-node-kind test) 'literal)
                 (eq (eliscript-ir-node-value test) t))
            (setq result (eliscript-ir-emitter--locate
                          clause (eliscript-ir-emitter--emit-tail-body body target))
                  clauses nil)
          (let ((condition (eliscript-ir-emitter-emit-expression test))
                (consequent (eliscript-ir-emitter--emit-tail-body body target)))
            (push (list clause condition consequent) frames)))))
    (dolist (frame frames)
      (setq result (eliscript-ir-emitter--locate
                    (nth 0 frame)
                    (format "if (__eliscript_truthy(%s)) {\n%s\n} else {\n%s\n}"
                            (nth 1 frame) (eliscript-emitter--indent (nth 2 frame))
                            (eliscript-emitter--indent result)))))
    result))

(defun eliscript-ir-emitter--emit-tail-let (node target)
  "Emit lexical binding NODE in recur-aware tail position for TARGET."
  (pcase-let* ((`(,bindings ,body)
                (eliscript-ir-emitter--split-counted-children
                 node :binding-count))
               (sequential (eliscript-ir-property node :sequential))
               (parts nil))
    (if sequential
        (dolist (binding bindings)
          (push
           (format "let %s = %s;"
                   (eliscript-ir-emitter--emit-binding-target binding)
                   (let ((initializer
                          (eliscript-ir-emitter--binding-initializer binding)))
                     (if initializer
                         (eliscript-ir-emitter-emit-expression initializer)
                       (eliscript-ir-emitter--binding-default-value binding))))
           parts)
          (let ((setup (eliscript-ir-emitter--emit-binding-setup binding)))
            (unless (string-empty-p setup) (push setup parts))))
      (let ((temporaries
             (mapcar (lambda (_binding) (eliscript-emitter--fresh-name))
                     bindings)))
        (cl-mapc
         (lambda (binding temporary)
           (let ((initializer
                  (eliscript-ir-emitter--binding-initializer binding)))
             (push
              (format "const %s = %s;"
                      temporary
                      (if initializer
                          (eliscript-ir-emitter-emit-expression initializer)
                        (eliscript-ir-emitter--binding-default-value binding)))
              parts)))
         bindings temporaries)
        (cl-mapc
         (lambda (binding temporary)
           (push
            (format "let %s = %s;"
                    (eliscript-ir-emitter--emit-binding-target binding)
                    temporary)
            parts)
           (let ((setup (eliscript-ir-emitter--emit-binding-setup binding)))
             (unless (string-empty-p setup) (push setup parts))))
         bindings temporaries)))
    (push (eliscript-ir-emitter--emit-tail-body body target) parts)
    (eliscript-ir-emitter--locate
     node
     (concat "{\n"
             (eliscript-emitter--indent (string-join (nreverse parts) "\n"))
             "\n}"))))

(defun eliscript-ir-emitter--emit-tail-short-circuit (nodes kind target)
  "Emit recur-aware short-circuit NODES of KIND for TARGET."
  (let (frames result)
    (while (cdr nodes)
      (let ((temporary (eliscript-emitter--fresh-name))
            (first (eliscript-ir-emitter-emit-expression (pop nodes))))
        (push (list temporary first) frames)))
    (setq result (if nodes (eliscript-ir-emitter--emit-tail-node (car nodes) target)
                   (format "return %s;" (if (eq kind 'and) "true" "null"))))
    (eliscript-emitter--assemble-tail-short-circuit frames kind result)))

(defun eliscript-ir-emitter--emit-tail-node (node target)
  "Emit NODE in a tail position controlled by TARGET."
  (let ((kind (eliscript-ir-node-kind node))
        (children (eliscript-ir-emitter--children node)))
    (pcase kind
      ('recur (eliscript-ir-emitter--emit-recur-tail node target))
      ('conditional
       (format "if (__eliscript_truthy(%s)) {\n%s\n} else {\n%s\n}"
               (eliscript-ir-emitter-emit-expression (nth 0 children))
               (eliscript-emitter--indent
                (eliscript-ir-emitter--emit-tail-node
                 (nth 1 children) target))
               (eliscript-emitter--indent
                (if (nth 2 children)
                    (eliscript-ir-emitter--emit-tail-node
                     (nth 2 children) target)
                  "return null;"))))
      ('conditional-sugar
       (let ((positive (eq (eliscript-ir-node-value node) 'when)))
         (format "if (%s__eliscript_truthy(%s)) {\n%s\n} else {\n  return null;\n}"
                 (if positive "" "!")
                 (eliscript-ir-emitter-emit-expression (car children))
                 (eliscript-emitter--indent
                  (eliscript-ir-emitter--emit-tail-body
                   (cdr children) target)))))
      ('conditional-chain
       (eliscript-ir-emitter--emit-tail-cond children target))
      ('sequence
       (eliscript-ir-emitter--emit-tail-body children target))
      ('lexical-bindings
       (eliscript-ir-emitter--emit-tail-let node target))
      ('short-circuit
       (eliscript-ir-emitter--emit-tail-short-circuit
        children (eliscript-ir-node-value node) target))
      (_
       (concat "return "
               (eliscript-ir-emitter-emit-expression node)
               ";")))))

(defvar eliscript-ir-emitter--proven-number-locals nil)

(defun eliscript-ir-emitter--proven-number-node-p (node &optional proven)
  "Return non-nil when NODE normally returns a JavaScript Number."
  (when node
    (let ((set (or proven eliscript-ir-emitter--proven-number-locals))
          (kind (eliscript-ir-node-kind node))
          (name (eliscript-ir-node-value node))
          (children (eliscript-ir-emitter--children node)))
      (cond
       ((eq kind 'literal) (numberp name))
       ((eq kind 'reference) (and set (gethash name set)))
       ((eq kind 'intrinsic)
        (cond
         ((eq name '1+) (and (= (length children) 1)
                             (eliscript-ir-emitter--proven-number-node-p (car children) set)))
         ((eq name '1-) (= (length children) 1))
         ((eq name '+)
          (and children
               (cl-every (lambda (child)
                           (eliscript-ir-emitter--proven-number-node-p child set))
                         children)))
         ((memq name '(- * / % mod & | ^ << >> >>>
                        bit-and bit-or bit-xor bit-shift-left
                        bit-shift-right unsigned-bit-shift-right))
          (cl-some (lambda (child)
                     (eliscript-ir-emitter--proven-number-node-p child set))
                   children))
         (t nil)))
       (t nil)))))

(defun eliscript-ir-emitter--contains-assignment-node-p (node)
  (when node
    (or (eq (eliscript-ir-node-kind node) 'assignment)
        (cl-some #'eliscript-ir-emitter--contains-assignment-node-p
                 (eliscript-ir-emitter--children node)))))

(defun eliscript-ir-emitter--proven-number-eligible-p (body)
  (let ((pending (copy-sequence body)) (loop nil) (valid t))
    (while (and valid pending)
      (let ((node (pop pending)))
        (when node
          (let ((kind (eliscript-ir-node-kind node)))
            (cond
             ((memq kind '(loop binding-loop))
              (setq loop t)
              (setq pending (append (eliscript-ir-emitter--children node) pending)))
             ((memq kind '(function-expression function-declaration
                           variable-declaration await-expression raw-javascript))
              (setq valid nil))
             (t (setq pending (append (eliscript-ir-emitter--children node) pending))))))))
    (and valid loop (not (eliscript-ir-emitter--contains-await-p body)))))

(defun eliscript-ir-emitter--proven-number-shadow-target (binding)
  "Return the plain identifier BINDING introduces, or nil."
  (when (and binding
             (symbolp (eliscript-ir-node-value binding))
             (not (eliscript-ir-property binding :pattern)))
    (eliscript-ir-node-value binding)))

(defun eliscript-ir-emitter--proven-number-shadow-name
    (binding parameters candidates state)
  "Block the shadowing binding BINDING, invalidating on any collision."
  (let ((name (eliscript-ir-emitter--proven-number-shadow-target binding)))
    (if (or (null name) (gethash name parameters) (gethash name candidates))
        (setcar state t)
      (puthash name t parameters))))

(defun eliscript-ir-emitter--collect-number-bindings (nodes parameters candidates state)
  (dolist (node nodes)
    (when node
      (let ((kind (eliscript-ir-node-kind node)))
        (cond
         ((eq kind 'function-expression) nil)
         ((eq kind 'lexical-bindings)
          (let* ((split (eliscript-ir-emitter--split-counted-children node :binding-count))
                 (bindings (car split)))
            (dolist (binding bindings)
              (let ((name (eliscript-ir-node-value binding)))
                (if (or (not (eq (eliscript-ir-node-kind binding) 'lexical-binding))
                        (eliscript-ir-property binding :pattern)
                        (gethash name parameters)
                        (gethash name candidates))
                    (setcar state t)
                  (puthash name binding candidates)))
              (let ((initializer (eliscript-ir-emitter--binding-initializer binding)))
                (when initializer
                  (eliscript-ir-emitter--collect-number-bindings
                   (list initializer) parameters candidates state))))
            (eliscript-ir-emitter--collect-number-bindings
             (cadr split) parameters candidates state)))
         ((eq kind 'catch-clause)
          (eliscript-ir-emitter--proven-number-shadow-name
           (car (eliscript-ir-emitter--children node)) parameters candidates state)
          (eliscript-ir-emitter--collect-number-bindings
           (cdr (eliscript-ir-emitter--children node)) parameters candidates state))
         ((eq kind 'binding-loop)
          (let* ((split (eliscript-ir-emitter--split-counted-children node :binding-count))
                 (bindings (car split)))
            (dolist (binding bindings)
              (eliscript-ir-emitter--proven-number-shadow-name
               binding parameters candidates state)
              (let ((initializer (eliscript-ir-emitter--binding-initializer binding)))
                (when initializer
                  (eliscript-ir-emitter--collect-number-bindings
                   (list initializer) parameters candidates state))))
            (eliscript-ir-emitter--collect-number-bindings
             (cadr split) parameters candidates state)))
         (t (eliscript-ir-emitter--collect-number-bindings
             (eliscript-ir-emitter--children node) parameters candidates state)))))))

(defun eliscript-ir-emitter--number-scope-valid-p (node scope candidates state)
  (when node
    (let ((kind (eliscript-ir-node-kind node)))
      (cond
       ((eq kind 'reference)
        (when (and (gethash (eliscript-ir-node-value node) candidates)
                   (not (memq (eliscript-ir-node-value node) scope)))
          (setcar state t)))
       ((memq kind '(function-expression)) nil)
       ((eq kind 'lexical-bindings)
        (let* ((split (eliscript-ir-emitter--split-counted-children node :binding-count))
               (bindings (car split))
               (inner (append (mapcar #'eliscript-ir-node-value bindings) scope)))
          (dolist (binding bindings)
            (let ((initializer (eliscript-ir-emitter--binding-initializer binding)))
              (eliscript-ir-emitter--number-scope-valid-p
               initializer scope candidates state)))
          (dolist (child (cadr split))
            (eliscript-ir-emitter--number-scope-valid-p
             child inner candidates state))))
       ((eq kind 'assignment-pair)
        (let ((children (eliscript-ir-emitter--children node)))
          (eliscript-ir-emitter--number-scope-valid-p
           (car children) scope candidates state)))
       (t (dolist (child (eliscript-ir-emitter--children node))
            (eliscript-ir-emitter--number-scope-valid-p
             child scope candidates state)))))))

(defun eliscript-ir-emitter--number-assignments-valid-p (node candidates proven)
  (if (not node) t
    (if (eq (eliscript-ir-node-kind node) 'assignment-pair)
        (let ((name (eliscript-ir-node-value node))
              (children (eliscript-ir-emitter--children node)))
          (and (or (not (gethash name candidates))
                   (eliscript-ir-emitter--proven-number-node-p (car children) proven))
               (cl-every (lambda (child)
                           (eliscript-ir-emitter--number-assignments-valid-p
                            child candidates proven))
                         children)))
      (cl-every (lambda (child)
                  (eliscript-ir-emitter--number-assignments-valid-p
                   child candidates proven))
                (eliscript-ir-emitter--children node)))))

(defun eliscript-ir-emitter--proven-number-locals-for (parameters body)
  (let ((parameter-names (make-hash-table :test #'eq)))
    (dolist (parameter parameters)
      (puthash (eliscript-ir-node-value parameter) t parameter-names))
    (when (eliscript-ir-emitter--proven-number-eligible-p body)
      (let ((candidates (make-hash-table :test #'eq))
            (state (list nil))
            ;; Empty proof sets are successful, unlike failed admission (nil).
            (proven (make-hash-table :test #'eq))
            (changed t))
        (eliscript-ir-emitter--collect-number-bindings
         body parameter-names candidates state)
        (when (not (car state))
          (dolist (node body)
            (eliscript-ir-emitter--number-scope-valid-p
             node nil candidates state)))
        (while changed
          (setq changed nil)
          (maphash (lambda (name binding)
                     (unless (gethash name proven)
                       (let ((eliscript-ir-emitter--proven-number-locals proven))
                         (when (eliscript-ir-emitter--proven-number-node-p
                                (eliscript-ir-emitter--binding-initializer binding) proven)
                           (puthash name t proven) (setq changed t)))))
                   candidates))
        (when (and (not (car state))
                   (= (hash-table-count proven) (hash-table-count candidates)))
          (let ((valid t)
                (eliscript-ir-emitter--proven-number-locals proven))
            (dolist (node body)
              (unless (eliscript-ir-emitter--number-assignments-valid-p
                       node candidates proven)
                (setq valid nil)))
            (and valid proven)))))))

(defun eliscript-ir-emitter--closed-scalar-loop-p (names body)
  "Prove the original scalar IR subset with explicit scope continuations."
  (when names
    (let* ((state (list nil))
           (valid (eliscript-emitter--run-depth-plan
                   (lambda (mode value context) (eliscript-emitter--scalar-proof-plan 'ir mode value context))
                   :every body (list names state))))
      (and valid (car state)))))

(defun eliscript-ir-emitter--emit-function-body (parameters body)
  "Emit a guarded Number version only for proved closed scalar loops."
  (let ((previous eliscript-ir-emitter--proven-number-locals))
    (setq eliscript-ir-emitter--proven-number-locals
          (eliscript-ir-emitter--proven-number-locals-for parameters body))
    (unwind-protect
        (eliscript-ir-emitter--emit-function-body-proved parameters body)
      (setq eliscript-ir-emitter--proven-number-locals previous))))

(defun eliscript-ir-emitter--emit-function-body-proved (parameters body)
  "Emit function PARAMETERS and BODY honoring the active Number local proof."
  (let ((names (mapcar #'eliscript-ir-node-value parameters)))
    (if (and (not eliscript-emitter--numeric-profile)
             (cl-every (lambda (p) (and (eq (eliscript-ir-property p :parameter-kind) 'required)
                                       (not (eliscript-ir-property p :pattern)))) parameters)
             (eliscript-ir-emitter--closed-scalar-loop-p names body))
        (let ((fast (let ((eliscript-emitter--numeric-profile t))
                      (eliscript-ir-emitter--emit-function-body-unversioned parameters body)))
              (slow (eliscript-ir-emitter--emit-function-body-unversioned parameters body)))
          (format "if (%s) {\n%s\n} else {\n%s\n}"
                  (mapconcat (lambda (name) (format "typeof %s === \"number\""
                                                    (eliscript-emitter--binding-name name))) names " && ")
                  (eliscript-emitter--indent fast) (eliscript-emitter--indent slow)))
      (eliscript-ir-emitter--emit-function-body-unversioned parameters body))))

(defun eliscript-ir-emitter--emit-function-body-unversioned (parameters body)
  "Emit function BODY with recur-aware PARAMETER rebinding when required."
  (let ((setups (eliscript-ir-emitter--emit-binding-setups parameters)))
    (if (not (eliscript-ir-emitter--contains-recur-target-p body 'function))
        (string-join
         (delq nil
               (list (and (not (string-empty-p setups)) setups)
                     (eliscript-ir-emitter--emit-returning-body body)))
         "\n")
      (let* ((label (eliscript-emitter--fresh-name))
             (target (list :kind 'function :bindings parameters :label label))
             (loop-body
              (string-join
               (delq nil
                     (list (and (not (string-empty-p setups)) setups)
                           (eliscript-ir-emitter--emit-tail-body body target)))
               "\n")))
        (format "%s: while (true) {\n%s\n}"
                label (eliscript-emitter--indent loop-body))))))

(defun eliscript-ir-emitter--emit-if (nodes)
  "Emit conditional child NODES."
  (format "(%s ? %s : %s)"
          (eliscript-ir-emitter--emit-test (nth 0 nodes))
          (eliscript-ir-emitter-emit-expression (nth 1 nodes))
          (if (nth 2 nodes)
              (eliscript-ir-emitter-emit-expression (nth 2 nodes))
            "null")))

(defun eliscript-ir-emitter--emit-conditional-sugar (node)
  "Emit when or unless NODE with one condition conversion."
  (let* ((children (eliscript-ir-emitter--children node))
         (test (eliscript-ir-emitter--emit-test (car children)))
         (body (eliscript-ir-emitter--emit-do (cdr children))))
    (format "(%s ? %s : null)"
            (if (eq (eliscript-ir-node-value node) 'when) test
              (format "(!%s)" test)) body)))

(defun eliscript-ir-emitter--emit-cond (clauses)
  "Emit nested conditional expressions for IR CLAUSES."
  (let ((result "null") frames)
    (while clauses
      (let* ((clause (pop clauses))
             (children (eliscript-ir-emitter--children clause))
             (test (car children)) (body (cdr children)))
        (if (and (eq (eliscript-ir-node-kind test) 'literal)
                 (eq (eliscript-ir-node-value test) t))
            (setq result (eliscript-ir-emitter--locate
                          clause (eliscript-ir-emitter--emit-do body))
                  clauses nil)
          (let ((condition (eliscript-ir-emitter--emit-test test))
                (consequent (eliscript-ir-emitter--emit-do body)))
            (push (list clause condition consequent) frames)))))
    (dolist (frame frames)
      (setq result (eliscript-ir-emitter--locate
                    (nth 0 frame) (format "(%s ? %s : %s)" (nth 1 frame) (nth 2 frame) result))))
    result))

(defun eliscript-ir-emitter--emit-throw (node)
  "Emit throw expression NODE."
  (let ((temporary (eliscript-emitter--fresh-name)))
    (format "((%s) => { throw %s; })(%s)"
            temporary temporary
            (eliscript-ir-emitter-emit-expression
             (car (eliscript-ir-emitter--children node))))))

(defun eliscript-ir-emitter--emit-catch-context (node returning)
  "Emit catch clause NODE for RETURNING or statement context."
  (let* ((children (eliscript-ir-emitter--children node))
         (binding (car children))
         (body (cdr children)))
    (eliscript-ir-emitter--locate
     node
     (concat
      " catch ("
      (eliscript-ir-emitter--emit-binding-target binding)
      ") {\n"
      (eliscript-emitter--indent
       (string-join
        (delq nil
              (list
               (let ((setup
                      (eliscript-ir-emitter--emit-binding-setup binding)))
                 (and (not (string-empty-p setup)) setup))
               (if returning
                   (eliscript-ir-emitter--emit-returning-body body)
                 (eliscript-ir-emitter--emit-statement-body body))))
        "\n"))
      "\n}"))))

(defun eliscript-ir-emitter--emit-catch (node)
  "Emit catch clause NODE."
  (eliscript-ir-emitter--emit-catch-context node t))

(defun eliscript-ir-emitter--emit-finally (node)
  "Emit finally clause NODE."
  (eliscript-ir-emitter--locate
   node
   (concat
    " finally {\n"
    (eliscript-emitter--indent
     (eliscript-ir-emitter--emit-statement-body
      (eliscript-ir-emitter--children node)))
    "\n}")))

(defun eliscript-ir-emitter--emit-try-block (node returning)
  "Emit try block body for NODE in RETURNING or statement context."
  (pcase-let* ((`(,body ,clauses)
                (eliscript-ir-emitter--split-counted-children
                 node :body-count))
               (catch-clause
                (cl-find-if
                 (lambda (clause)
                   (eq (eliscript-ir-node-kind clause) 'catch-clause))
                 clauses))
               (finally-clause
                (cl-find-if
                 (lambda (clause)
                   (eq (eliscript-ir-node-kind clause) 'finally-clause))
                 clauses)))
    (concat
     "try {\n"
     (eliscript-emitter--indent
      (if returning
          (eliscript-ir-emitter--emit-returning-body body)
        (eliscript-ir-emitter--emit-statement-body body)))
     "\n}"
     (if catch-clause
         (eliscript-ir-emitter--emit-catch-context catch-clause returning)
       "")
     (if finally-clause
         (eliscript-ir-emitter--emit-finally finally-clause)
       ""))))

(defun eliscript-ir-emitter--emit-try (node)
  "Emit value-producing try expression NODE."
  (eliscript-ir-emitter--emit-iife
   "" (eliscript-emitter--indent (eliscript-ir-emitter--emit-try-block node t)) ""
   (eliscript-ir-emitter--contains-await-p node)))

(defun eliscript-ir-emitter--emit-let (node)
  "Emit lexical binding NODE."
  (pcase-let* ((`(,bindings ,body)
                (eliscript-ir-emitter--split-counted-children
                 node :binding-count))
               (sequential (eliscript-ir-property node :sequential)))
    (cond
     ((not sequential)
      (eliscript-ir-emitter--emit-let-parts bindings body nil))
     ((null bindings) (eliscript-ir-emitter--emit-do body))
     (t
      (eliscript-ir-emitter--emit-let-parts
       (list (car bindings))
       (list (cons (cdr bindings) body))
       t)))))

(defun eliscript-ir-emitter--emit-let-parts (bindings body sequential-tail)
  "Emit BINDINGS and BODY, nesting SEQUENTIAL-TAIL when requested."
  (let ((names
         (mapcar (lambda (binding)
                   (eliscript-ir-emitter--emit-binding-target binding))
                 bindings))
        (values
         (mapcar (lambda (binding)
                   (let ((initializer
                          (eliscript-ir-emitter--binding-initializer binding)))
                     (if initializer
                         (eliscript-ir-emitter-emit-expression initializer)
                       (eliscript-ir-emitter--binding-default-value binding))))
                 bindings))
        (setups (eliscript-ir-emitter--emit-binding-setups bindings)))
    (eliscript-ir-emitter--emit-iife
     (string-join names ", ")
     (eliscript-emitter--indent
      (string-join
       (delq nil
             (list
              (and (not (string-empty-p setups)) setups)
              (if sequential-tail
                  (let* ((tail (car body))
                         (remaining-bindings (car tail))
                         (remaining-body (cdr tail)))
                    (concat
                     "return "
                     (if remaining-bindings
                         (eliscript-ir-emitter--emit-let-parts
                          (list (car remaining-bindings))
                          (list (cons (cdr remaining-bindings) remaining-body))
                          t)
                       (eliscript-ir-emitter--emit-do remaining-body))
                     ";"))
                (eliscript-ir-emitter--emit-returning-body body))))
       "\n"))
     (string-join values ", ")
     (eliscript-ir-emitter--contains-await-p body))))

(defun eliscript-ir-emitter--emit-assignment (node)
  "Emit assignment NODE."
  (let* ((operator (eliscript-ir-node-value node))
         (pairs (eliscript-ir-emitter--children node))
         (assignments
          (mapcar
           (lambda (pair)
             (eliscript-ir-emitter--locate
              pair
              (let ((record (and eliscript-ir-emitter--tdz-state
                              (gethash pair (plist-get eliscript-ir-emitter--tdz-state :writes))))
                    (value (eliscript-ir-emitter-emit-expression
                            (car (eliscript-ir-emitter--children pair)))))
                (if record
                    (eliscript-emitter--tdz-write-text record (eliscript-ir-node-value pair) value)
                  (format "(%s = %s)" (eliscript-ir-emitter--emit-binding-name pair) value)))))
           pairs)))
    (if (eq operator 'set!)
        (car assignments)
      (format "(%s)" (string-join assignments ", ")))))

(defun eliscript-ir-emitter--emit-loop (node)
  "Emit value-producing loop NODE."
  (let* ((children (eliscript-ir-emitter--children node))
         (test (car children))
         (body (cdr children)))
    (eliscript-ir-emitter--emit-iife
     ""
     (eliscript-emitter--indent
      (concat
       (format "while (%s) {\n"
               (eliscript-ir-emitter--emit-test test))
       (eliscript-emitter--indent
        (eliscript-ir-emitter--emit-statement-body body))
       "\n}\nreturn null;"))
     ""
     (eliscript-ir-emitter--contains-await-p children))))

(defun eliscript-ir-emitter--emit-binding-loop (node)
  "Emit recur-capable lexical binding loop NODE."
  (pcase-let* ((`(,bindings ,body)
                (eliscript-ir-emitter--split-counted-children
                 node :binding-count))
               (label (eliscript-emitter--fresh-name))
               (target (list :kind 'loop :bindings bindings :label label))
               (parameters
                (mapconcat
                 #'eliscript-ir-emitter--emit-binding-target bindings ", "))
               (initializers
                (mapconcat
                 (lambda (binding)
                   (eliscript-ir-emitter-emit-expression
                    (eliscript-ir-emitter--binding-initializer binding)))
                 bindings ", "))
               (setups (eliscript-ir-emitter--emit-binding-setups bindings)))
    (eliscript-ir-emitter--emit-iife
     parameters
     (eliscript-emitter--indent
      (format "%s: while (true) {\n%s\n}"
              label
              (eliscript-emitter--indent
               (string-join
                (delq nil
                      (list (and (not (string-empty-p setups)) setups)
                            (eliscript-ir-emitter--emit-tail-body body target)))
                "\n"))))
     initializers
     (eliscript-ir-emitter--contains-await-p body))))

(defun eliscript-ir-emitter--emit-short-circuit (nodes kind)
  "Emit Lisp-style short-circuit NODES for KIND."
  (let (frames result done)
    (while (not done)
      (cond
       ((null nodes) (setq result (if (eq kind 'and) "true" "null") done t))
       ((null (cdr nodes))
        (setq result (eliscript-ir-emitter-emit-expression (car nodes)) done t))
       ((and (cl-every #'eliscript-ir-emitter--boolean-p nodes)
             (not (eliscript-ir-emitter--contains-await-p nodes)))
        (setq result (format "(%s)" (mapconcat #'eliscript-ir-emitter-emit-expression nodes
                                               (if (eq kind 'and) " && " " || ")))
              done t))
       (t
        (let ((temporary (eliscript-emitter--fresh-name))
              (first (eliscript-ir-emitter-emit-expression (car nodes))))
          (setq nodes (cdr nodes))
          (push (list temporary first nodes) frames)))))
    (dolist (frame frames)
      (let ((temporary (car frame)))
        (setq result
              (format (if (eliscript-ir-emitter--contains-await-p (nth 2 frame))
                          "(await (async (%s) => (__eliscript_truthy(%s) ? %s : %s))(%s))"
                        "((%s) => (__eliscript_truthy(%s) ? %s : %s))(%s)")
                      temporary temporary
                      (if (eq kind 'and) result temporary)
                      (if (eq kind 'and) temporary result)
                      (cadr frame)))))
    result))

(defun eliscript-ir-emitter--emit-infix (name nodes operator &optional minimum)
  "Emit NODES joined by OPERATOR for intrinsic NAME."
  (eliscript-emitter--require-arity name nodes (or minimum 2))
  ;; Emit every operand under the ambient profile first: only this level may
  ;; drop its own conversions, never an operand that is not itself proved.
  (let ((expressions (mapcar #'eliscript-ir-emitter-emit-expression nodes)))
    (if (and (not eliscript-emitter--numeric-profile)
             (eliscript-emitter--numeric-tag operator)
             (cdr nodes)
             eliscript-ir-emitter--proven-number-locals
             (cl-every #'eliscript-ir-emitter--proven-number-node-p nodes))
        (format "(%s)" (string-join expressions (format " %s " operator)))
      (eliscript-emitter--numeric-fold operator expressions))))

(defun eliscript-ir-emitter--emit-binary-infix (node operator)
  "Emit exact binary intrinsic NODE using JavaScript OPERATOR."
  (eliscript-ir-emitter--require-arity node 2 2)
  (let* ((nodes (eliscript-ir-emitter--children node))
         (left (eliscript-ir-emitter-emit-expression (nth 0 nodes)))
         (right (eliscript-ir-emitter-emit-expression (nth 1 nodes))))
    (if (and (not eliscript-emitter--numeric-profile)
             eliscript-ir-emitter--proven-number-locals
             (eliscript-ir-emitter--proven-number-node-p (nth 0 nodes))
             (eliscript-ir-emitter--proven-number-node-p (nth 1 nodes)))
        (format "(%s %s %s)" left operator right)
      (eliscript-emitter--numeric-binary operator left right))))

(defun eliscript-ir-emitter--emit-comparison (name nodes operator)
  "Emit one-evaluation n-ary comparison NAME over NODES using OPERATOR."
  (eliscript-emitter--require-arity name nodes 2)
  (if (= (length nodes) 2)
      (let ((left (eliscript-ir-emitter-emit-expression (nth 0 nodes)))
            (right (eliscript-ir-emitter-emit-expression (nth 1 nodes))))
        (if (and (not eliscript-emitter--numeric-profile)
                 (eliscript-emitter--relational-p operator)
                 eliscript-ir-emitter--proven-number-locals
                 (eliscript-ir-emitter--proven-number-node-p (nth 0 nodes))
                 (eliscript-ir-emitter--proven-number-node-p (nth 1 nodes))
                 (not (eliscript-ir-emitter--contains-assignment-node-p (nth 1 nodes))))
            (format "(%s %s %s)" left operator right)
          (eliscript-emitter--numeric-binary operator left right)))
    (let ((parameters
           (mapcar (lambda (_node) (eliscript-emitter--fresh-name)) nodes))
          comparisons)
      (cl-loop for left on parameters
               while (cdr left)
               do (push (if (eliscript-emitter--relational-p operator)
                            (eliscript-emitter--numeric-binary operator (car left) (cadr left))
                          (format "%s %s %s" (car left) operator (cadr left)))
                        comparisons))
      (format "((%s) => (%s))(%s)"
              (string-join parameters ", ")
              (string-join (nreverse comparisons) " && ")
              (eliscript-ir-emitter--emit-arguments nodes)))))

(defun eliscript-ir-emitter--emit-distinct (name nodes)
  "Emit a one-evaluation pairwise distinct comparison for NAME and NODES."
  (eliscript-emitter--require-arity name nodes 2)
  (if (= (length nodes) 2)
      (format "(%s !== %s)"
              (eliscript-ir-emitter-emit-expression (nth 0 nodes))
              (eliscript-ir-emitter-emit-expression (nth 1 nodes)))
    (let ((parameters
           (mapcar (lambda (_node) (eliscript-emitter--fresh-name)) nodes))
          comparisons)
      (cl-loop for left-index from 0 below (length parameters)
               do (cl-loop for right-index from (1+ left-index)
                           below (length parameters)
                           do (push
                               (format "%s !== %s"
                                       (nth left-index parameters)
                                       (nth right-index parameters))
                               comparisons)))
      (format "((%s) => (%s))(%s)"
              (string-join parameters ", ")
              (string-join (nreverse comparisons) " && ")
              (eliscript-ir-emitter--emit-arguments nodes)))))

(defun eliscript-ir-emitter--emit-intrinsic (node)
  "Emit intrinsic operation NODE."
  (let ((name (eliscript-ir-node-value node))
        (nodes (eliscript-ir-emitter--children node)))
    (pcase name
      ('not
       (eliscript-ir-emitter--require-arity node 1 1)
       (format "(!%s)"
               (eliscript-ir-emitter--emit-test (car nodes))))
      ('+ (if nodes
              (format "(%s)"
                      (mapconcat #'eliscript-ir-emitter-emit-expression
                                 nodes " + "))
            "0"))
      ('* (if nodes
              (eliscript-ir-emitter--emit-infix "*" nodes "*" 1)
            "1"))
      ('-
       (eliscript-ir-emitter--require-arity node 1)
       (if (null (cdr nodes))
           (format (if eliscript-emitter--numeric-profile "(-%s)" "__eliscript_numeric_neg(%s)")
                   (eliscript-ir-emitter-emit-expression (car nodes)))
         (eliscript-ir-emitter--emit-infix "-" nodes "-")))
      ('/
       (eliscript-ir-emitter--require-arity node 1)
       (if (null (cdr nodes))
           (eliscript-emitter--numeric-binary "/" "1" (eliscript-ir-emitter-emit-expression (car nodes)))
         (eliscript-ir-emitter--emit-infix "/" nodes "/")))
      ((or '% 'mod)
       (eliscript-ir-emitter--emit-infix (symbol-name name) nodes "%"))
      ('int32
       (eliscript-ir-emitter--require-arity node 1 1)
       (format "__eliscript_numeric_int32(%s)"
               (eliscript-ir-emitter-emit-expression (car nodes))))
      ('uint32
       (eliscript-ir-emitter--require-arity node 1 1)
       (format "__eliscript_numeric_uint32(%s)"
               (eliscript-ir-emitter-emit-expression (car nodes))))
      ('imul32
       (eliscript-ir-emitter--require-arity node 2 2)
       (format "__eliscript_numeric_imul(%s, %s)"
               (eliscript-ir-emitter-emit-expression (nth 0 nodes))
               (eliscript-ir-emitter-emit-expression (nth 1 nodes))))
      ('bit-and (eliscript-ir-emitter--emit-binary-infix node "&"))
      ('bit-or (eliscript-ir-emitter--emit-binary-infix node "|"))
      ('bit-xor (eliscript-ir-emitter--emit-binary-infix node "^"))
      ('bit-not
       (eliscript-ir-emitter--require-arity node 1 1)
       (format "__eliscript_numeric_not(%s)"
               (eliscript-ir-emitter-emit-expression (car nodes))))
      ('bit-shift-left
       (eliscript-ir-emitter--emit-binary-infix node "<<"))
      ('bit-shift-right
       (eliscript-ir-emitter--emit-binary-infix node ">>"))
      ('unsigned-bit-shift-right
       (eliscript-ir-emitter--emit-binary-infix node ">>>"))
      ('value-type
       (eliscript-ir-emitter--require-arity node 1 1)
       (format "__eliscript_value_type(%s)"
               (eliscript-ir-emitter-emit-expression (car nodes))))
      ('host-identity-token
       (eliscript-ir-emitter--require-arity node 1 1)
       (format "__eliscript_host_identity_token(%s)"
               (eliscript-ir-emitter-emit-expression (car nodes))))
      ('module-file
       (eliscript-ir-emitter--require-arity node 0 0)
       "((u) => { if (!u.startsWith(\"file://\")) return u; let p = decodeURIComponent(new URL(u).pathname); const w = /^\\/[A-Za-z]:\\//.test(p); if (w) p = p.slice(1).replace(/\\//g, \"\\\\\"); const e = typeof globalThis === \"object\" && globalThis.process && globalThis.process.env; if (e && e.ELISCRIPT_RUN_OUT_DIR && e.ELISCRIPT_PROJECT_ROOT) { const s = w ? \"\\\\\" : \"/\"; const o = e.ELISCRIPT_RUN_OUT_DIR.replace(/[\\\\/]+$/, \"\"); const r = e.ELISCRIPT_PROJECT_ROOT.replace(/[\\\\/]+$/, \"\"); if (p.startsWith(o + s) && p.endsWith(\".mjs\")) return r + p.slice(o.length, -4) + \".eli\"; } return p; })(import.meta.url)")
      ('module-dir
       (eliscript-ir-emitter--require-arity node 0 0)
       "((u) => { if (!u.startsWith(\"file://\")) { const i = u.lastIndexOf(\"/\"); return i >= 0 ? u.slice(0, i) : u; } let p = decodeURIComponent(new URL(u).pathname); const w = /^\\/[A-Za-z]:\\//.test(p); if (w) p = p.slice(1).replace(/\\//g, \"\\\\\"); const s = w ? \"\\\\\" : \"/\"; const e = typeof globalThis === \"object\" && globalThis.process && globalThis.process.env; if (e && e.ELISCRIPT_RUN_OUT_DIR && e.ELISCRIPT_PROJECT_ROOT) { const o = e.ELISCRIPT_RUN_OUT_DIR.replace(/[\\\\/]+$/, \"\"); const r = e.ELISCRIPT_PROJECT_ROOT.replace(/[\\\\/]+$/, \"\"); if (p.startsWith(o + s) && p.endsWith(\".mjs\")) p = r + p.slice(o.length, -4) + \".eli\"; } const i = p.lastIndexOf(s); return w ? (i > 2 ? p.slice(0, i) : p.slice(0, 3)) : (i > 0 ? p.slice(0, i) : \"/\"); })(import.meta.url)")
      ('string-code-unit-at
       (eliscript-ir-emitter--require-arity node 2 2)
       (format "(%s).charCodeAt(%s)"
               (eliscript-ir-emitter-emit-expression (nth 0 nodes))
               (eliscript-ir-emitter-emit-expression (nth 1 nodes))))
      ('string-from-code-unit
       (eliscript-ir-emitter--require-arity node 1 1)
       (format "String.fromCharCode(%s)"
               (eliscript-ir-emitter-emit-expression (car nodes))))
      ('string-to-number
       (eliscript-ir-emitter--require-arity node 1 1)
       (format "__eliscript_to_number(%s)"
               (eliscript-ir-emitter-emit-expression (car nodes))))
      ('string-to-bigint
       (eliscript-ir-emitter--require-arity node 1 1)
       (format
        "__eliscript_string_to_bigint(%s)"
        (eliscript-ir-emitter-emit-expression (car nodes))))
      ('number-float64-words
       (eliscript-ir-emitter--require-arity node 1 1)
       (format
        "__eliscript_number_float64_words(%s)"
        (eliscript-ir-emitter-emit-expression (car nodes))))
      ('= (eliscript-ir-emitter--emit-comparison "=" nodes "==="))
      ((or '/= 'not=)
       (eliscript-ir-emitter--emit-distinct (symbol-name name) nodes))
      ('< (eliscript-ir-emitter--emit-comparison "<" nodes "<"))
      ('<= (eliscript-ir-emitter--emit-comparison "<=" nodes "<="))
      ('> (eliscript-ir-emitter--emit-comparison ">" nodes ">"))
      ('>= (eliscript-ir-emitter--emit-comparison ">=" nodes ">="))
      ('1+
       (eliscript-ir-emitter--require-arity node 1 1)
       (format "(%s + 1)"
               (eliscript-ir-emitter-emit-expression (car nodes))))
      ('1-
       (eliscript-ir-emitter--require-arity node 1 1)
       (eliscript-emitter--numeric-binary "-" (eliscript-ir-emitter-emit-expression (car nodes)) "1"))
      ('eq
       (eliscript-ir-emitter--require-arity node 2 2)
       (format "(%s === %s)"
               (eliscript-ir-emitter-emit-expression (nth 0 nodes))
               (eliscript-ir-emitter-emit-expression (nth 1 nodes))))
      ('equal
       (eliscript-ir-emitter--require-arity node 2 2)
       (format "__eliscript_equal(%s, %s)"
               (eliscript-ir-emitter-emit-expression (nth 0 nodes))
               (eliscript-ir-emitter-emit-expression (nth 1 nodes))))
      ('nil?
       (eliscript-ir-emitter--require-arity node 1 1)
       (format "(%s === null)"
               (eliscript-ir-emitter-emit-expression (car nodes))))
      ('undefined?
       (eliscript-ir-emitter--require-arity node 1 1)
       (format "(%s === undefined)"
               (eliscript-ir-emitter-emit-expression (car nodes))))
      ((or 'null 'nullish?)
       (eliscript-ir-emitter--require-arity node 1 1)
       (format "(%s == null)"
               (eliscript-ir-emitter-emit-expression (car nodes))))
      ('js-array
       (format "[%s]" (eliscript-ir-emitter--emit-arguments nodes)))
      ('car
       (eliscript-ir-emitter--require-arity node 1 1)
       (format "__eliscript_first(%s)"
               (eliscript-ir-emitter-emit-expression (car nodes))))
      ('cdr
       (eliscript-ir-emitter--require-arity node 1 1)
       (format "__eliscript_rest(%s)"
               (eliscript-ir-emitter-emit-expression (car nodes))))
      ('cons
       (eliscript-ir-emitter--require-arity node 2 2)
       (format "__eliscript_cons(%s, %s)"
               (eliscript-ir-emitter-emit-expression (nth 0 nodes))
               (eliscript-ir-emitter-emit-expression (nth 1 nodes))))
      ('__eliscript_array_build
       (eliscript-ir-emitter--require-arity node 2 2)
       (format "__eliscript_array_build(%s, %s)"
               (eliscript-ir-emitter-emit-expression (nth 0 nodes))
               (eliscript-ir-emitter-emit-expression (nth 1 nodes))))
      ('__eliscript_array_copy_assoc
       (eliscript-ir-emitter--require-arity node 4 4)
       (format "__eliscript_array_copy_assoc(%s, %s, %s, %s)"
               (eliscript-ir-emitter-emit-expression (nth 0 nodes))
               (eliscript-ir-emitter-emit-expression (nth 1 nodes))
               (eliscript-ir-emitter-emit-expression (nth 2 nodes))
               (eliscript-ir-emitter-emit-expression (nth 3 nodes))))
      ('js-cons
       (eliscript-ir-emitter--require-arity node 2 2)
       (format "[%s, ...((%s) ?? [])]"
               (eliscript-ir-emitter-emit-expression (nth 0 nodes))
               (eliscript-ir-emitter-emit-expression (nth 1 nodes))))
      ('nth
       (eliscript-ir-emitter--require-arity node 2 2)
       (format "__eliscript_nth(%s, %s, null)"
               (eliscript-ir-emitter-emit-expression (nth 1 nodes))
               (eliscript-ir-emitter-emit-expression (nth 0 nodes))))
      ('js-nth
       (eliscript-ir-emitter--require-arity node 2 2)
       (format "((((%s) ?? [])[%s]) ?? null)"
               (eliscript-ir-emitter-emit-expression (nth 1 nodes))
               (eliscript-ir-emitter-emit-expression (nth 0 nodes))))
      ('aref
       (eliscript-ir-emitter--require-arity node 2 2)
       (format "(%s)[%s]"
               (eliscript-ir-emitter-emit-expression (nth 0 nodes))
               (eliscript-ir-emitter--emit-property-key (nth 1 nodes))))
      ('length
       (eliscript-ir-emitter--require-arity node 1 1)
       (format "__eliscript_count(%s)"
               (eliscript-ir-emitter-emit-expression (car nodes))))
      ('js-length
       (eliscript-ir-emitter--require-arity node 1 1)
       (format "((%s) ?? []).length"
               (eliscript-ir-emitter-emit-expression (car nodes))))
      ('__eliscript_arity_error
       (eliscript-ir-emitter--require-arity node 2 2)
       (format
        "__eliscript_arity_error(%s, %s)"
        (eliscript-ir-emitter-emit-expression (nth 0 nodes))
        (eliscript-ir-emitter-emit-expression (nth 1 nodes))))
      ('object-keys
       (eliscript-ir-emitter--require-arity node 1 1)
       (format "Object.keys((%s) ?? {})"
               (eliscript-ir-emitter-emit-expression (car nodes))))
      ('object-has?
       (eliscript-ir-emitter--require-arity node 2 2)
       (format "Object.prototype.hasOwnProperty.call((%s) ?? {}, %s)"
               (eliscript-ir-emitter-emit-expression (nth 0 nodes))
               (eliscript-ir-emitter--emit-property-key (nth 1 nodes))))
      ('object-assoc
       (eliscript-ir-emitter--require-arity node 3 3)
       (format "({...((%s) ?? {}), [%s]: %s})"
               (eliscript-ir-emitter-emit-expression (nth 0 nodes))
               (eliscript-ir-emitter--emit-property-key (nth 1 nodes))
               (eliscript-ir-emitter-emit-expression (nth 2 nodes))))
      (_ (eliscript-emitter--fail "unknown IR intrinsic: %S" name)))))

(defun eliscript-ir-emitter--emit-object-key (key)
  "Emit literal object property KEY."
  (cond
   ((keywordp key)
    (eliscript-emitter--json-string (substring (symbol-name key) 1)))
   ((stringp key) (eliscript-emitter--json-string key))
   ((symbolp key) (eliscript-emitter--json-string (symbol-name key)))
   (t (eliscript-emitter--fail "invalid literal object key: %S" key))))

(defun eliscript-ir-emitter--emit-object-properties (properties)
  "Emit object literal PROPERTIES without surrounding braces."
  (mapconcat
    (lambda (property)
      (let ((children (eliscript-ir-emitter--children property)))
        (eliscript-ir-emitter--locate
         property
         (if (eliscript-ir-property property :computed)
             (format "[%s]: %s"
                     (eliscript-ir-emitter-emit-expression (nth 0 children))
                     (eliscript-ir-emitter-emit-expression (nth 1 children)))
           (format "%s: %s"
                   (eliscript-ir-emitter--emit-object-key
                    (eliscript-ir-node-value property))
                   (eliscript-ir-emitter-emit-expression (car children)))))))
    properties
    ", "))

(defun eliscript-ir-emitter--emit-object (node)
  "Emit object literal NODE."
  (format
   "({%s})"
   (eliscript-ir-emitter--emit-object-properties
    (eliscript-ir-emitter--children node))))

(defun eliscript-ir-emitter--emit-property-key (node)
  "Emit property-key NODE for bracket-style access."
  (eliscript-ir-emitter--locate
   node
   (if (eq (eliscript-ir-node-kind node) 'literal)
       (let ((value (eliscript-ir-node-value node)))
         (cond
          ((keywordp value)
           (eliscript-emitter--json-string (substring (symbol-name value) 1)))
          ((stringp value) (eliscript-emitter--json-string value))
          (t (eliscript-ir-emitter-emit-expression node))))
     (eliscript-ir-emitter-emit-expression node))))

(defun eliscript-ir-emitter--emit-literal (value)
  "Emit scalar literal VALUE."
  (cond
   ((null value) "null")
   ((eq value t) "true")
   ((numberp value) (eliscript-emitter--number-text value))
   ((stringp value) (eliscript-emitter--json-string value))
   ((keywordp value)
    (format "__eliscript_keyword(%s)"
            (eliscript-emitter--json-string
             (substring (symbol-name value) 1))))
   ((eq value 'false) "false")
   ((eq value 'undefined) "undefined")
   (t (eliscript-emitter--fail "unsupported IR literal: %S" value))))

(defun eliscript-ir-emitter--primitive-operand-p (node)
  "Match the source-form operand proof with an explicit traversal stack."
  (let ((pending (list node)) (safe t))
    (while (and pending safe)
      (let* ((item (pop pending)) (kind (eliscript-ir-node-kind item)))
        (cond ((memq kind '(literal reference)) nil)
              ((or (eq kind 'property-read)
                   (and (eq kind 'intrinsic)
                        (memq (eliscript-ir-node-value item) '(aref js-length))))
               (dolist (child (eliscript-ir-emitter--children item)) (push child pending)))
              ((eq kind 'invoke)
               (let* ((nodes (eliscript-ir-emitter--children item))
                      (callee (car nodes))
                      (children (and callee (eliscript-ir-emitter--children callee))))
                 (if (and (= (length nodes) 3)
                          (eq (eliscript-ir-node-kind callee) 'raw-javascript)
                          (= (length children) 1)
                          (eq (eliscript-ir-node-kind (car children)) 'literal)
                          (eliscript-emitter--raw-binary-operator
                           (eliscript-ir-node-value (car children))))
                     (progn (push (nth 1 nodes) pending)
                            (push (nth 2 nodes) pending))
                   (setq safe nil))))
              (t (setq safe nil)))))
    safe))

(defun eliscript-ir-emitter--primitive-invocation-operator (nodes &optional unguarded)
  "Prove a closed primitive invocation with the same source-form whitelist."
  (let* ((callee (car nodes))
         (children (and callee (eliscript-ir-emitter--children callee)))
         (operator
          (and (= (length nodes) 3)
               (eq (eliscript-ir-node-kind callee) 'raw-javascript)
               (= (length children) 1)
               (eq (eliscript-ir-node-kind (car children)) 'literal)
               (eliscript-emitter--raw-binary-operator
                (eliscript-ir-node-value (car children))))))
    (and operator (cl-every #'eliscript-ir-emitter--primitive-operand-p (cdr nodes))
         (or (not unguarded) (not eliscript-ir-emitter--tdz-state)
             (not (eliscript-ir-emitter--some-node (cdr nodes)
                    (lambda (node) (gethash node (plist-get eliscript-ir-emitter--tdz-state :reads))) nil)))
         operator)))

(defun eliscript-ir-emitter--primitive-boolean-expression-p (node)
  "Prove only primitive-containing boolean values, with no host recursion."
  (let ((pending (list node)) (safe t) seen)
    (while (and pending safe)
      (let* ((item (pop pending)) (kind (eliscript-ir-node-kind item))
             (nodes (eliscript-ir-emitter--children item)))
        (cond
         ((eq kind 'invoke)
          (if (member (eliscript-ir-emitter--primitive-invocation-operator nodes)
                      eliscript-emitter--primitive-comparisons)
              (setq seen t) (setq safe nil)))
         ((eq kind 'conditional)
          (if (= (length nodes) 3)
              (setq pending (cons (nth 1 nodes) (cons (nth 2 nodes) pending)))
            (setq safe nil)))
         ((eq kind 'short-circuit)
          (if nodes (dolist (child nodes) (push child pending)) (setq safe nil)))
         ((not (eliscript-ir-emitter--boolean-p item)) (setq safe nil)))))
    (and safe seen)))

(defun eliscript-ir-emitter--method-callback-safe-p (body)
  "Match the source-form refusal of implicit host context."
  (not (eliscript-ir-emitter--some-node body
    (lambda (node)
      (or (and (memq (eliscript-ir-node-kind node) '(reference assignment-pair))
               (equal (car (split-string (eliscript-emitter--reference-name (eliscript-ir-node-value node)) "\\.")) "arguments"))
          (memq (eliscript-ir-node-kind node)
                '(function-declaration variable-declaration import-declaration export-declaration))
          (and (eq (eliscript-ir-node-kind node) 'raw-javascript)
               (let ((children (eliscript-ir-emitter--children node)))
                 (not (and (= (length children) 1)
                           (eq (eliscript-ir-node-kind (car children)) 'literal)
                           (eliscript-emitter--raw-binary-operator (eliscript-ir-node-value (car children))))))))) nil)))

(defun eliscript-ir-emitter--emit-method-wrapper (nodes)
  "Reduce a closed method wrapper while preserving its Eli body and bindings."
  (when (= (length nodes) 2)
    (let* ((callee (car nodes)) (callback (cadr nodes))
           (children (eliscript-ir-emitter--children callee))
           (spec (and (eq (eliscript-ir-node-kind callee) 'raw-javascript)
                      (= (length children) 1) (eq (eliscript-ir-node-kind (car children)) 'literal)
                      (eliscript-emitter--raw-method-wrapper (eliscript-ir-node-value (car children))))))
      (when (and spec (eq (eliscript-ir-node-kind callback) 'function-expression)
                 (not (eliscript-ir-property callback :async)))
        (pcase-let ((`(,parameters ,body) (eliscript-ir-emitter--split-counted-children callback :parameter-count)))
          (when (and (= (length parameters) (+ (length (plist-get spec :defaults))
                                                (if (plist-get spec :receiver) 1 0)))
                     (cl-every (lambda (parameter)
                                 (and (eq (eliscript-ir-property parameter :parameter-kind) 'required)
                                      (not (eliscript-ir-property parameter :pattern)))) parameters)
                     (eliscript-ir-emitter--method-callback-safe-p body))
            (let ((names (mapcar (lambda (p) (eliscript-emitter--binding-name (eliscript-ir-node-value p))) parameters)))
              (when (= (length names) (length (delete-dups (copy-sequence names))))
                (eliscript-emitter--method-wrapper-shell spec names
                  (eliscript-ir-emitter--emit-function-body parameters body)
                  (lambda (method) (eliscript-ir-emitter--locate callback method)))))))))))

(defun eliscript-ir-emitter--emit-primitive-invocation (nodes)
  "Emit a proven primitive without allocating an intermediate function."
  (let ((operator (eliscript-ir-emitter--primitive-invocation-operator nodes)))
    (when operator
      (format "((%s) %s (%s))"
              (eliscript-ir-emitter-emit-expression (nth 1 nodes)) operator
              (eliscript-ir-emitter-emit-expression (nth 2 nodes))))))

(defun eliscript-ir-emitter-emit-expression (node)
  "Emit expression NODE with explicit continuations for conditional branches."
  (if (and (eliscript-ir-node-p node) (eq (eliscript-ir-node-kind node) 'conditional))
      (eliscript-emitter--run-depth-plan #'eliscript-ir-emitter--depth-plan :expression node nil)
    (eliscript-ir-emitter--emit-expression-recursive node)))

(defun eliscript-ir-emitter--emit-expression-recursive (node)
  "Emit expression IR NODE as ECMAScript."
  (unless (eliscript-ir-node-p node)
    (eliscript-emitter--fail "expected an IR expression node: %S" node))
  (let ((kind (eliscript-ir-node-kind node))
        (children (eliscript-ir-emitter--children node)))
    (eliscript-ir-emitter--locate
     node
     (pcase kind
      ('literal (eliscript-ir-emitter--emit-literal
                 (eliscript-ir-node-value node)))
      ('reference
       (eliscript-emitter--tdz-read-text
        (and eliscript-ir-emitter--tdz-state (gethash node (plist-get eliscript-ir-emitter--tdz-state :reads)))
        (eliscript-ir-node-value node)))
      ('array-literal
       (format "[%s]" (eliscript-ir-emitter--emit-arguments children)))
      ('persistent-list-literal
       (format "__eliscript_list(%s)"
               (eliscript-ir-emitter--emit-arguments children)))
      ('persistent-vector-literal
       (format "__eliscript_vector(%s)"
               (eliscript-ir-emitter--emit-arguments children)))
      ('persistent-map-literal
       (format "__eliscript_hash_map(%s)"
               (eliscript-ir-emitter--emit-arguments children)))
      ('persistent-set-literal
       (format "__eliscript_hash_set(%s)"
               (eliscript-ir-emitter--emit-arguments children)))
      ('persistent-queue-literal
       (format "__eliscript_queue(%s)"
               (eliscript-ir-emitter--emit-arguments children)))
      ('quoted-literal
       (eliscript-emitter--emit-quoted (eliscript-ir-node-value node)))
      ('function-expression (eliscript-ir-emitter--emit-function node))
      ('await-expression
       (format "await (%s)"
               (eliscript-ir-emitter-emit-expression (car children))))
      ('throw-expression (eliscript-ir-emitter--emit-throw node))
      ('try-expression (eliscript-ir-emitter--emit-try node))
      ('conditional (eliscript-ir-emitter--emit-if children))
      ('conditional-sugar
       (eliscript-ir-emitter--emit-conditional-sugar node))
      ('conditional-chain (eliscript-ir-emitter--emit-cond children))
      ('sequence (eliscript-ir-emitter--emit-do children))
      ('lexical-bindings (eliscript-ir-emitter--emit-let node))
      ('assignment (eliscript-ir-emitter--emit-assignment node))
      ('loop (eliscript-ir-emitter--emit-loop node))
      ('binding-loop (eliscript-ir-emitter--emit-binding-loop node))
      ('recur
       (eliscript-emitter--fail
        "recur is only valid in an analyzed tail position"))
      ('short-circuit
       (eliscript-ir-emitter--emit-short-circuit
        children (eliscript-ir-node-value node)))
      ('intrinsic (eliscript-ir-emitter--emit-intrinsic node))
      ('object-literal (eliscript-ir-emitter--emit-object node))
      ('property-read
       (let ((access
              (format "(%s)[%s]"
                      (eliscript-ir-emitter-emit-expression (nth 0 children))
                      (eliscript-ir-emitter--emit-property-key
                       (nth 1 children)))))
         (if (= (length children) 3)
             (format "(%s ?? %s)" access
                     (eliscript-ir-emitter-emit-expression (nth 2 children)))
           access)))
      ('property-write
       (format "((%s)[%s] = %s)"
               (eliscript-ir-emitter-emit-expression (nth 0 children))
               (eliscript-ir-emitter--emit-property-key (nth 1 children))
               (eliscript-ir-emitter-emit-expression (nth 2 children))))
      ('method-call
       (format (if (or (not (eq (eliscript-ir-node-kind (nth 1 children)) 'literal))
                       (eliscript-emitter--array-text-key-p (eliscript-ir-node-value (nth 1 children))))
                   (if (cl-every
                        (lambda (child)
                          (and (eq (eliscript-ir-node-kind child) 'literal)
                               (eliscript-emitter--primitive-literal-p (eliscript-ir-node-value child))))
                        (nthcdr 2 children))
                       (if (nthcdr 2 children) "__eliscript_at_direct(%s, %s, %s)"
                         "__eliscript_at_direct(%s, %s%s)")
                     "__eliscript_at(%s, %s)(%s)")
                 "(%s)[%s](%s)")
               (eliscript-ir-emitter-emit-expression (nth 0 children))
               (eliscript-ir-emitter--emit-property-key (nth 1 children))
               (eliscript-ir-emitter--emit-arguments (nthcdr 2 children))))
      ('constructor-call
       (format "new (%s)(%s)"
               (eliscript-ir-emitter-emit-expression (car children))
               (eliscript-ir-emitter--emit-arguments (cdr children))))
      ('raw-javascript (eliscript-ir-node-value (car children)))
      ('print
       (format "console.log(%s)"
               (eliscript-ir-emitter--emit-arguments children)))
      ('string-concat
       (if (null children)
           "\"\""
         (format "(%s)"
                 (mapconcat
                  (lambda (child)
                    (format "String(%s)"
                            (eliscript-ir-emitter-emit-expression child)))
                  children " + "))))
      ('invoke
       (or (eliscript-ir-emitter--emit-method-wrapper children)
           (eliscript-ir-emitter--emit-primitive-invocation children)
           (format "%s(%s)"
                   (eliscript-ir-emitter--emit-callee (car children))
                   (eliscript-ir-emitter--emit-arguments (cdr children)))))
      ('apply-call
       (eliscript-ir-emitter--require-arity node 2)
       (let ((fixed (butlast (cdr children)))
             (tail (car (last children))))
         (format "%s(%s...(%s ?? []))"
                 (eliscript-ir-emitter--emit-callee (car children))
                 (if fixed
                     (concat (eliscript-ir-emitter--emit-arguments fixed) ", ")
                   "")
                 (eliscript-ir-emitter-emit-expression tail))))
      ('call
       (format "%s(%s)"
               (eliscript-ir-emitter--emit-callee (car children))
               (eliscript-ir-emitter--emit-arguments (cdr children))))
       (_ (eliscript-emitter--fail
           "IR node %S is not valid in expression position" kind))))))

(defun eliscript-ir-emitter--emit-import (node)
  "Emit import declaration NODE."
  (let ((module-name (eliscript-ir-node-value node))
        default-binding
        namespace-binding
        named-bindings)
    (dolist (specifier (eliscript-ir-emitter--children node))
      (let ((name (eliscript-ir-emitter--emit-binding-name specifier)))
        (pcase (eliscript-ir-node-kind specifier)
          ('import-default (setq default-binding name))
          ('import-namespace (setq namespace-binding name))
          ('import-named (push name named-bindings))
          (_ (eliscript-emitter--fail
              "invalid IR import specifier: %S"
              (eliscript-ir-node-kind specifier))))))
    (let ((clause
           (string-join
            (delq nil
                  (list default-binding
                        (and namespace-binding (concat "* as " namespace-binding))
                        (and named-bindings
                             (format "{%s}"
                                     (string-join
                                      (nreverse named-bindings) ", ")))))
            ", ")))
      (if (string-empty-p clause)
          (format "import %s;"
                  (eliscript-emitter--json-string module-name))
        (format "import %s from %s;"
                clause (eliscript-emitter--json-string module-name))))))

(defun eliscript-ir-emitter-emit-top-level (node)
  "Emit top-level IR NODE as an ECMAScript declaration or statement."
  (unless (eliscript-ir-node-p node)
    (eliscript-emitter--fail "expected a top-level IR node: %S" node))
  (let ((kind (eliscript-ir-node-kind node))
        (children (eliscript-ir-emitter--children node)))
    (eliscript-ir-emitter--locate
     node
     (pcase kind
      ('module-declaration
       (mapconcat #'eliscript-ir-emitter-emit-top-level children "\n"))
      ('import-declaration (eliscript-ir-emitter--emit-import node))
      ('variable-declaration
       (concat
        (format "%s %s = %s;"
                (if (eliscript-ir-property node :mutable) "let" "const")
                (eliscript-emitter--binding-name (eliscript-ir-node-value node))
                (if children (eliscript-ir-emitter-emit-expression (car children)) "null"))
        (let ((record (and eliscript-ir-emitter--tdz-state
                       (gethash node (plist-get eliscript-ir-emitter--tdz-state :declarations)))))
          (when (eliscript-emitter--tdz-guarded-p record)
            (concat "\n" (eliscript-emitter--tdz-ready-name record) " = true;")))))
      ('function-declaration
       (pcase-let ((`(,parameters ,body)
                    (eliscript-ir-emitter--split-counted-children
                     node :parameter-count)))
         (format "%sfunction %s(%s) {\n%s\n}"
                 (if (eliscript-ir-property node :async) "async " "")
                 (eliscript-emitter--binding-name
                  (eliscript-ir-node-value node))
                 (mapconcat
                  (lambda (parameter)
                    (eliscript-ir-emitter--emit-parameter parameter))
                 parameters ", ")
                 (eliscript-emitter--indent
                  (eliscript-ir-emitter--emit-function-body
                   parameters body)))))
      ('export-declaration
       (format "export {%s};"
               (mapconcat
                (lambda (reference)
                  (eliscript-ir-emitter--emit-binding-name reference))
                children ", ")))
      ('export-default
       (format "export default %s;"
               (eliscript-ir-emitter-emit-expression (car children))))
      ('expression-statement
       (concat (eliscript-ir-emitter-emit-expression (car children)) ";"))
       (_ (eliscript-emitter--fail
           "IR node %S is not valid at module top level" kind))))))

(defun eliscript-ir-emitter--keyword-literal-p (node)
  "Return non-nil when NODE is an evaluated Keyword literal."
  (and node
       (eq (eliscript-ir-node-kind node) 'literal)
       (keywordp (eliscript-ir-node-value node))))

(defun eliscript-ir-emitter--children-use-literal-runtime-p
    (children &optional static-key-index)
  "Return non-nil when CHILDREN require the literal runtime.

Ignore a Keyword at STATIC-KEY-INDEX because that position emits a native
JavaScript property or tag string rather than an Eliscript value."
  (cl-loop
   for child in children
   for index from 0
   thereis
   (and (not (and static-key-index
                  (= index static-key-index)
                  (eliscript-ir-emitter--keyword-literal-p child)))
        (eliscript-ir-emitter--node-uses-literal-runtime-p child))))

(defun eliscript-ir-emitter--node-uses-literal-runtime-p (node)
  "Find actual literal constructors, retaining static-key exclusions."
  (let ((pending (list node)) found)
    (while (and pending (not found))
      (let* ((item (pop pending)) (kind (eliscript-ir-node-kind item))
             (children (eliscript-ir-emitter--children item)))
        (cond
         ((memq kind '(persistent-list-literal persistent-vector-literal persistent-map-literal
                       persistent-set-literal persistent-queue-literal)) (setq found t))
         ((eq kind 'quoted-literal)
          (setq found (eliscript-emitter--quoted-uses-literal-runtime-p (eliscript-ir-node-value item))))
         ((eliscript-ir-emitter--keyword-literal-p item) (setq found t))
         (t
          (let ((static (or (memq kind '(property-read property-write method-call))
                            (and (eq kind 'intrinsic)
                                 (memq (eliscript-ir-node-value item) '(aref object-has? object-assoc)))))
                (index 0) selected)
            (dolist (child children)
              (unless (and static (= index 1) (eliscript-ir-emitter--keyword-literal-p child))
                (push child selected))
              (setq index (1+ index)))
            (dolist (child selected) (push child pending)))))))
    found))

(defun eliscript-ir-emitter--emit-module (program)
  "Emit IR PROGRAM, retaining source marks when recording is active."
  (unless (eliscript-ir-program-p program)
    (eliscript-emitter--fail "expected an IR program: %S" program))
  (eliscript-ir-emitter--emit-ordinary-module program))

(defun eliscript-ir-emitter--emit-ordinary-module (program)
  "Emit an IR PROGRAM through the ordinary module pipeline."
  (let ((eliscript-emitter--temporary-counter 0)
        (eliscript-ir-emitter--binding-temporaries nil)
        ;; IR is immutable during emission. Rechecking each synchronous if/let
        ;; subtree otherwise repeats the same negative walk at every ancestor.
        (eliscript-ir-emitter--await-cache (make-hash-table :test #'eq))
        (eliscript-ir-emitter--tdz-state (eliscript-ir-emitter--tdz-prepare program))
        uses-literal-runtime
        uses-collection-runtime
        uses-binding-runtime
        uses-list-runtime
        uses-value-runtime
        uses-host-identity-token
        uses-value-type
        uses-primitive-runtime
        uses-number-conversion
        uses-numeric-coercion
        uses-imul
        uses-array-text
        uses-math-runtime
        portable-functions
        exported-bindings)
    (eliscript-ir-emitter--walk-program
     program
     (lambda (node)
       (when (and (memq (eliscript-ir-node-kind node) '(reference raw-javascript))
                  (eliscript-emitter--math-reference-p (eliscript-ir-node-value node)))
         (setq uses-math-runtime t))
       (when (and (eq (eliscript-ir-node-kind node) 'intrinsic)
                  (eq (eliscript-ir-node-value node) 'imul32))
         (setq uses-imul t))
       (when (eq (eliscript-ir-node-kind node) 'map-binding-pattern)
         (setq uses-binding-runtime t))
       (when (or (and (eq (eliscript-ir-node-kind node) 'method-call)
                      (let ((key (nth 1 (eliscript-ir-node-children node))))
                        (or (not (eq (eliscript-ir-node-kind key) 'literal))
                            (eliscript-emitter--array-text-key-p (eliscript-ir-node-value key)))))
                 (and (memq (eliscript-ir-node-kind node) '(call invoke apply-call))
                      (let ((callee (car (eliscript-ir-node-children node))))
                        (and (eliscript-ir-node-p callee)
                             (eq (eliscript-ir-node-kind callee) 'reference)
                             (eliscript-emitter--qualified-apply-callee-p (eliscript-ir-node-value callee))))))
         (setq uses-array-text t))
       (when (and (eq (eliscript-ir-node-kind node) 'intrinsic)
                  (memq (eliscript-ir-node-value node) '(nth length)))
         (setq uses-collection-runtime t))
       (when (and (eq (eliscript-ir-node-kind node) 'intrinsic)
                  (memq (eliscript-ir-node-value node) '(car cdr cons)))
         (setq uses-list-runtime t))
       (when (and (eq (eliscript-ir-node-kind node) 'intrinsic)
                  (eq (eliscript-ir-node-value node) 'equal))
         (setq uses-value-runtime t))
       (when (and (eq (eliscript-ir-node-kind node) 'intrinsic)
                  (eliscript-emitter--numeric-coercion-p (eliscript-ir-node-value node))
                  (or (not (eq (eliscript-ir-node-value node) '*))
                      (> (length (eliscript-ir-node-children node)) 1)))
         (setq uses-numeric-coercion t))
       (when (and (eq (eliscript-ir-node-kind node) 'intrinsic)
                  (eq (eliscript-ir-node-value node) 'string-to-number))
         (setq uses-number-conversion t))
       (when (and (eq (eliscript-ir-node-kind node) 'intrinsic)
                  (memq (eliscript-ir-node-value node)
                        '(string-to-bigint number-float64-words __eliscript_array_build __eliscript_array_copy_assoc __eliscript_arity_error)))
         (setq uses-primitive-runtime t))
       (when (and (eq (eliscript-ir-node-kind node) 'intrinsic)
                  (eq (eliscript-ir-node-value node) 'value-type))
         (setq uses-value-type t))
       (when (and (eq (eliscript-ir-node-kind node) 'intrinsic)
                  (eq (eliscript-ir-node-value node) 'host-identity-token))
         (setq uses-host-identity-token t))
       (when (and (eq (eliscript-ir-node-kind node) 'function-declaration)
                  (eliscript-ir-property node :portable))
         (push node portable-functions))
       (when (eq (eliscript-ir-node-kind node) 'export-declaration)
         (dolist (reference (eliscript-ir-node-children node))
           (push (eliscript-ir-node-value reference) exported-bindings)))))
    (setq uses-literal-runtime
          (cl-some #'eliscript-ir-emitter--node-uses-literal-runtime-p
                   (eliscript-ir-program-body program)))
    (setq portable-functions (nreverse portable-functions))
    (let* ((body (eliscript-ir-program-body program))
           (array-text-capsule
            (and (= (length body) 1)
                 (eq (eliscript-ir-node-kind (car body)) 'module-declaration)
                 (eliscript-emitter--array-text-capsule-p
                  (eliscript-ir-program-filename program) (eliscript-ir-node-value (car body)))))
           (eliscript-emitter--numeric-profile
            (or eliscript-emitter--numeric-profile array-text-capsule)))
      (concat
       "// Generated by Eliscript. Do not edit.\n"
       (eliscript-emitter--tdz-prologue eliscript-ir-emitter--tdz-state)
       (if (and (= (length body) 1)
                (eq (eliscript-ir-node-kind (car body)) 'module-declaration)
                (eliscript-emitter--unicode-capsule-p
                 (eliscript-ir-program-filename program) (eliscript-ir-node-value (car body))))
           "" eliscript-emitter--unicode-runtime-import)
       (if uses-math-runtime eliscript-emitter--math-runtime-import "")
       (eliscript-emitter--prelude-import
        (and (not array-text-capsule) uses-array-text)
        (and (not eliscript-emitter--numeric-profile)
             (or uses-number-conversion uses-numeric-coercion))
        (and (not eliscript-emitter--numeric-profile) uses-numeric-coercion)
        (and (not eliscript-emitter--numeric-profile) uses-imul))
       (if uses-literal-runtime
           eliscript-ir-emitter--literal-runtime-import
         "")
       (if uses-collection-runtime
           eliscript-ir-emitter--collection-runtime-import
         "")
       (if uses-binding-runtime
           eliscript-ir-emitter--binding-runtime
         "")
       (if uses-list-runtime
           eliscript-ir-emitter--list-runtime-import
         "")
       (if uses-value-runtime
           eliscript-ir-emitter--value-runtime-import
         "")
       (if uses-primitive-runtime eliscript-emitter--primitive-runtime-import "")
       (if uses-value-type eliscript-emitter--value-type-import "")
       "const __eliscript_truthy = (value) => value !== false && value != null;\n"
       (if uses-host-identity-token
           eliscript-emitter--host-identity-token-helper
         "")
       "\n"
       (mapconcat #'eliscript-ir-emitter-emit-top-level
                  (eliscript-ir-program-body program)
                  "\n\n")
       (when portable-functions
         (let ((implicit
                (cl-remove-if
                 (lambda (node)
                   (memq (eliscript-ir-node-value node) exported-bindings))
                 portable-functions)))
           (concat
            (when implicit
              (format "\n\nexport {%s};"
                      (mapconcat
                       (lambda (node)
                         (eliscript-emitter--binding-name
                          (eliscript-ir-node-value node)))
                       implicit ", ")))
            "\nexport const __eliscript_portable__ = Object.freeze(Object.fromEntries(["
            (mapconcat
             (lambda (node)
               (format "[%s, %s]"
                       (eliscript-emitter--json-string
                        (symbol-name (eliscript-ir-node-value node)))
                       (eliscript-emitter--binding-name
                        (eliscript-ir-node-value node))))
             portable-functions ", ")
            "]));")))
       "\n"))))

(defun eliscript-emit-ir-module (program)
  "Emit analyzed IR PROGRAM directly as one ECMAScript module."
  (substring-no-properties
   (eliscript-ir-emitter--emit-module program)))

(defun eliscript-emit-ir-module-with-source-map
    (program source &optional generated-name source-name)
  "Emit IR PROGRAM and a Source Map v3 document for SOURCE.

GENERATED-NAME and SOURCE-NAME identify files in the source map.  Return an
`eliscript-emission' containing plain JavaScript and source-map JSON."
  (let* ((eliscript-ir-emitter--record-source-spans t)
         (generated (eliscript-ir-emitter--emit-module program))
         (resolved-source-name
          (or source-name (eliscript-ir-program-filename program) "<string>")))
    (eliscript-emission-create
     :javascript (substring-no-properties generated)
     :source-map
     (eliscript-source-map-create
      generated source resolved-source-name generated-name))))

(provide 'eliscript-ir-emitter)

;;; eliscript-ir-emitter.el ends here
