;;; vulpea-graph.el --- Force-directed graph of Vulpea notes -*- lexical-binding: t; -*-

;; Copyright (C) 2026 neonmei

;; Author: neonmei <releng@neonmei.cloud>
;; Maintainer: neonmei <releng@neonmei.cloud>
;; URL: https://github.com/neonmei/vulpea-graph
;; Version: 0.1.0
;; Package-Requires: ((emacs "28.1") (vulpea "2.0"))
;; Keywords: outlines, hypermedia, org

;; This file is not part of GNU Emacs.

;; This program is free software: you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.
;;
;; This program is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.
;;
;; You should have received a copy of the GNU General Public License
;; along with this program.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; `vulpea-graph' renders your Vulpea notes as an animated, interactive
;; force-directed graph inside an Emacs buffer, in the spirit of
;; org-roam-ui but minimal and browser-less.  Notes become nodes and
;; `id:' links become edges; clicking a node opens the note.
;;
;; The command is a thin adapter: it queries notes through Vulpea's own
;; API (`vulpea-db-query'), turns them into the node/edge data expected
;; by the `graph-fa2' ForceAtlas2 engine, and hands that to
;; `graph-fa2-start'.  All the physics and SVG rendering live in
;; `graph-fa2'.
;;
;;   (require 'vulpea-graph)
;;   M-x vulpea-graph
;;
;; Which notes are shown is controlled by `vulpea-graph-scope':
;;
;;   - connected (default) -- file-level notes with at least one id-link,
;;   - all                 -- every file-level note, including isolated ones,
;;   - headings            -- every note with an id, including sub-headings.
;;
;; Node titles are hidden by default (they crowd a large graph); enable
;; them with `vulpea-graph-show-labels' or toggle them live with
;; `vulpea-graph-toggle-labels'.  Even with labels on, every node still
;; renders but only a subset is labelled -- `vulpea-graph-label-scope'
;; (default `connected') chooses which, so the graph stays readable.
;;
;; Appearance and layout are configured entirely through `vulpea-graph-'
;; options -- node colour/size, edge colour/width, label colour/font, and
;; `vulpea-graph-spacing' (how far apart linked notes settle).  These are
;; pushed into graph-fa2 before each render, so you never set graph-fa2
;; variables directly; `vulpea-graph-fa2-settings' is an escape hatch for
;; any other graph-fa2 knob.
;;
;; `graph-fa2' (https://github.com/elij/graph-fa2) is a runtime
;; requirement.  It is not on any package archive, so it is not listed in
;; Package-Requires and is not auto-installed -- put it on your
;; `load-path' yourself.  The command loads it lazily and errors clearly
;; if it is missing.  Only that command touches `graph-fa2'; building the
;; node/edge data (`vulpea-graph--build') is pure and needs neither
;; `graph-fa2' nor a live database.

;;; Code:

(require 'seq)
(require 'subr-x)
(require 'vulpea-db-query)
(require 'vulpea-note)

;; `graph-fa2' and `vulpea-visit' are loaded lazily from the interactive
;; entry points, so declare them to keep the byte-compiler quiet.
(declare-function graph-fa2-start "graph-fa2" (buf nodes edges &rest _))
(declare-function graph-fa2-mode "graph-fa2" (&optional arg))
(declare-function vulpea-visit "vulpea" (note-or-id &optional other-window))
(defvar graph-fa2-node-clicked-functions)

(defgroup vulpea-graph nil
  "Force-directed graph of Vulpea notes."
  :group 'vulpea
  :prefix "vulpea-graph-")

(defcustom vulpea-graph-scope 'connected
  "Which Vulpea notes become graph nodes.
The value is one of:

  connected  Only file-level notes that have at least one `id:' link,
             so isolated notes are omitted (the default).
  all        Every file-level note, including isolated ones.
  headings   Every note with an id, including sub-heading notes."
  :type '(choice (const :tag "Connected file-level notes only" connected)
                 (const :tag "All file-level notes" all)
                 (const :tag "All notes, including headings" headings))
  :group 'vulpea-graph)

(defcustom vulpea-graph-buffer-name "*vulpea-graph*"
  "Name of the buffer used to display the graph."
  :type 'string
  :group 'vulpea-graph)

(defcustom vulpea-graph-display 'bufferh
  "How `vulpea-graph' shows and selects its buffer.
The value is one of:

  bufferh  Split the selected window horizontally -- graph beside it
           (Emacs `split-window-horizontally', i.e. side by side).
  bufferv  Split the selected window vertically -- graph below it
           (Emacs `split-window-vertically', i.e. stacked).
  frame    Pop the graph up in a new frame.
  window   Let `display-buffer' place it (the plain `pop-to-buffer')."
  :type '(choice (const :tag "Horizontal split (side by side)" bufferh)
                 (const :tag "Vertical split (stacked)" bufferv)
                 (const :tag "New frame" frame)
                 (const :tag "Default window placement" window))
  :group 'vulpea-graph)

(defcustom vulpea-graph-node-colour "#89b4fa"
  "Fill colour, as a hex string, for every node in the graph."
  :type 'string
  :group 'vulpea-graph)

(defcustom vulpea-graph-node-radius 8.0
  "Radius, in SVG units, of every node in the graph."
  :type 'number
  :group 'vulpea-graph)

(defcustom vulpea-graph-show-labels nil
  "When non-nil, draw node titles beside the nodes.
Off by default: on a large graph the titles overlap and clutter the
view.  Toggle it live in an open graph with `vulpea-graph-toggle-labels'.
Which nodes get a title is then narrowed by `vulpea-graph-label-scope'."
  :type 'boolean
  :group 'vulpea-graph)

(defcustom vulpea-graph-label-scope 'connected
  "Which nodes are labelled when `vulpea-graph-show-labels' is on.
Every node still renders; this only decides which ones show their title,
so a busy graph stays readable.  Mirrors `vulpea-graph-scope':

  connected  Label only nodes that have at least one `id:' link (default).
  all        Label the file-level nodes the graph shows (not sub-headings).
  headings   Label every node, including sub-heading nodes.

This filters the nodes already chosen by `vulpea-graph-scope', so set it
the same as or narrower than the node scope to thin the labels out."
  :type '(choice (const :tag "Only connected nodes" connected)
                 (const :tag "All shown file-level nodes" all)
                 (const :tag "All nodes, including headings" headings))
  :group 'vulpea-graph)

;; graph-fa2 owns the rendering and physics; the options below mirror the
;; knobs worth theming so the whole graph is configured under `vulpea-graph-'.
;; `vulpea-graph--apply-fa2-settings' pushes them into graph-fa2 before render.

(defcustom vulpea-graph-edge-colour "#585b70"
  "Stroke colour, as a hex string, for edges between notes."
  :type 'string
  :group 'vulpea-graph)

(defcustom vulpea-graph-edge-width 2
  "Stroke width, in SVG units, for edges between notes."
  :type 'number
  :group 'vulpea-graph)

(defcustom vulpea-graph-label-colour "#cdd6f4"
  "Fill colour, as a hex string, for node label text."
  :type 'string
  :group 'vulpea-graph)

(defcustom vulpea-graph-label-font-size 10
  "Font size, in SVG units, for node label text.
Line spacing scales with this value."
  :type 'number
  :group 'vulpea-graph)

(defcustom vulpea-graph-label-font-family nil
  "Font family for node label text, or nil for the renderer default."
  :type '(choice (const :tag "Renderer default" nil) string)
  :group 'vulpea-graph)

(defcustom vulpea-graph-label-font-weight nil
  "Font weight for node label text, or nil for the renderer default."
  :type '(choice (const :tag "Renderer default" nil) string)
  :group 'vulpea-graph)

(defcustom vulpea-graph-label-wrap-chars 10
  "Maximum number of characters per line before a node label wraps."
  :type 'integer
  :group 'vulpea-graph)

(defcustom vulpea-graph-spacing 12800
  "How far apart linked notes settle -- the edge rest length.
Larger values spread connected notes further apart.  Maps to
`graph-fa2-attraction-threshold'; 12800 is roughly 50 pixels."
  :type 'number
  :group 'vulpea-graph)

(defcustom vulpea-graph-fa2-settings nil
  "Extra graph-fa2 variables to set before rendering, as an alist.
Each entry is (VARIABLE . VALUE), applied after the dedicated
`vulpea-graph-' appearance and layout options, so it can override them or
reach any other graph-fa2 knob (physics thresholds, zoom, framerate...):

  (setq vulpea-graph-fa2-settings
        \\='((graph-fa2-simulation-frames . 1200)))"
  :type '(alist :key-type symbol :value-type sexp)
  :group 'vulpea-graph)

(defconst vulpea-graph--fa2-var-alist
  '((graph-fa2-edge-colour          . vulpea-graph-edge-colour)
    (graph-fa2-edge-width           . vulpea-graph-edge-width)
    (graph-fa2-label-colour         . vulpea-graph-label-colour)
    (graph-fa2-label-font-size      . vulpea-graph-label-font-size)
    (graph-fa2-label-font-family    . vulpea-graph-label-font-family)
    (graph-fa2-label-font-weight    . vulpea-graph-label-font-weight)
    (graph-fa2-label-wrap-chars     . vulpea-graph-label-wrap-chars)
    (graph-fa2-attraction-threshold . vulpea-graph-spacing))
  "Map each graph-fa2 variable to the `vulpea-graph-' option that drives it.")

(defun vulpea-graph--apply-fa2-settings ()
  "Push the `vulpea-graph-' appearance and layout options into graph-fa2.
graph-fa2 reads these variables as it renders (asynchronously), so they are
set globally rather than let-bound.  `vulpea-graph-fa2-settings' is applied
last and can override any of them.  Uses `set' so it neither needs the
graph-fa2 variables defined at compile time nor errors on an older graph-fa2
that lacks some of them."
  (pcase-dolist (`(,fa2-var . ,vg-var) vulpea-graph--fa2-var-alist)
    (set fa2-var (symbol-value vg-var)))
  (pcase-dolist (`(,var . ,val) vulpea-graph-fa2-settings)
    (set var val)))

(defun vulpea-graph--candidate-p (note)
  "Return non-nil when NOTE is eligible under `vulpea-graph-scope'.
A candidate always has a non-nil id; unless the scope is `headings' it
must also be a file-level (level 0) note."
  (and (vulpea-note-id note)
       (or (eq vulpea-graph-scope 'headings)
           (= 0 (vulpea-note-level note)))))

(defun vulpea-graph--label-p (note endpoints)
  "Return non-nil when NOTE should be labelled.
ENDPOINTS is a hash-table of ids that have at least one edge.  Labelling
requires `vulpea-graph-show-labels' and that NOTE pass
`vulpea-graph-label-scope' -- the same level/connectivity test that
`vulpea-graph-scope' applies, but for the label rather than the node."
  (and vulpea-graph-show-labels
       (or (eq vulpea-graph-label-scope 'headings)
           (= 0 (vulpea-note-level note)))
       (or (not (eq vulpea-graph-label-scope 'connected))
           (gethash (vulpea-note-id note) endpoints))))

(defun vulpea-graph--build (notes)
  "Build the graph data for NOTES as a cons (NODES . EDGES).
NODES is a list of `graph-fa2' node plists (:id, :label, :colour,
:radius); EDGES is a list of (SOURCE-ID . DEST-ID) conses.  Only notes
eligible under `vulpea-graph-scope' are considered, and only `id:' links
between two eligible notes become edges.  When the scope is `connected',
notes that end up with no edge are dropped."
  (let ((by-id (make-hash-table :test 'equal))
        (candidates nil)
        (edges nil)
        (seen (make-hash-table :test 'equal)))
    ;; 1. Eligible notes, indexed by id (input order preserved below).
    (dolist (note notes)
      (when (vulpea-graph--candidate-p note)
        (push note candidates)
        (puthash (vulpea-note-id note) note by-id)))
    (setq candidates (nreverse candidates))
    ;; 2. Deduplicated id-links whose destination is also a candidate.
    (dolist (note candidates)
      (let ((src (vulpea-note-id note)))
        (dolist (link (vulpea-note-links note))
          (let ((dst (plist-get link :dest)))
            (when (and (equal (plist-get link :type) "id")
                       (gethash dst by-id)
                       (not (equal src dst)))
              (let ((edge (cons src dst)))
                (unless (gethash edge seen)
                  (puthash edge t seen)
                  (push edge edges))))))))
    (setq edges (nreverse edges))
    ;; 3. Edge endpoints, and which ids survive as nodes.
    (let ((endpoints (make-hash-table :test 'equal))
          (included (make-hash-table :test 'equal)))
      (dolist (edge edges)
        (puthash (car edge) t endpoints)
        (puthash (cdr edge) t endpoints))
      (if (eq vulpea-graph-scope 'connected)
          (setq included endpoints)
        (dolist (note candidates)
          (puthash (vulpea-note-id note) t included)))
      ;; 4. Node plists, in the notes' original order.  A node is labelled
      ;;    only when it passes `vulpea-graph--label-p'.
      (let ((nodes nil))
        (dolist (note candidates)
          (let ((id (vulpea-note-id note)))
            (when (gethash id included)
              (push (list :id id
                          :label (if (vulpea-graph--label-p note endpoints)
                                     (or (vulpea-note-title note) id)
                                   "")
                          :colour vulpea-graph-node-colour
                          :radius vulpea-graph-node-radius)
                    nodes))))
        (cons (nreverse nodes) edges)))))

(defun vulpea-graph--visit (id)
  "Open the Vulpea note identified by ID.
Suitable for `graph-fa2-node-clicked-functions'."
  (require 'vulpea)
  (when (stringp id)
    (vulpea-visit id)))

(defun vulpea-graph--display-buffer (buffer)
  "Show and select BUFFER according to `vulpea-graph-display'."
  (pcase vulpea-graph-display
    ('bufferh (pop-to-buffer buffer '(display-buffer-in-direction
                                      (direction . right))))
    ('bufferv (pop-to-buffer buffer '(display-buffer-in-direction
                                      (direction . below))))
    ('frame   (pop-to-buffer buffer '(display-buffer-pop-up-frame
                                      (pop-up-frame-parameters))))
    (_        (pop-to-buffer buffer))))

;;;###autoload
(defun vulpea-graph ()
  "Display a force-directed graph of your Vulpea notes.
Notes are fetched with `vulpea-db-query' and turned into graph data by
`vulpea-graph--build' according to `vulpea-graph-scope', then rendered by
`graph-fa2-start' in `vulpea-graph-buffer-name'.  Clicking a node opens
the corresponding note.

The `graph-fa2' library must be on your `load-path'; it is loaded here
and an error is signalled if it is unavailable."
  (interactive)
  (require 'graph-fa2)
  (vulpea-graph--apply-fa2-settings)
  (pcase-let* ((`(,nodes . ,edges) (vulpea-graph--build (vulpea-db-query)))
               (buf (get-buffer-create vulpea-graph-buffer-name)))
    (unless nodes
      (user-error "No Vulpea notes to graph (scope: %s)" vulpea-graph-scope))
    (with-current-buffer buf
      (graph-fa2-mode 1)
      (add-hook 'graph-fa2-node-clicked-functions #'vulpea-graph--visit nil t))
    (vulpea-graph--display-buffer buf)
    (graph-fa2-start buf nodes edges)))

;;;###autoload
(defun vulpea-graph-toggle-labels ()
  "Toggle whether node titles are drawn.
Flips `vulpea-graph-show-labels'.  When a graph buffer is already open it
is rebuilt so the change shows immediately; note that this re-runs the
layout, since `graph-fa2' keys its cache on the node labels."
  (interactive)
  (setq vulpea-graph-show-labels (not vulpea-graph-show-labels))
  (message "vulpea-graph: labels %s" (if vulpea-graph-show-labels "on" "off"))
  (when (get-buffer vulpea-graph-buffer-name)
    (vulpea-graph)))

(provide 'vulpea-graph)
;;; vulpea-graph.el ends here
