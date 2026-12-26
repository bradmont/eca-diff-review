;;; eca-diff-review.el --- Whole-file review of ECA diffs via difftastic -*- lexical-binding: t; -*-

;; Author: Brad Stewart <brad@bradstewart.ca>
;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1") (posframe "1.4.0"))
;; Keywords: tools, convenience
;; URL: https://github.com/bradmont/eca-diff-review

;;; Commentary:
;;
;; Replacement for the "view diff" button in `eca-chat-mode'.  Instead of the
;; hunk-only ediff/smerge views, this shows the *whole file* (before or after
;; the change, switchable live) in another window, with the changes highlighted
;; at token level using difftastic's structural diff.  The other version of the
;; change at point is shown in a posframe attached just below the change.
;;
;; How it works:
;;  1. ECA's unified diff is applied to the file on disk to rebuild the full
;;     old and new texts.  Whether the disk copy is pre- or post-change is
;;     detected automatically, so this works both before and after approval.
;;  2. `difft --display json' is run on the two texts.
;;  3. Two read-only buffers (old/new) are created in the file's major mode,
;;     fontified, and decorated with overlays.
;;
;; Keys in a review buffer:
;;   n / p   next / previous change
;;   t       toggle between the OLD and NEW version (point/scroll preserved)
;;   f       toggle between changed functions only and the whole file
;;   click/s show the popup (other version of the change at point); it is
;;           hidden, not moved, when you scroll or leave the change
;;   P       turn the popup on/off
;;   q       quit, restoring the previous window contents
;;
;; Enabled by advising `eca-chat--show-diff'; set `eca-diff-review-enabled' to nil
;; to get the stock ediff/smerge behaviour back.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'pcase)

(declare-function posframe-show "posframe")
(declare-function posframe-hide "posframe")
(declare-function posframe-poshandler-point-bottom-left-corner "posframe")
(declare-function evil-initialize "evil-core")
(declare-function evil-normalize-keymaps "evil-core")
(declare-function evil-define-key* "evil-core")
(defvar evil-local-mode)

;;;; Customization

(defgroup eca-diff-review nil
  "Whole-file review of ECA diffs."
  :group 'eca)

(defcustom eca-diff-review-enabled t
  "When non-nil, ECA's \"view diff\" opens the whole-file difftastic review."
  :type 'boolean
  :group 'eca-diff-review)

(defcustom eca-diff-review-initial-view :new
  "Which version to show first: `:new' (after) or `:old' (before)."
  :type '(choice (const :tag "After the change" :new)
                 (const :tag "Before the change" :old))
  :group 'eca-diff-review)

(defcustom eca-diff-review-difft-program "difft"
  "The difftastic executable."
  :type 'string
  :group 'eca-diff-review)

(defcustom eca-diff-review-popup t
  "When non-nil, show the other version of the change at point in a posframe."
  :type 'boolean
  :group 'eca-diff-review)

(defcustom eca-diff-review-popup-max-lines 30
  "Maximum number of lines shown in the popup."
  :type 'integer
  :group 'eca-diff-review)

(defcustom eca-diff-review-popup-align 'right
  "Horizontal alignment of the popup within the review window."
  :type '(choice (const :tag "Right edge of the window" right)
                 (const :tag "Left edge of the window" left))
  :group 'eca-diff-review)

(defcustom eca-diff-review-functions-only t
  "When non-nil, show only the functions that contain changes.
Everything else is collapsed into a placeholder line.  Toggle live with
`eca-diff-review-toggle-functions-only'."
  :type 'boolean
  :group 'eca-diff-review)

(defcustom eca-diff-review-token-style 'underline
  "How the words that actually changed are emphasised.
Changed lines are always flagged with a `+'/`-' marker in the left margin.
Applies to review buffers created after it is set."
  :type '(choice (const :tag "Coloured underline" underline)
                 (const :tag "Coloured background" background)
                 (const :tag "None (margin markers only)" nil))
  :group 'eca-diff-review)

(defcustom eca-diff-review-context-lines 3
  "Lines of context around changes that are not inside a function."
  :type 'integer
  :group 'eca-diff-review)

(defcustom eca-diff-review-function-max-lines 200
  "Functions longer than this are treated as non-functions.
Only the changed lines plus `eca-diff-review-context-lines' are shown for them."
  :type 'integer
  :group 'eca-diff-review)

;;;; Faces

;; None of these set a foreground on the code itself, so syntax highlighting
;; is left alone.  Markers are foreground-only; tokens are an underline
;; (default) or a background, see `eca-diff-review-token-style'.

(defface eca-diff-review-added-marker
  '((((class color) (background light)) :foreground "#1a7f37" :weight bold)
    (((class color) (background dark)) :foreground "#56d364" :weight bold))
  "Face for the `+' margin marker and the \"lines added here\" note."
  :group 'eca-diff-review)

(defface eca-diff-review-removed-marker
  '((((class color) (background light)) :foreground "#cf222e" :weight bold)
    (((class color) (background dark)) :foreground "#ff7b72" :weight bold))
  "Face for the `-' margin marker and the \"lines removed here\" note."
  :group 'eca-diff-review)

;; NB: `defface' does not re-apply its spec when a file is reloaded in a
;; running Emacs, so a face whose look changes needs a new name.

(defface eca-diff-review-added-underline
  '((((class color) (background light)) :underline (:color "#1a7f37" :style line))
    (((class color) (background dark)) :underline (:color "#56d364" :style line)))
  "Face for words that were added (underline style)."
  :group 'eca-diff-review)

(defface eca-diff-review-removed-underline
  '((((class color) (background light)) :underline (:color "#cf222e" :style line))
    (((class color) (background dark)) :underline (:color "#ff7b72" :style line)))
  "Face for words that were removed (underline style)."
  :group 'eca-diff-review)

(defface eca-diff-review-added-token-bg
  '((((class color) (background light)) :background "#b4e8b4")
    (((class color) (background dark)) :background "#2a5a34"))
  "Face for words that were added (background style); also header badge."
  :group 'eca-diff-review)

(defface eca-diff-review-removed-token-bg
  '((((class color) (background light)) :background "#f4b8b8")
    (((class color) (background dark)) :background "#7a3030"))
  "Face for words that were removed (background style); also header badge."
  :group 'eca-diff-review)

;;;; Data structures

(cl-defstruct (eca-diff-review--s (:constructor eca-diff-review--s-create) (:copier nil))
  path old-buf new-buf
  changes                               ; vector of change plists
  o2n n2o                               ; line maps (vectors)
  win created-win prev-buf prev-start prev-point chat-win
  popup-key closing)

;; A change is (:old INFO :new INFO) where INFO is a plist:
;;   :beg :end   0-based inclusive line range (anchor line when :empty)
;;   :empty      non-nil if this side has no lines in the change
;;   :lines      sorted list of the actual changed line numbers
;;   :spans      list of (LINE BYTE-START BYTE-END) changed tokens

(defvar-local eca-diff-review--session nil "The review session this buffer belongs to.")
(defvar-local eca-diff-review--side nil "Either `:old' or `:new'.")
(defvar-local eca-diff-review--line-starts nil "Vector of buffer positions of each line start.")

(defvar eca-diff-review--popup-owner nil
  "The session whose popup is currently shown, or nil.")

(defconst eca-diff-review--popup-buffer " *eca-diff-popup*")

;;;; Parsing ECA's unified diff

(defun eca-diff-review--parse-hunks (diff)
  "Parse unified DIFF into a list of hunk plists.
Each has :old-start :old-count :new-start :new-count :old-lines :new-lines."
  (let (hunks cur old new (rold 0) (rnew 0))
    (cl-flet ((flush ()
                (when cur
                  (push (append cur (list :old-lines (nreverse old)
                                          :new-lines (nreverse new)))
                        hunks)
                  (setq cur nil old nil new nil))))
      (dolist (l (split-string (replace-regexp-in-string "\r\n" "\n" (or diff ""))
                               "\n"))
        (cond
         ((string-match "\\`@@ -\\([0-9]+\\)\\(?:,\\([0-9]+\\)\\)? \\+\\([0-9]+\\)\\(?:,\\([0-9]+\\)\\)? @@" l)
          (flush)
          (let ((os (string-to-number (match-string 1 l)))
                (oc (if (match-string 2 l) (string-to-number (match-string 2 l)) 1))
                (ns (string-to-number (match-string 3 l)))
                (nc (if (match-string 4 l) (string-to-number (match-string 4 l)) 1)))
            (setq cur (list :old-start os :old-count oc :new-start ns :new-count nc)
                  rold oc
                  rnew nc)))
         ((null cur))
         ((string-prefix-p "\\" l))     ; "\ No newline at end of file"
         ((and (<= rold 0) (<= rnew 0))) ; hunk complete; ignore stray lines
         ((string-prefix-p "-" l) (push (substring l 1) old) (cl-decf rold))
         ((string-prefix-p "+" l) (push (substring l 1) new) (cl-decf rnew))
         (t
          (let ((text (if (string-prefix-p " " l) (substring l 1) l)))
            (push text old) (push text new)
            (cl-decf rold) (cl-decf rnew)))))
      (flush))
    (nreverse hunks)))

;;;; Rebuilding whole-file old/new text

(defun eca-diff-review--read-file (path)
  "Return the contents of PATH, or \"\" if it does not exist."
  (if (file-readable-p path)
      (with-temp-buffer
        (insert-file-contents path)
        (buffer-string))
    ""))

(defun eca-diff-review--lines-at-p (vec idx lines)
  "Non-nil if vector VEC holds LINES starting at index IDX."
  (and (>= idx 0)
       (<= (+ idx (length lines)) (length vec))
       (cl-loop for l in lines for i from idx
                always (string= l (aref vec i)))))

(defun eca-diff-review--locate (vec lines expected from)
  "Index >= FROM where LINES occur in VEC, nearest EXPECTED, or nil."
  (let ((n (length lines)) (len (length vec)) best)
    (cond
     ((null lines) (max from (min expected len)))
     ((and (>= expected from) (eca-diff-review--lines-at-p vec expected lines))
      expected)
     (t
      (cl-loop for i from from to (- len n)
               when (and (eca-diff-review--lines-at-p vec i lines)
                         (or (null best)
                             (< (abs (- i expected)) (abs (- best expected)))))
               do (setq best i))
      best))))

(defun eca-diff-review--expected (start count)
  "0-based index for a hunk header START,COUNT."
  (if (zerop count) start (1- start)))

(defun eca-diff-review--detect-state (vec hunks)
  "Return `:old' if VEC (the file on disk) is pre-change, `:new' if post-change."
  (let ((o 0) (n 0) (os 0) (ns 0))
    (dolist (h hunks)
      (let ((ol (plist-get h :old-lines)) (nl (plist-get h :new-lines))
            (oe (eca-diff-review--expected (plist-get h :old-start) (plist-get h :old-count)))
            (ne (eca-diff-review--expected (plist-get h :new-start) (plist-get h :new-count))))
        ;; Empty blocks match everywhere, so they carry no information.
        (when ol
          (when (eca-diff-review--lines-at-p vec oe ol) (cl-incf o))
          (when (eca-diff-review--locate vec ol oe 0) (cl-incf os)))
        (when nl
          (when (eca-diff-review--lines-at-p vec ne nl) (cl-incf n))
          (when (eca-diff-review--locate vec nl ne 0) (cl-incf ns)))))
    (cond ((> o n) :old) ((> n o) :new)
          ((> os ns) :old) ((> ns os) :new)
          (t :old))))

(defun eca-diff-review--reconstruct (disk hunks)
  "Apply HUNKS to DISK text; return (:old TEXT :new TEXT :state S :skipped N)."
  (let* ((vec (vconcat (split-string disk "\n")))
         (state (eca-diff-review--detect-state vec hunks))
         (pos 0) old-out new-out (skipped 0))
    (dolist (h hunks)
      (let* ((ol (plist-get h :old-lines))
             (nl (plist-get h :new-lines))
             (disk-lines (if (eq state :old) ol nl))
             (exp (if (eq state :old)
                      (eca-diff-review--expected (plist-get h :old-start) (plist-get h :old-count))
                    (eca-diff-review--expected (plist-get h :new-start) (plist-get h :new-count))))
             (idx (eca-diff-review--locate vec disk-lines exp pos)))
        (if (null idx)
            (cl-incf skipped)
          (cl-loop for i from pos below idx
                   do (push (aref vec i) old-out) (push (aref vec i) new-out))
          (dolist (l ol) (push l old-out))
          (dolist (l nl) (push l new-out))
          (setq pos (+ idx (length disk-lines))))))
    (cl-loop for i from pos below (length vec)
             do (push (aref vec i) old-out) (push (aref vec i) new-out))
    (when (= skipped (length hunks))
      (user-error "ECA diff no longer matches the file on disk"))
    (list :old (mapconcat #'identity (nreverse old-out) "\n")
          :new (mapconcat #'identity (nreverse new-out) "\n")
          :state state :skipped skipped)))

;;;; difftastic

(defun eca-diff-review--difft (old new path &optional text-mode)
  "Run difftastic on strings OLD and NEW (named after PATH); return parsed JSON.
With TEXT-MODE, force difftastic's plain-text diff."
  (let* ((dir (make-temp-file "eca-diff-" t))
         (base (file-name-nondirectory path))
         (fa (expand-file-name base (expand-file-name "old" dir)))
         (fb (expand-file-name base (expand-file-name "new" dir)))
         (process-environment (cons "DFT_UNSTABLE=yes" process-environment))
         (coding-system-for-write 'utf-8-unix)
         (coding-system-for-read 'utf-8-unix))
    (unless (executable-find eca-diff-review-difft-program)
      (error "Cannot find %s" eca-diff-review-difft-program))
    (unwind-protect
        (progn
          (make-directory (file-name-directory fa) t)
          (make-directory (file-name-directory fb) t)
          (write-region old nil fa nil 'silent)
          (write-region new nil fb nil 'silent)
          (with-temp-buffer
            (let ((rc (apply #'call-process eca-diff-review-difft-program nil
                             (list t nil) nil
                             "--display" "json" "--color" "never"
                             "--syntax-highlight" "off" "--context" "0"
                             (append (when text-mode '("--override" "*:text"))
                                     (list fa fb)))))
              (unless (eq rc 0) (error "difft exited with status %s" rc))
              (goto-char (point-min))
              (json-parse-buffer :object-type 'plist :array-type 'list
                                 :null-object nil :false-object nil))))
      (delete-directory dir t))))

(defun eca-diff-review--vref (vec i)
  "Element I of VEC, clamped to its bounds."
  (aref vec (max 0 (min i (1- (length vec))))))

(defun eca-diff-review--build-maps (aligned n-old n-new)
  "Return (O2N . N2O) line maps built from difftastic's ALIGNED pairs."
  (let ((o2n (make-vector (max 1 n-old) 0))
        (n2o (make-vector (max 1 n-new) 0))
        (lo 0) (ln 0))
    (if (null aligned)
        (progn
          (dotimes (i (length o2n)) (aset o2n i (min i (1- (length n2o)))))
          (dotimes (i (length n2o)) (aset n2o i (min i (1- (length o2n))))))
      (dolist (pair aligned)
        (let ((l (nth 0 pair)) (r (nth 1 pair)))
          (cond
           ((and l r)
            (when (< -1 l (length o2n)) (aset o2n l r))
            (when (< -1 r (length n2o)) (aset n2o r l))
            (setq lo l ln r))
           (l (when (< -1 l (length o2n)) (aset o2n l ln))
              (setq lo l))
           (r (when (< -1 r (length n2o)) (aset n2o r lo))
              (setq ln r))))))
    (cons o2n n2o)))

;;;;; Word-level refinement
;;
;; difftastic is syntax-aware and treats a string literal or comment as a
;; single atom: change one character inside a docstring and the whole string
;; is reported as changed (and unchanged lines of a multi-line string are
;; listed too).  We therefore refine its changed regions with a word diff.

(defun eca-diff-review--byte->char (str byte)
  "Convert difftastic's UTF-8 BYTE offset into a char offset within STR."
  (let ((enc (encode-coding-string str 'utf-8)))
    (if (= (length enc) (length str))
        (min byte (length str))
      (length (decode-coding-string (substring enc 0 (min byte (length enc))) 'utf-8)))))

(defun eca-diff-review--char-spans (str changes)
  "Convert difftastic CHANGES on line STR to a list of (START . END) char offsets."
  (delq nil
        (mapcar (lambda (c)
                  (let ((s (eca-diff-review--byte->char str (plist-get c :start)))
                        (e (eca-diff-review--byte->char str (plist-get c :end))))
                    (and (< s e) (cons s e))))
                changes)))

(defun eca-diff-review--tokenize (str)
  "List of (START . END) for the words and punctuation characters of STR."
  (let ((pos 0) toks)
    (while (string-match "[[:alnum:]_]+\\|[^[:alnum:]_[:space:]]" str pos)
      (push (cons (match-beginning 0) (match-end 0)) toks)
      (setq pos (match-end 0)))
    (nreverse toks)))

(defun eca-diff-review--lcs-unmatched (a b)
  "Return (UNMATCHED-A . UNMATCHED-B): indices not in the LCS of vectors A, B."
  (let* ((n (length a)) (m (length b)) (w (1+ m))
         (tbl (make-vector (* (1+ n) w) 0)))
    (cl-loop for i from (1- n) downto 0
             do (cl-loop for j from (1- m) downto 0
                         do (aset tbl (+ (* i w) j)
                                  (if (string= (aref a i) (aref b j))
                                      (1+ (aref tbl (+ (* (1+ i) w) j 1)))
                                    (max (aref tbl (+ (* (1+ i) w) j))
                                         (aref tbl (+ (* i w) j 1)))))))
    (let ((i 0) (j 0) ua ub)
      (while (and (< i n) (< j m))
        (cond ((string= (aref a i) (aref b j)) (cl-incf i) (cl-incf j))
              ((>= (aref tbl (+ (* (1+ i) w) j)) (aref tbl (+ (* i w) j 1)))
               (push i ua) (cl-incf i))
              (t (push j ub) (cl-incf j))))
      (while (< i n) (push i ua) (cl-incf i))
      (while (< j m) (push j ub) (cl-incf j))
      (cons (nreverse ua) (nreverse ub)))))

(defun eca-diff-review--refine (lstr lspans rstr rspans)
  "Refine paired changed regions to word level.
LSTR/RSTR are the old/new lines and LSPANS/RSPANS difftastic's changed
\(START . END) char ranges on them.  Return (LSPANS . RSPANS)."
  (let* ((lreg (cons (apply #'min (mapcar #'car lspans))
                     (apply #'max (mapcar #'cdr lspans))))
         (rreg (cons (apply #'min (mapcar #'car rspans))
                     (apply #'max (mapcar #'cdr rspans))))
         (ltxt (substring lstr (car lreg) (cdr lreg)))
         (rtxt (substring rstr (car rreg) (cdr rreg))))
    (if (string= ltxt rtxt)
        ;; Same text either side: difftastic only flagged it as part of a
        ;; larger atom (e.g. a string).  Nothing to highlight.
        (cons nil nil)
      (let* ((ltok (vconcat (eca-diff-review--tokenize ltxt)))
             (rtok (vconcat (eca-diff-review--tokenize rtxt)))
             (n (length ltok)) (m (length rtok)))
        (if (or (zerop n) (zerop m) (> (* n m) 90000))
            (cons lspans rspans)
          (let* ((a (vconcat (mapcar (lambda (tk) (substring ltxt (car tk) (cdr tk))) ltok)))
                 (b (vconcat (mapcar (lambda (tk) (substring rtxt (car tk) (cdr tk))) rtok)))
                 (un (eca-diff-review--lcs-unmatched a b)))
            (if (and (null (car un)) (null (cdr un)))
                (cons lspans rspans)    ; whitespace-only difference
              (cons (mapcar (lambda (i) (cons (+ (car lreg) (car (aref ltok i)))
                                              (+ (car lreg) (cdr (aref ltok i)))))
                            (car un))
                    (mapcar (lambda (i) (cons (+ (car rreg) (car (aref rtok i)))
                                              (+ (car rreg) (cdr (aref rtok i)))))
                            (cdr un))))))))))

(defun eca-diff-review--side-info (lines spans o2n-or-n2o other-first)
  "Build an INFO plist from changed LINES and SPANS ((LINE START END)...).
When there are no lines, anchor via map O2N-OR-N2O at OTHER-FIRST."
  (if lines
      (let ((ls (sort (delete-dups (copy-sequence lines)) #'<)))
        (list :beg (car ls) :end (car (last ls)) :empty nil
              :lines ls :spans (nreverse (copy-sequence spans))))
    (let ((a (eca-diff-review--vref o2n-or-n2o other-first)))
      (list :beg a :end a :empty t :lines nil :spans nil))))

(defun eca-diff-review--spans-cover-line-p (spans str)
  "Non-nil if SPANS ((START . END) char ranges) cover all the text of line STR.
Blanks between spans, and around the line's text, do not count as gaps."
  (let ((start (string-match "[^ \t]" str))
        (end (let ((i (length str)))
               (while (and (> i 0) (memq (aref str (1- i)) '(?\s ?\t))) (setq i (1- i)))
               i)))
    (and start spans
         (let ((cur-end nil) (cur-start nil) covered)
           (dolist (s (sort (copy-sequence spans) (lambda (a b) (< (car a) (car b)))))
             (if (and cur-end
                      (string-match-p "\\`[ \t]*\\'" (substring str (min cur-end (length str))
                                                                (min (car s) (length str)))))
                 (setq cur-end (max cur-end (cdr s)))
               (when (and cur-end (<= cur-start start) (>= cur-end end)) (setq covered t))
               (setq cur-start (car s) cur-end (cdr s))))
           (when (and cur-end (<= cur-start start) (>= cur-end end)) (setq covered t))
           covered))))

(defun eca-diff-review--group-rows (rows)
  "Split ROWS into groups whose lines are contiguous on both sides.
difftastic's chunks can span many functions; each separate block of
changed lines should be its own change (own popup, own `n'/`p' stop)."
  (let (groups cur last-l last-r)
    (dolist (row rows)
      (let ((ln (nth 0 row)) (rn (nth 1 row)))
        (when (and cur
                   (or (and ln last-l (> ln (1+ last-l)))
                       (and rn last-r (> rn (1+ last-r)))))
          (push (nreverse cur) groups)
          (setq cur nil))
        (push row cur)
        (when ln (setq last-l ln))
        (when rn (setq last-r rn))))
    (when cur (push (nreverse cur) groups))
    (nreverse groups)))

(defun eca-diff-review--rows->change (rows o2n n2o)
  "Build a change plist from one contiguous group of ROWS."
  (let* (;; Pairs whose text is identical on both sides are only listed
         ;; because they sit inside a larger atom; drop them, unless that
         ;; would drop everything (a pure move).
         (rows (let ((diff-rows (seq-remove (lambda (x) (nth 4 x)) rows)))
                 (or diff-rows rows)))
         old-ls old-sp new-ls new-sp)
    (dolist (row rows)
      (pcase-let ((`(,ln ,rn ,lsp ,rsp ,_) row))
        (when ln (push ln old-ls)
              (dolist (s lsp) (push (list ln (car s) (cdr s)) old-sp)))
        (when rn (push rn new-ls)
              (dolist (s rsp) (push (list rn (car s) (cdr s)) new-sp)))))
    (when (or old-ls new-ls)
      (list :old (eca-diff-review--side-info old-ls old-sp n2o (if new-ls (apply #'min new-ls) 0))
            :new (eca-diff-review--side-info new-ls new-sp o2n (if old-ls (apply #'min old-ls) 0))))))

(defun eca-diff-review--chunk->changes (chunk o2n n2o old-lines new-lines)
  "Convert difftastic CHUNK into a list of change plists (one per block).
OLD-LINES and NEW-LINES are vectors of the texts' lines, used to refine."
  (let ((rows
         (mapcar
          (lambda (e)
            (let* ((l (plist-get e :lhs)) (r (plist-get e :rhs))
                   (ln (and l (plist-get l :line_number)))
                   (rn (and r (plist-get r :line_number)))
                   (lstr (and ln (eca-diff-review--vref old-lines ln)))
                   (rstr (and rn (eca-diff-review--vref new-lines rn)))
                   (lsp (and l (eca-diff-review--char-spans lstr (plist-get l :changes))))
                   (rsp (and r (eca-diff-review--char-spans rstr (plist-get r :changes))))
                   (same (and l r (string= lstr rstr))))
              (when (and lsp rsp (not same))
                (let ((ref (eca-diff-review--refine lstr lsp rstr rsp)))
                  (setq lsp (car ref) rsp (cdr ref))))
              ;; Word emphasis only earns its keep when part of a line
              ;; differs.  Lines that exist on one side only, or that are
              ;; changed from end to end, are already flagged by the margin
              ;; marker; underlining all of them is just noise.
              (unless (and l r)
                (setq lsp nil rsp nil))
              (when (and lstr lsp (eca-diff-review--spans-cover-line-p lsp lstr))
                (setq lsp nil))
              (when (and rstr rsp (eca-diff-review--spans-cover-line-p rsp rstr))
                (setq rsp nil))
              (list ln rn lsp rsp same)))
          chunk)))
    (delq nil (mapcar (lambda (g) (eca-diff-review--rows->change g o2n n2o))
                      (eca-diff-review--group-rows rows)))))

(defun eca-diff-review--analyze (old new path)
  "Diff OLD against NEW; return (CHANGES-VECTOR O2N . N2O)."
  (let* ((json (eca-diff-review--difft old new path))
         (n-old (1+ (cl-count ?\n old)))
         (n-new (1+ (cl-count ?\n new)))
         (old-lines (vconcat (split-string old "\n")))
         (new-lines (vconcat (split-string new "\n"))))
    ;; difftastic ignores whitespace-only/format-only changes structurally;
    ;; retry as plain text so those still show up.
    (when (and (null (plist-get json :chunks))
               (not (string-blank-p old))
               (not (equal old new)))
      (setq json (eca-diff-review--difft old new path t)))
    (let* ((maps (eca-diff-review--build-maps (plist-get json :aligned_lines) n-old n-new))
           (o2n (car maps)) (n2o (cdr maps))
           (changes (apply #'append
                           (mapcar (lambda (ch)
                                     (eca-diff-review--chunk->changes ch o2n n2o old-lines new-lines))
                                   (plist-get json :chunks)))))
      (when (and (null changes) (string-blank-p old) (not (string-blank-p new)))
        ;; New file: everything is an addition.
        (let* ((last (- n-new (if (string-suffix-p "\n" new) 2 1)))
               (ls (number-sequence 0 (max 0 last))))
          (setq changes
                (list (list :old (list :beg 0 :end 0 :empty t :lines nil :spans nil)
                            :new (list :beg 0 :end (max 0 last) :empty nil :lines ls :spans nil))))))
      (cons (vconcat changes) maps))))

;;;; Buffer construction

(defun eca-diff-review--compute-line-starts ()
  "Vector of the start position of every line in the current buffer."
  (save-excursion
    (goto-char (point-min))
    (let (acc)
      (push (point) acc)
      (while (search-forward "\n" nil t) (push (point) acc))
      (vconcat (nreverse acc)))))

(defun eca-diff-review--line-beg (line)
  "Buffer position of the start of 0-based LINE."
  (aref eca-diff-review--line-starts
        (max 0 (min line (1- (length eca-diff-review--line-starts))))))

(defun eca-diff-review--line-end (line)
  "Buffer position of the end of 0-based LINE (excluding the newline)."
  (let ((starts eca-diff-review--line-starts))
    (if (< (1+ line) (length starts))
        (1- (aref starts (1+ line)))
      (point-max))))

(defun eca-diff-review--line-of (pos)
  "0-based line number containing buffer position POS."
  (let ((v eca-diff-review--line-starts) (lo 0) (hi (1- (length eca-diff-review--line-starts))))
    (while (< lo hi)
      (let ((mid (/ (+ lo hi 1) 2)))
        (if (<= (aref v mid) pos) (setq lo mid) (setq hi (1- mid)))))
    lo))

(defun eca-diff-review--token-ranges (spans &optional min-line max-line)
  "Buffer ranges for SPANS ((LINE START END)..., char offsets) in this buffer.
Tokens separated only by blanks on the same line are merged.  When MIN-LINE
and MAX-LINE are given, ignore spans outside that line range."
  (let (ranges)
    (dolist (s spans)
      (pcase-let ((`(,line ,sb ,eb) s))
        (when (and (or (null min-line) (<= min-line line max-line))
                   (< line (length eca-diff-review--line-starts)))
          (let* ((lb (eca-diff-review--line-beg line))
                 (le (eca-diff-review--line-end line))
                 (cs (min le (+ lb sb)))
                 (ce (min le (+ lb eb)))
                 (prev (car ranges)))
            (when (< cs ce)
              (if (and prev (<= (cdr prev) cs) (>= (cdr prev) lb)
                       (string-match-p "\\`[ \t]*\\'"
                                       (buffer-substring-no-properties (cdr prev) cs)))
                  (setcdr prev ce)
                (push (cons cs ce) ranges)))))))
    (nreverse ranges)))

(defconst eca-diff-review--margin-width 2
  "Width of the left margin that holds the `+'/`-' markers.")

(defun eca-diff-review--token-face (old-p)
  "Face for changed words on the old (OLD-P) or new side, per the style option."
  (pcase eca-diff-review-token-style
    ('underline (if old-p 'eca-diff-review-removed-underline 'eca-diff-review-added-underline))
    ('background (if old-p 'eca-diff-review-removed-token-bg 'eca-diff-review-added-token-bg))))

(defun eca-diff-review--margin-marker (old-p)
  "A `before-string' that shows `-' (OLD-P) or `+' in the left margin.
It is a `display' property on a placeholder, so the text and its syntax
highlighting are untouched and the code does not shift."
  (propertize " " 'display
              (list '(margin left-margin)
                    (if old-p
                        (propertize "-" 'face 'eca-diff-review-removed-marker)
                      (propertize "+" 'face 'eca-diff-review-added-marker)))))

(defun eca-diff-review--decorate (side changes)
  "Add margin markers and word emphasis for SIDE to the current buffer."
  (let* ((old-p (eq side :old))
         (tok-face (eca-diff-review--token-face old-p))
         (marker (eca-diff-review--margin-marker old-p))
         (other (if old-p :new :old)))
    (cl-loop
     for c across changes
     do (let ((info (plist-get c side)))
          (if (plist-get info :empty)
              ;; No lines on this side: leave a note at the anchor line.
              (let* ((eol (eca-diff-review--line-end (plist-get info :beg)))
                     (n (length (plist-get (plist-get c other) :lines)))
                     (ov (make-overlay eol eol)))
                (overlay-put ov 'after-string
                             (propertize (format "  %s %d line%s %s here"
                                                 (if old-p "⊕" "⊖") n (if (= n 1) "" "s")
                                                 (if old-p "added" "removed"))
                                         'face (list (if old-p
                                                         'eca-diff-review-added-marker
                                                       'eca-diff-review-removed-marker)
                                                     'italic))))
            (dolist (ln (plist-get info :lines))
              (let* ((p (eca-diff-review--line-beg ln))
                     (ov (make-overlay p p)))
                (overlay-put ov 'before-string marker)))
            (when tok-face
              (dolist (r (eca-diff-review--token-ranges (plist-get info :spans)))
                (let ((ov (make-overlay (car r) (cdr r))))
                  (overlay-put ov 'face tok-face)
                  (overlay-put ov 'priority 10)))))))))

;;;; Folding to changed functions

(defun eca-diff-review--defun-span (line)
  "Return (BEG-LINE . END-LINE) of the function containing LINE, or nil.
Only code buffers have functions; huge ones are ignored too."
  (when (derived-mode-p 'prog-mode)
    (condition-case nil
        (save-excursion
          (goto-char (eca-diff-review--line-end line))
          (when (beginning-of-defun)
            (let ((bod (point)))
              (end-of-defun)
              (let ((eod (point)))
                (when (and (> eod (eca-diff-review--line-beg line))
                           (<= bod (eca-diff-review--line-end line)))
                  (let ((span (cons (eca-diff-review--line-of bod)
                                    (eca-diff-review--line-of (max bod (1- eod))))))
                    (when (<= (- (cdr span) (car span)) eca-diff-review-function-max-lines)
                      span)))))))
      (error nil))))

(defun eca-diff-review--visible-ranges (side changes)
  "Sorted, merged (BEG-LINE . END-LINE) ranges to keep visible for SIDE."
  (let* ((phantom (= (eca-diff-review--line-beg (1- (length eca-diff-review--line-starts)))
                     (point-max)))
         (last (max 0 (- (length eca-diff-review--line-starts) (if phantom 2 1))))
         (ctx eca-diff-review-context-lines)
         ranges merged)
    (cl-loop for c across changes
             do (let* ((info (plist-get c side))
                       (b (plist-get info :beg))
                       (e (plist-get info :end))
                       (bs (eca-diff-review--defun-span b))
                       (es (if (= b e) bs (eca-diff-review--defun-span e)))
                       (start (if bs (car bs) (max 0 (- b ctx))))
                       (end (if es (cdr es) (min last (+ e ctx)))))
                  (push (cons start (max start end)) ranges)))
    (dolist (r (sort ranges (lambda (a b) (< (car a) (car b)))))
      (if (and merged (<= (car r) (1+ (cdar merged))))
          (setcdr (car merged) (max (cdar merged) (cdr r)))
        (push (cons (car r) (cdr r)) merged)))
    (cons last (nreverse merged))))

(defun eca-diff-review--apply-folding (side changes)
  "(Re)apply or remove folding of unchanged code for SIDE in this buffer."
  (remove-overlays (point-min) (point-max) 'eca-diff-review-hide t)
  (when (and eca-diff-review-functions-only (> (length changes) 0))
    (let* ((vr (eca-diff-review--visible-ranges side changes))
           (last (car vr))
           (pos 0)
           gaps)
      (dolist (r (cdr vr))
        (when (> (car r) pos) (push (cons pos (1- (car r))) gaps))
        (setq pos (1+ (cdr r))))
      (when (<= pos last) (push (cons pos last) gaps))
      (dolist (g gaps)
        (let ((n (1+ (- (cdr g) (car g)))))
          ;; Hiding a single line to show a placeholder gains nothing.
          (when (> n 1)
            (let ((ov (make-overlay (eca-diff-review--line-beg (car g))
                                    (if (>= (cdr g) last)
                                        (point-max)
                                      (eca-diff-review--line-beg (1+ (cdr g)))))))
              (overlay-put ov 'eca-diff-review-hide t)
              (overlay-put ov 'display
                           (propertize (format "   ⋯ %d unchanged line%s ⋯\n" n (if (= n 1) "" "s"))
                                       'face '(shadow italic))))))))))

(defun eca-diff-review--visible-pos (pos)
  "POS, moved past any folded region it falls inside."
  (let ((ov (cl-find-if (lambda (o) (overlay-get o 'eca-diff-review-hide))
                        (overlays-at pos))))
    (if ov (min (overlay-end ov) (point-max)) pos)))

(defun eca-diff-review--header (s side)
  "Header line for session S showing SIDE."
  (let ((n (length (eca-diff-review--s-changes s))))
    (list " "
          (propertize "ECA diff" 'face 'bold) " "
          (replace-regexp-in-string "%" "%%" (file-name-nondirectory (eca-diff-review--s-path s))) "  "
          (if (eq side :old)
              (propertize " OLD (before) " 'face 'eca-diff-review-removed-token-bg)
            (propertize " NEW (after) " 'face 'eca-diff-review-added-token-bg))
          (format "  %d change%s  " n (if (= n 1) "" "s"))
          (propertize (if eca-diff-review-functions-only "[changed functions]" "[whole file]")
                      'face 'italic)
          "   "
          (propertize "n/p: next/prev  t: old/new  f: functions/file  click/s: popup  q: quit"
                      'face 'shadow))))

(defun eca-diff-review--make-buffer (side text s)
  "Create the review buffer for SIDE showing TEXT, part of session S."
  (let* ((path (eca-diff-review--s-path s))
         (buf (generate-new-buffer
               (format "*eca-diff %s: %s*" (if (eq side :old) "old" "new")
                       (file-name-nondirectory path)))))
    (with-current-buffer buf
      (insert text)
      ;; Pick the major mode for PATH without running its (heavy) hooks:
      ;; no LSP, flycheck, etc. in a throwaway snapshot buffer.
      (let ((buffer-file-name path))
        (delay-mode-hooks (set-auto-mode)))
      (setq default-directory (file-name-directory path))
      ;; Room for the `+'/`-' markers; applied when the buffer is displayed.
      (setq-local left-margin-width eca-diff-review--margin-width)
      (font-lock-mode 1)
      (font-lock-ensure)
      (setq eca-diff-review--line-starts (eca-diff-review--compute-line-starts))
      (eca-diff-review--decorate side (eca-diff-review--s-changes s))
      (eca-diff-review--apply-folding side (eca-diff-review--s-changes s))
      (setq buffer-read-only t)
      (set-buffer-modified-p nil)
      (setq-local eca-diff-review--session s
                  eca-diff-review--side side
                  header-line-format (eca-diff-review--header s side))
      ;; We skipped the mode hooks, which is where evil gets initialised.
      (when (bound-and-true-p evil-mode) (evil-initialize))
      (eca-diff-review-mode 1))
    buf))

;;;; Navigation

(defun eca-diff-review--info (c) (plist-get c eca-diff-review--side))

(defun eca-diff-review--change-at (line)
  "Index of the change covering LINE in this buffer's side, or nil."
  (let (hit empty-hit)
    (cl-loop for c across (eca-diff-review--s-changes eca-diff-review--session) for i from 0
             do (let ((info (eca-diff-review--info c)))
                  (when (<= (plist-get info :beg) line (plist-get info :end))
                    (if (plist-get info :empty)
                        (unless empty-hit (setq empty-hit i))
                      (unless hit (setq hit i))))))
    (or hit empty-hit)))

(defun eca-diff-review--goto-change (idx)
  "Move point to the start of change IDX and position the window."
  (let ((info (eca-diff-review--info (aref (eca-diff-review--s-changes eca-diff-review--session) idx))))
    (goto-char (eca-diff-review--line-beg (plist-get info :beg)))
    (when (get-buffer-window (current-buffer))
      (recenter (max 2 (/ (window-body-height) 4))))
    (eca-diff-review--popup-update-soon)))

(defun eca-diff-review-next-change ()
  "Go to the next change."
  (interactive)
  (let* ((line (eca-diff-review--line-of (point)))
         (found (cl-loop for c across (eca-diff-review--s-changes eca-diff-review--session)
                         for i from 0
                         when (> (plist-get (eca-diff-review--info c) :beg) line)
                         return i)))
    (if found (eca-diff-review--goto-change found) (user-error "No more changes"))))

(defun eca-diff-review-prev-change ()
  "Go to the previous change."
  (interactive)
  (let ((line (eca-diff-review--line-of (point))) found)
    (cl-loop for c across (eca-diff-review--s-changes eca-diff-review--session) for i from 0
             when (< (plist-get (eca-diff-review--info c) :beg) line)
             do (setq found i))
    (if found (eca-diff-review--goto-change found) (user-error "No previous change"))))

(defun eca-diff-review-toggle-view ()
  "Switch between the OLD and NEW version, keeping the position."
  (interactive)
  (let* ((s eca-diff-review--session)
         (from eca-diff-review--side)
         (to (if (eq from :old) :new :old))
         (map (if (eq from :old) (eca-diff-review--s-o2n s) (eca-diff-review--s-n2o s)))
         (win (selected-window))
         (line (eca-diff-review--line-of (point)))
         (col (- (point) (eca-diff-review--line-beg line)))
         (top (eca-diff-review--line-of (window-start win)))
         (tline (eca-diff-review--vref map line))
         (ttop (eca-diff-review--vref map top))
         (target (if (eq to :old) (eca-diff-review--s-old-buf s) (eca-diff-review--s-new-buf s))))
    (eca-diff-review--popup-hide)
    (set-window-buffer win target)
    (with-current-buffer target
      (let* ((lb (eca-diff-review--line-beg tline))
             (pt (eca-diff-review--visible-pos
                  (min (+ lb col) (eca-diff-review--line-end tline)))))
        (set-window-start win (eca-diff-review--line-beg ttop) t)
        (set-window-point win pt)
        (goto-char pt)
        (eca-diff-review--popup-update-soon)))
    (message "Showing the %s version" (if (eq to :old) "OLD (before)" "NEW (after)"))))

;;;; Popup

(defun eca-diff-review--popup-hide ()
  "Hide the popup and forget what it was showing."
  (when eca-diff-review--popup-owner
    (setf (eca-diff-review--s-popup-key eca-diff-review--popup-owner) nil)
    (setq eca-diff-review--popup-owner nil))
  (when (fboundp 'posframe-hide)
    (posframe-hide eca-diff-review--popup-buffer)))

(defun eca-diff-review--popup-string (idx)
  "Text for the popup: the other version of change IDX."
  (let* ((s eca-diff-review--session)
         (oside (if (eq eca-diff-review--side :old) :new :old))
         (obuf (if (eq oside :old) (eca-diff-review--s-old-buf s) (eca-diff-review--s-new-buf s)))
         (c (aref (eca-diff-review--s-changes s) idx))
         (oinfo (plist-get c oside))
         (limit eca-diff-review-popup-max-lines))
    (if (plist-get oinfo :empty)
        ;; Nothing on the other side: say so, so it doesn't look broken.
        (let ((n (length (plist-get (plist-get c eca-diff-review--side) :lines)))
              (old-p (eq oside :old)))
          (propertize (format " %s · nothing here (%d line%s %s) "
                              (if old-p "◂ original" "▸ proposed")
                              n (if (= n 1) "" "s") (if old-p "added" "removed"))
                      'face '(italic shadow)))
      (with-current-buffer obuf
	(let* ((b (plist-get oinfo :beg))
               (e (plist-get oinfo :end))
               (cut (> (1+ (- e b)) limit))
               (e2 (if cut (+ b limit -1) e))
               (start (eca-diff-review--line-beg b))
               (end (eca-diff-review--line-end e2))
               (str (buffer-substring start end))
               (old-p (eq oside :old))
               (tf (eca-diff-review--token-face old-p))
               (mf (if old-p 'eca-diff-review-removed-marker 'eca-diff-review-added-marker))
               (changed (plist-get oinfo :lines))
               (ln b))
          (when tf
            (dolist (r (eca-diff-review--token-ranges (plist-get oinfo :spans) b e2))
              (add-face-text-property (- (car r) start) (- (cdr r) start) tf nil str)))
          (let ((title (propertize
			(format " %s · line%s %s "
				(if old-p "◂ original" "▸ proposed")
				(if (= b e) "" "s")
				(if (= b e) (1+ b) (format "%d–%d" (1+ b) (1+ e))))
			'face '(bold shadow))))
            (concat title "\n"
                    (mapconcat
                     (lambda (l)
                       (prog1
                           ;; Same marker column as the margin in the buffer.
                           (concat (propertize (cond ((not (memq ln changed)) " ")
                                                     (old-p "-")
                                                     (t "+"))
                                               'face mf)
                                   " " l)
			 (cl-incf ln)))
                     (split-string str "\n") "\n")
                    (when cut
                      (propertize (format "\n … %d more line%s"
                                          (- e e2) (if (= (- e e2) 1) "" "s"))
                                  'face 'shadow)))))))))

(defun eca-diff-review--poshandler (info)
  "Posframe position handler: just below the change, aligned per option.
INFO is posframe's position info plist."
  (let* ((base (posframe-poshandler-point-bottom-left-corner info))
         (wl (plist-get info :parent-window-left))
         (ww (plist-get info :parent-window-width))
         (pw (or (plist-get info :posframe-width) 0))
         (xmax (plist-get info :parent-frame-width)))
    (if (eq eca-diff-review-popup-align 'right)
        (cons (max wl (min (- (+ wl ww) pw) (- xmax pw))) (cdr base))
      (cons (max wl (car base)) (cdr base)))))

(defun eca-diff-review--popup-show (idx)
  "Show the popup for change IDX, attached below the change."
  (require 'posframe)
  (let* ((s eca-diff-review--session)
         (c (aref (eca-diff-review--s-changes s) idx))
         (info (eca-diff-review--info c))
         (end-pos (eca-diff-review--line-beg (plist-get info :end)))
         ;; Attach below the end of the block; if the block runs off the
         ;; bottom of the window, use the last visible line of it instead.
         (pos (if (pos-visible-in-window-p end-pos)
                  end-pos
                (eca-diff-review--line-beg
                 (eca-diff-review--line-of (max (point-min) (1- (window-end nil t))))))))
    (if (not (pos-visible-in-window-p pos))
        (when (fboundp 'posframe-hide) (posframe-hide eca-diff-review--popup-buffer))
      (setq eca-diff-review--popup-owner s)
      (posframe-show eca-diff-review--popup-buffer
                     :string (eca-diff-review--popup-string idx)
                     :position pos
                     :poshandler #'eca-diff-review--poshandler
                     :max-width (max 20 (- (window-body-width) 2))
                     :lines-truncate t
                     ;; The border colour says which version this is.
                     :internal-border-width 2
                     :internal-border-color
                     (face-foreground (if (eq eca-diff-review--side :old)
                                          'eca-diff-review-added-marker
                                        'eca-diff-review-removed-marker)
                                      nil t)
                     :foreground-color (face-foreground 'default nil t)
                     :background-color (face-background 'default nil t)
                     :accept-focus nil))))

(defun eca-diff-review--popup-update ()
  "Show/hide/refresh the popup for the change at point."
  (if (not eca-diff-review-popup)
      (when eca-diff-review--popup-owner (eca-diff-review--popup-hide))
    (let* ((idx (eca-diff-review--change-at (eca-diff-review--line-of (point))))
           (s eca-diff-review--session)
           (key (and idx (list idx eca-diff-review--side (window-start) (window-width)
                               (window-vscroll nil t)))))
      (cond
       ((null key) (when eca-diff-review--popup-owner (eca-diff-review--popup-hide)))
       ((equal key (eca-diff-review--s-popup-key s)))
       (t (setf (eca-diff-review--s-popup-key s) key)
          (eca-diff-review--popup-show idx))))))

;; The popup is deliberately NOT re-placed on every command.  Doing that
;; (and the redisplay it forces) on each tick of a two-finger scroll makes
;; scrolling jittery.  It is shown on a click, on `n'/`p'/`t', or with `s';
;; after that it only ever gets hidden.

(defvar eca-diff-review--popup-timer nil
  "Pending idle timer for `eca-diff-review--popup-update-soon'.")

(defun eca-diff-review--click-p ()
  "Non-nil if the current command was triggered by a mouse click."
  (and last-command-event
       (memq (event-basic-type last-command-event) '(mouse-1 mouse-2 mouse-3))
       t))

(defun eca-diff-review--popup-validate ()
  "Hide the shown popup if the window scrolled or point left its change."
  (let* ((s eca-diff-review--popup-owner)
         (key (and s (eca-diff-review--s-popup-key s))))
    (when s
      (unless (and key
                   (eq (nth 1 key) eca-diff-review--side)
                   (equal (nth 2 key) (window-start))
                   (equal (nth 4 key) (window-vscroll nil t))
                   (eq (nth 0 key) (eca-diff-review--change-at (eca-diff-review--line-of (point)))))
        (eca-diff-review--popup-hide)))))

(defun eca-diff-review--popup-update-soon ()
  "Refresh the popup once redisplay has settled (after navigation commands)."
  (when (and eca-diff-review-popup (display-graphic-p))
    (when (timerp eca-diff-review--popup-timer) (cancel-timer eca-diff-review--popup-timer))
    (let ((buf (current-buffer)))
      (setq eca-diff-review--popup-timer
            (run-with-idle-timer
             0.05 nil
             (lambda ()
               (when (and (buffer-live-p buf)
                          (eq buf (window-buffer (selected-window))))
                 (with-current-buffer buf
                   (condition-case err
                       (progn (setf (eca-diff-review--s-popup-key eca-diff-review--session) nil)
                              (eca-diff-review--popup-update))
                     (error (message "ECA diff popup error: %s"
                                     (error-message-string err))))))))))))

(defun eca-diff-review-show-popup ()
  "Show the popup for the change at point."
  (interactive)
  (unless eca-diff-review-popup (setq eca-diff-review-popup t))
  (setf (eca-diff-review--s-popup-key eca-diff-review--session) nil)
  (eca-diff-review--popup-update)
  (unless eca-diff-review--popup-owner (message "No popup for the text at point")))

(defun eca-diff-review--post-command ()
  "Global `post-command-hook': show on click, hide when the view moves.
Errors are reported, not propagated: Emacs would otherwise silently drop
this function from the hook, killing every later popup."
  (condition-case err
      (cond
       ((and (bound-and-true-p eca-diff-review-mode)
             (eq (current-buffer) (window-buffer (selected-window)))
             (display-graphic-p))
        (cond ((eca-diff-review--click-p) (eca-diff-review--popup-update))
              (eca-diff-review--popup-owner (eca-diff-review--popup-validate))))
       (eca-diff-review--popup-owner (eca-diff-review--popup-hide)))
    (error (message "ECA diff popup error: %s" (error-message-string err)))))

(defun eca-diff-review-toggle-functions-only ()
  "Toggle between showing only changed functions and the whole file."
  (interactive)
  (setq eca-diff-review-functions-only (not eca-diff-review-functions-only))
  (let ((s eca-diff-review--session))
    (dolist (b (list (eca-diff-review--s-old-buf s) (eca-diff-review--s-new-buf s)))
      (with-current-buffer b
        (eca-diff-review--apply-folding eca-diff-review--side (eca-diff-review--s-changes s))
        (setq header-line-format (eca-diff-review--header s eca-diff-review--side)))))
  (goto-char (eca-diff-review--visible-pos (point)))
  (message "Showing %s" (if eca-diff-review-functions-only "changed functions only" "the whole file")))

(defun eca-diff-review-toggle-popup ()
  "Toggle the popup showing the other version."
  (interactive)
  (setq eca-diff-review-popup (not eca-diff-review-popup))
  (eca-diff-review--popup-hide)
  (message "ECA diff popup %s" (if eca-diff-review-popup "on" "off")))

;;;; Minor mode, quitting

(defvar eca-diff-review-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map "n" #'eca-diff-review-next-change)
    (define-key map "p" #'eca-diff-review-prev-change)
    (define-key map "t" #'eca-diff-review-toggle-view)
    (define-key map "s" #'eca-diff-review-show-popup)
    (define-key map "P" #'eca-diff-review-toggle-popup)
    (define-key map "f" #'eca-diff-review-toggle-functions-only)
    (define-key map "q" #'eca-diff-review-quit)
    map))

(define-minor-mode eca-diff-review-mode
  "Minor mode for ECA whole-file diff review buffers."
  :lighter " ECA-Δ"
  :keymap eca-diff-review-mode-map
  (if eca-diff-review-mode
      (progn
        (add-hook 'kill-buffer-hook #'eca-diff-review--on-kill nil t)
        (when (bound-and-true-p evil-local-mode) (evil-normalize-keymaps)))
    (remove-hook 'kill-buffer-hook #'eca-diff-review--on-kill t)))

(with-eval-after-load 'evil
  ;; Minor-mode maps lose to evil's state maps, so bind per state as well.
  (evil-define-key* '(normal motion) eca-diff-review-mode-map
		    "n" #'eca-diff-review-next-change
		    "p" #'eca-diff-review-prev-change
		    "t" #'eca-diff-review-toggle-view
		    "s" #'eca-diff-review-show-popup
		    "P" #'eca-diff-review-toggle-popup
		    "f" #'eca-diff-review-toggle-functions-only
		    "q" #'eca-diff-review-quit))

(defun eca-diff-review--on-kill ()
  "When one review buffer is killed, tidy up its sibling."
  (let ((s eca-diff-review--session))
    (when (and s (not (eca-diff-review--s-closing s)))
      (setf (eca-diff-review--s-closing s) t)
      (eca-diff-review--popup-hide)
      (dolist (b (list (eca-diff-review--s-old-buf s) (eca-diff-review--s-new-buf s)))
        (when (and (buffer-live-p b) (not (eq b (current-buffer))))
          (kill-buffer b))))))

(defun eca-diff-review-quit ()
  "Close the review, restoring the window as it was."
  (interactive)
  (let* ((s eca-diff-review--session)
         (win (selected-window))
         (chat-win (eca-diff-review--s-chat-win s)))
    (setf (eca-diff-review--s-closing s) t)
    (eca-diff-review--popup-hide)
    (when (window-live-p win)
      (cond
       ((and (eca-diff-review--s-created-win s) (not (one-window-p t)))
        (delete-window win))
       ((buffer-live-p (eca-diff-review--s-prev-buf s))
        (set-window-buffer win (eca-diff-review--s-prev-buf s))
        (set-window-start win (eca-diff-review--s-prev-start s) t)
        (set-window-point win (eca-diff-review--s-prev-point s)))))
    (dolist (b (list (eca-diff-review--s-old-buf s) (eca-diff-review--s-new-buf s)))
      (when (buffer-live-p b) (kill-buffer b)))
    (unless (cl-some (lambda (b) (buffer-local-value 'eca-diff-review-mode b)) (buffer-list))
      (remove-hook 'post-command-hook #'eca-diff-review--post-command))
    (when (window-live-p chat-win) (select-window chat-win))))

;;;; Entry point

(defun eca-diff-review--display (s buf)
  "Show BUF in some window other than the selected one; record state in S."
  (let* ((sel (selected-window))
         (cands (seq-filter
                 (lambda (w)
                   (and (not (eq w sel))
                        (not (window-parameter w 'window-side))
                        (not (window-dedicated-p w))))
                 (window-list (selected-frame) 'never)))
         (win (car (sort cands (lambda (a b) (> (window-use-time a) (window-use-time b))))))
         created)
    (unless win
      (setq win (condition-case nil
                    (split-window sel nil 'right)
                  (error (split-window (window-main-window) nil 'right)))
            created t))
    (setf (eca-diff-review--s-prev-buf s) (window-buffer win)
          (eca-diff-review--s-prev-start s) (window-start win)
          (eca-diff-review--s-prev-point s) (window-point win)
          (eca-diff-review--s-win s) win
          (eca-diff-review--s-created-win s) created
          (eca-diff-review--s-chat-win s) sel)
    (set-window-buffer win buf)
    (select-window win)))

;;;###autoload
(defun eca-diff-review (path diff &optional chat-buf)
  "Review ECA's unified DIFF for PATH as a whole file in another window.
CHAT-BUF is the chat buffer the request came from (currently unused)."
  (ignore chat-buf)
  (let* ((hunks (or (eca-diff-review--parse-hunks diff)
                    (user-error "ECA diff has no hunks")))
         (rec (eca-diff-review--reconstruct (eca-diff-review--read-file path) hunks))
         (old (plist-get rec :old))
         (new (plist-get rec :new))
         (analysis (eca-diff-review--analyze old new path))
         (s (eca-diff-review--s-create :path path
                                       :changes (car analysis)
                                       :o2n (cadr analysis)
                                       :n2o (cddr analysis))))
    (setf (eca-diff-review--s-old-buf s) (eca-diff-review--make-buffer :old old s)
          (eca-diff-review--s-new-buf s) (eca-diff-review--make-buffer :new new s))
    (let* ((side eca-diff-review-initial-view)
           (buf (if (eq side :old) (eca-diff-review--s-old-buf s) (eca-diff-review--s-new-buf s))))
      (eca-diff-review--display s buf)
      (with-current-buffer buf
        (if (> (length (eca-diff-review--s-changes s)) 0)
            (eca-diff-review--goto-change 0)
          (goto-char (point-min))))
      (add-hook 'post-command-hook #'eca-diff-review--post-command)
      (when (> (plist-get rec :skipped) 0)
        (message "ECA diff: %d hunk(s) no longer match the file and were skipped"
                 (plist-get rec :skipped)))
      (when (zerop (length (eca-diff-review--s-changes s)))
        (message "difftastic found no changes (whitespace only?)")))))

(defun eca-diff-review--around-show-diff (orig path diff)
  "Around advice for `eca-chat--show-diff' (ORIG) with PATH and DIFF."
  (if (not eca-diff-review-enabled)
      (funcall orig path diff)
    (condition-case err
        (eca-diff-review path diff (current-buffer))
      (error
       (message "ECA diff review failed (%s); using the stock viewer"
                (error-message-string err))
       (funcall orig path diff)))))

(advice-add 'eca-chat--show-diff :around #'eca-diff-review--around-show-diff)

(provide 'eca-diff-review)
;;; eca-diff-review.el ends here
