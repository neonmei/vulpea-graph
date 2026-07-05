;;; vulpea-graph-test.el --- Tests for vulpea-graph -*- lexical-binding: t; -*-
;;; Commentary:
;; ERT suite.  `vulpea-graph--build' is pure, so the fixtures are plain
;; `vulpea-note' structs; no database and no graph-fa2 are needed.
;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'seq)
(require 'vulpea-graph)

(defun vulpea-graph-test--notes ()
  "Fixture notes covering every selection and edge case.
- a <-> b are mutually linked file-level notes.
- b also has a dangling id-link and a non-id link, both ignorable.
- c is an isolated file-level note.
- h is a sub-heading note linking to a.
- the last note has no id and must always be skipped."
  (list
   (make-vulpea-note :id "a" :level 0 :title "Alpha"
                     :links (list (list :dest "b" :type "id")))
   (make-vulpea-note :id "b" :level 0 :title "Beta"
                     :links (list (list :dest "a" :type "id")
                                  (list :dest "missing" :type "id")
                                  (list :dest "https://x" :type "https")))
   (make-vulpea-note :id "c" :level 0 :title "Gamma")
   (make-vulpea-note :id "h" :level 1 :title "Heading"
                     :links (list (list :dest "a" :type "id")))
   (make-vulpea-note :id nil :level 0 :title "No Id")))

(defun vulpea-graph-test--ids (nodes)
  "Return the sorted list of :id values from NODES."
  (sort (mapcar (lambda (n) (plist-get n :id)) nodes) #'string<))

(defmacro vulpea-graph-test--with-scope (scope &rest body)
  "Bind `vulpea-graph-scope' to SCOPE and evaluate BODY with fixture data.
BODY sees `nodes' and `edges' from `vulpea-graph--build'."
  (declare (indent 1))
  `(let ((vulpea-graph-scope ,scope))
     (pcase-let ((`(,nodes . ,edges)
                  (vulpea-graph--build (vulpea-graph-test--notes))))
       (ignore nodes edges)
       ,@body)))

;;; --- scope: connected ------------------------------------------------

(ert-deftest vulpea-graph-test-connected-drops-isolated-and-headings ()
  (vulpea-graph-test--with-scope 'connected
    ;; c is isolated, h is a heading, the id-less note is skipped.
    (should (equal (vulpea-graph-test--ids nodes) '("a" "b")))))

(ert-deftest vulpea-graph-test-connected-keeps-both-link-ends ()
  (vulpea-graph-test--with-scope 'connected
    (should (member '("a" . "b") edges))
    (should (member '("b" . "a") edges))))

;;; --- scope: all ------------------------------------------------------

(ert-deftest vulpea-graph-test-all-keeps-isolated-file-notes ()
  (vulpea-graph-test--with-scope 'all
    ;; c (isolated) is included, h (heading) still is not.
    (should (equal (vulpea-graph-test--ids nodes) '("a" "b" "c")))))

;;; --- scope: headings -------------------------------------------------

(ert-deftest vulpea-graph-test-headings-includes-subheadings ()
  (vulpea-graph-test--with-scope 'headings
    (should (equal (vulpea-graph-test--ids nodes) '("a" "b" "c" "h")))
    (should (member '("h" . "a") edges))))

;;; --- link filtering (scope-independent) ------------------------------

(ert-deftest vulpea-graph-test-skips-non-id-and-dangling-links ()
  (vulpea-graph-test--with-scope 'all
    ;; "missing" is not a node, "https://x" is not an id link.
    (should-not (member '("b" . "missing") edges))
    (should-not (seq-find (lambda (e) (equal (cdr e) "https://x")) edges))))

(ert-deftest vulpea-graph-test-deduplicates-edges ()
  (let ((vulpea-graph-scope 'all)
        (dup (list (make-vulpea-note
                    :id "x" :level 0 :title "X"
                    :links (list (list :dest "y" :type "id")
                                 (list :dest "y" :type "id")))
                   (make-vulpea-note :id "y" :level 0 :title "Y"))))
    (pcase-let ((`(,_nodes . ,edges) (vulpea-graph--build dup)))
      (should (= 1 (seq-count (lambda (e) (equal e '("x" . "y"))) edges))))))

;;; --- node contents ---------------------------------------------------

(ert-deftest vulpea-graph-test-node-carries-styling ()
  (vulpea-graph-test--with-scope 'connected
    (let ((a (seq-find (lambda (n) (equal (plist-get n :id) "a")) nodes)))
      (should (equal (plist-get a :colour) vulpea-graph-node-colour))
      (should (equal (plist-get a :radius) vulpea-graph-node-radius)))))

(ert-deftest vulpea-graph-test-labels-hidden-by-default ()
  (let ((vulpea-graph-show-labels nil))
    (vulpea-graph-test--with-scope 'connected
      (let ((a (seq-find (lambda (n) (equal (plist-get n :id) "a")) nodes)))
        ;; empty label -> graph-fa2 draws no visible text
        (should (equal (plist-get a :label) ""))))))

(ert-deftest vulpea-graph-test-labels-shown-when-enabled ()
  (let ((vulpea-graph-show-labels t))
    (vulpea-graph-test--with-scope 'connected
      (let ((a (seq-find (lambda (n) (equal (plist-get n :id) "a")) nodes)))
        (should (equal (plist-get a :label) "Alpha"))))))

(ert-deftest vulpea-graph-test-label-scope-connected-skips-isolated ()
  (let ((vulpea-graph-show-labels t)
        (vulpea-graph-label-scope 'connected))
    (vulpea-graph-test--with-scope 'all
      ;; c is an isolated file note: rendered as a node but left unlabelled.
      (let ((a (seq-find (lambda (n) (equal (plist-get n :id) "a")) nodes))
            (c (seq-find (lambda (n) (equal (plist-get n :id) "c")) nodes)))
        (should (equal (plist-get a :label) "Alpha"))
        (should (equal (plist-get c :label) ""))))))

(ert-deftest vulpea-graph-test-label-scope-all-skips-subheadings ()
  (let ((vulpea-graph-show-labels t)
        (vulpea-graph-label-scope 'all))
    (vulpea-graph-test--with-scope 'headings
      ;; h is a sub-heading node: rendered, but not labelled under `all'.
      (let ((a (seq-find (lambda (n) (equal (plist-get n :id) "a")) nodes))
            (h (seq-find (lambda (n) (equal (plist-get n :id) "h")) nodes)))
        (should (equal (plist-get a :label) "Alpha"))
        (should (equal (plist-get h :label) ""))))))

(ert-deftest vulpea-graph-test-label-scope-headings-labels-subheadings ()
  (let ((vulpea-graph-show-labels t)
        (vulpea-graph-label-scope 'headings))
    (vulpea-graph-test--with-scope 'headings
      (let ((h (seq-find (lambda (n) (equal (plist-get n :id) "h")) nodes)))
        (should (equal (plist-get h :label) "Heading"))))))

(ert-deftest vulpea-graph-test-empty-input-is-empty-graph ()
  (let ((vulpea-graph-scope 'all))
    (should (equal (vulpea-graph--build nil) '(nil)))))

;;; --- graph-fa2 settings passthrough ----------------------------------
;; `set'/`symbol-value' are used so graph-fa2 need not be loaded; the
;; graph-fa2 variables are read back with `symbol-value'.

(ert-deftest vulpea-graph-test-apply-fa2-settings-maps-vars ()
  (let ((vulpea-graph-edge-colour "#111111")
        (vulpea-graph-edge-width 3)
        (vulpea-graph-label-font-size 14)
        (vulpea-graph-spacing 40000)
        (vulpea-graph-fa2-settings nil))
    (vulpea-graph--apply-fa2-settings)
    (should (equal (symbol-value 'graph-fa2-edge-colour) "#111111"))
    (should (equal (symbol-value 'graph-fa2-edge-width) 3))
    (should (equal (symbol-value 'graph-fa2-label-font-size) 14))
    (should (equal (symbol-value 'graph-fa2-attraction-threshold) 40000))))

(ert-deftest vulpea-graph-test-fa2-settings-override-and-reach-extra ()
  (let ((vulpea-graph-edge-colour "#111111")
        (vulpea-graph-fa2-settings
         '((graph-fa2-edge-colour . "#222222")
           (graph-fa2-simulation-frames . 1200))))
    (vulpea-graph--apply-fa2-settings)
    ;; the escape hatch is applied last, so it overrides the dedicated option
    (should (equal (symbol-value 'graph-fa2-edge-colour) "#222222"))
    ;; ...and can reach a knob with no dedicated vulpea-graph option
    (should (equal (symbol-value 'graph-fa2-simulation-frames) 1200))))

;;; --- buffer display --------------------------------------------------
;; `pop-to-buffer' is stubbed to capture the display action; no real
;; window or frame is created.

(ert-deftest vulpea-graph-test-display-dispatch ()
  (let (calls)
    (cl-letf (((symbol-function 'pop-to-buffer)
               (lambda (buf &optional action &rest _)
                 (push (cons buf action) calls) buf)))
      (dolist (mode '(bufferh bufferv frame window))
        (let ((vulpea-graph-display mode))
          (vulpea-graph--display-buffer "B"))))
    (setq calls (nreverse calls))
    (should (equal (cdr (nth 0 calls))
                   '(display-buffer-in-direction (direction . right))))
    (should (equal (cdr (nth 1 calls))
                   '(display-buffer-in-direction (direction . below))))
    (should (eq (car (cdr (nth 2 calls))) 'display-buffer-pop-up-frame))
    ;; `window' falls through to a plain `pop-to-buffer' with no action
    (should (null (cdr (nth 3 calls))))))

(provide 'vulpea-graph-test)
;;; vulpea-graph-test.el ends here
