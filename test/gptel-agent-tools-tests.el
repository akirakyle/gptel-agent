;;; gptel-agent-tools-tests.el --- Tests for gptel-agent tools  -*- lexical-binding: t; -*-

;; Copyright (C) 2025  Karthik Chikmagalur

;; This program is free software; you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;;; Commentary:

;; ERT suites over the pure-Elisp filesystem/system tools in
;; gptel-agent-tools.el.  No LLM backend is required: each test drives a
;; tool function directly and asserts on its return value and on the bytes
;; it writes to disk.
;;
;; Run with test/run.sh, or:
;;
;;   <emacs> --batch -L <gptel> -L <gptel-agent> \
;;     -l test/gptel-agent-tools-tests.el \
;;     -f ert-run-tests-batch-and-exit

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'gptel-agent-tools)

;; Owned by gptel-agent.el, which the suite deliberately does not load.  The
;; forward declaration in gptel-agent-tools.el is value-less, so it marks the
;; symbol special only within THAT file; without this one the delegation tests
;; below would `let'-bind it lexically and the tools would read a void global.
(defvar gptel-agent--agents)

;;;; Fixtures

(defmacro gptel-agent-tools-tests--in-temp-dir (&rest body)
  "Run BODY with `default-directory' bound to a fresh temp dir.
The directory (also bound to `dir') is deleted afterward.
`temporary-file-directory' is rebound into it so any spill files the
tools create are cleaned up too."
  (declare (indent 0))
  `(let* ((dir (file-name-as-directory (make-temp-file "gptel-agent-test" t)))
          (default-directory dir)
          (temporary-file-directory dir))
     (unwind-protect (progn ,@body)
       (delete-directory dir t))))

(defun gptel-agent-tools-tests--write (name content)
  "Write CONTENT to file NAME under `default-directory'.  Return its path."
  (let ((path (expand-file-name name default-directory)))
    (with-temp-buffer
      (insert content)
      (write-region nil nil path nil 'silent))
    path))

(defun gptel-agent-tools-tests--slurp (path)
  "Return the literal byte contents of file at PATH."
  (with-temp-buffer
    (insert-file-contents-literally path)
    (buffer-string)))

(defun gptel-agent-tools-tests--pump-timers ()
  "Fire any due timers in `timer-list'.
Stock Emacs services timers inside `accept-process-output', but
guilemacs's batch loop does not, so the tests pump them explicitly.  A
no-op on stock Emacs (due timers will already have been removed)."
  (let ((now (current-time)))
    (dolist (timer (copy-sequence timer-list))
      (when (and (timerp timer)
                 (not (time-less-p now (timer--time timer))))
        (ignore-errors (timer-event-handler timer))))))

(defun gptel-agent-tools-tests--await (start-fn &optional max-secs)
  "Run async tool START-FN and return the value it passes to its callback.
START-FN is called with a single argument, the callback.  Pumps the
event loop (and any due timers) until the callback fires or MAX-SECS
\(default 15) elapses.  Signals if it never fires."
  (let ((done nil) (result nil) (max-secs (or max-secs 15)))
    (funcall start-fn (lambda (out) (setq result out done t)))
    (let ((deadline (+ (float-time) max-secs)))
      (while (and (not done) (< (float-time) deadline))
        (accept-process-output nil 0.1)
        (gptel-agent-tools-tests--pump-timers)))
    (unless done (error "Async tool callback never fired"))
    result))

;;;; Write

(ert-deftest gptel-agent-tools-write-file-basic ()
  (gptel-agent-tools-tests--in-temp-dir
    (gptel-agent--write-file dir "new.txt" "hello\nworld\n")
    (should (equal (gptel-agent-tools-tests--slurp (expand-file-name "new.txt" dir))
                   "hello\nworld\n"))))

(ert-deftest gptel-agent-tools-write-file-rejects-non-string ()
  (gptel-agent-tools-tests--in-temp-dir
    (should-error (gptel-agent--write-file dir "x.txt" 42))))

;;;; Read

;; Issue #7: Read output is line-numbered (cat -n style).
(ert-deftest gptel-agent-tools-read-whole-file ()
  (gptel-agent-tools-tests--in-temp-dir
    (let ((p (gptel-agent-tools-tests--write "a.txt" "l1\nl2\nl3\n")))
      (should (equal (gptel-agent--read-file-lines p nil nil)
                     "1\tl1\n2\tl2\n3\tl3\n")))))

(ert-deftest gptel-agent-tools-read-line-range ()
  (gptel-agent-tools-tests--in-temp-dir
    (let ((p (gptel-agent-tools-tests--write "a.txt" "l1\nl2\nl3\nl4\nl5\n")))
      ;; Inclusive on both ends: lines 2..4, numbered from 2.
      (should (equal (gptel-agent--read-file-lines p 2 4)
                     "2\tl2\n3\tl3\n4\tl4\n")))))

;; Issue #2: offset/limit aliases for start_line/end_line.
(ert-deftest gptel-agent-tools-read-offset-limit ()
  (gptel-agent-tools-tests--in-temp-dir
    (let ((p (gptel-agent-tools-tests--write "a.txt" "l1\nl2\nl3\nl4\nl5\n")))
      ;; offset 2, limit 2 -> lines 2 and 3.
      (should (equal (gptel-agent--read-file-lines p nil nil 2 2)
                     "2\tl2\n3\tl3\n")))))

(ert-deftest gptel-agent-tools-read-start-to-eof ()
  (gptel-agent-tools-tests--in-temp-dir
    (let ((p (gptel-agent-tools-tests--write "a.txt" "l1\nl2\nl3\n")))
      ;; start_line given, end_line omitted -> to EOF.
      (should (equal (gptel-agent--read-file-lines p 2 nil)
                     "2\tl2\n3\tl3\n")))))

(ert-deftest gptel-agent-tools-number-lines-width ()
  ;; Right-aligned numbers when the count crosses a digit boundary.
  (let ((text (mapconcat (lambda (i) (format "x%d" i)) (number-sequence 1 11) "\n")))
    (should (equal (gptel-agent--number-lines text 1)
                   (concat " 1\tx1\n 2\tx2\n 3\tx3\n 4\tx4\n 5\tx5\n 6\tx6\n"
                           " 7\tx7\n 8\tx8\n 9\tx9\n10\tx10\n11\tx11")))))

(ert-deftest gptel-agent-tools-read-too-large-rejected ()
  (gptel-agent-tools-tests--in-temp-dir
    (let ((gptel-agent-read-file-size-threshold 0) ;reject any non-empty file
          (p (gptel-agent-tools-tests--write "big.txt" "data\n")))
      (should-error (gptel-agent--read-file-lines p nil nil)))))

(ert-deftest gptel-agent-tools-read-directory-rejected ()
  (gptel-agent-tools-tests--in-temp-dir
    (should-error (gptel-agent--read-file-lines dir nil nil))))

;;;; Insert

(ert-deftest gptel-agent-tools-insert-at-start ()
  (gptel-agent-tools-tests--in-temp-dir
    (let ((p (gptel-agent-tools-tests--write "a.txt" "l1\nl2\n")))
      (gptel-agent--insert-in-file p 0 "top\n")
      (should (equal (gptel-agent-tools-tests--slurp p) "top\nl1\nl2\n")))))

(ert-deftest gptel-agent-tools-insert-at-end ()
  (gptel-agent-tools-tests--in-temp-dir
    (let ((p (gptel-agent-tools-tests--write "a.txt" "l1\nl2\n")))
      (gptel-agent--insert-in-file p -1 "bottom")
      (should (equal (gptel-agent-tools-tests--slurp p) "l1\nl2\nbottom")))))

;;;; Edit (string-replacement mode)

(ert-deftest gptel-agent-tools-edit-string-basic ()
  (gptel-agent-tools-tests--in-temp-dir
    (let ((p (gptel-agent-tools-tests--write "a.txt" "foo bar baz\n")))
      (gptel-agent--edit-files p "bar" "QUX")
      (should (equal (gptel-agent-tools-tests--slurp p) "foo QUX baz\n")))))

(ert-deftest gptel-agent-tools-edit-string-ambiguous-errors ()
  (gptel-agent-tools-tests--in-temp-dir
    (let ((p (gptel-agent-tools-tests--write "a.txt" "dup dup\n")))
      (should-error (gptel-agent--edit-files p "dup" "X")))))

(ert-deftest gptel-agent-tools-edit-string-not-found-errors ()
  (gptel-agent-tools-tests--in-temp-dir
    (let ((p (gptel-agent-tools-tests--write "a.txt" "abc\n")))
      (should-error (gptel-agent--edit-files p "missing" "X")))))

(ert-deftest gptel-agent-tools-edit-string-multiline ()
  (gptel-agent-tools-tests--in-temp-dir
    (let ((p (gptel-agent-tools-tests--write "a.txt" "start\nMARK\nend\n")))
      (gptel-agent--edit-files p "MARK" "line1\nline2")
      (should (equal (gptel-agent-tools-tests--slurp p)
                     "start\nline1\nline2\nend\n")))))

;; Issue #3: backslash sequences must round-trip byte-identically.  Before the
;; fix, `replace-match' interpreted \1 \& \\ in the replacement and corrupted
;; the file even though the call "succeeded".
(ert-deftest gptel-agent-tools-edit-backslash-roundtrip ()
  (gptel-agent-tools-tests--in-temp-dir
    (let* ((new "before \\1 \\& \\\\ \\n end") ;literal: before \1 \& \\ \n end
           (p (gptel-agent-tools-tests--write "a.txt" "REPLACE_ME\n")))
      (gptel-agent--edit-files p "REPLACE_ME" new)
      (should (equal (gptel-agent-tools-tests--slurp p) (concat new "\n"))))))

(ert-deftest gptel-agent-tools-edit-backslash-windows-path ()
  (gptel-agent-tools-tests--in-temp-dir
    (let* ((new "C:\\Users\\foo\\bar")
           (p (gptel-agent-tools-tests--write "a.txt" "PATH\n")))
      (gptel-agent--edit-files p "PATH" new)
      (should (equal (gptel-agent-tools-tests--slurp p) (concat new "\n"))))))

;; Issue #2: replace_all replaces every occurrence instead of erroring.
(ert-deftest gptel-agent-tools-edit-replace-all ()
  (gptel-agent-tools-tests--in-temp-dir
    (let ((p (gptel-agent-tools-tests--write "a.txt" "x A x A x\n")))
      (gptel-agent--edit-files p "A" "B" t)
      (should (equal (gptel-agent-tools-tests--slurp p) "x B x B x\n")))))

(ert-deftest gptel-agent-tools-edit-replace-all-new-contains-old ()
  ;; Replacement containing the search string must not re-match (no loop).
  (gptel-agent-tools-tests--in-temp-dir
    (let ((p (gptel-agent-tools-tests--write "a.txt" "a a a\n")))
      (gptel-agent--edit-files p "a" "aa" t)
      (should (equal (gptel-agent-tools-tests--slurp p) "aa aa aa\n")))))

(ert-deftest gptel-agent-tools-edit-replace-all-not-found-errors ()
  (gptel-agent-tools-tests--in-temp-dir
    (let ((p (gptel-agent-tools-tests--write "a.txt" "abc\n")))
      (should-error (gptel-agent--edit-files p "zzz" "X" t)))))

;;;; Mkdir

(ert-deftest gptel-agent-tools-make-directory ()
  (gptel-agent-tools-tests--in-temp-dir
    (gptel-agent--make-directory dir "sub/nested")
    (should (file-directory-p (expand-file-name "sub/nested" dir)))))

;;;; Truncate-buffer / inline-vs-file threshold (issues #6, #11)

(ert-deftest gptel-agent-tools-truncate-threshold-boundary ()
  (gptel-agent-tools-tests--in-temp-dir
    (let ((gptel-agent-truncate-threshold 100))
      ;; At/under threshold: buffer left untouched, returns nil.
      (with-temp-buffer
        (insert (make-string 100 ?x))
        (should (null (gptel-agent--truncate-buffer "t")))
        (should (equal (buffer-string) (make-string 100 ?x))))
      ;; Over threshold: spilled to a temp file with a pointer back.
      (with-temp-buffer
        (dotimes (i 50) (insert (format "row %d\n" i)))
        (should (> (buffer-size) 100))
        (gptel-agent--truncate-buffer "t" 5)
        (should (string-match-p "results too large" (buffer-string)))
        (should (string-match-p "Use Read tool" (buffer-string)))))))

;;;; Bash (issue #6): output capping + timeout

(ert-deftest gptel-agent-tools-bash-basic ()
  (skip-unless (fboundp 'make-process))
  (let ((out (gptel-agent-tools-tests--await
              (lambda (cb) (gptel-agent--execute-bash cb "echo hello-bash")))))
    (should (string-match-p "hello-bash" out))))

(ert-deftest gptel-agent-tools-bash-nonzero-exit ()
  (skip-unless (fboundp 'make-process))
  (let ((out (gptel-agent-tools-tests--await
              (lambda (cb) (gptel-agent--execute-bash cb "exit 3")))))
    (should (string-match-p "exit code 3" out))))

(ert-deftest gptel-agent-tools-bash-output-capped ()
  (skip-unless (fboundp 'make-process))
  (gptel-agent-tools-tests--in-temp-dir
    (let ((gptel-agent-truncate-threshold 500))
      (let ((out (gptel-agent-tools-tests--await
                  (lambda (cb)
                    (gptel-agent--execute-bash cb "for i in $(seq 1 2000); do echo line $i; done")))))
        (should (string-match-p "results too large" out))
        (should (string-match-p "Use Read tool" out))))))

(ert-deftest gptel-agent-tools-bash-timeout ()
  (skip-unless (fboundp 'make-process))
  (let ((gptel-agent-bash-timeout 1))
    (let ((out (gptel-agent-tools-tests--await
                (lambda (cb) (gptel-agent--execute-bash cb "sleep 30"))
                10)))
      (should (string-match-p "timed out" out)))))

;;;; Grep

(ert-deftest gptel-agent-tools-grep-finds-match ()
  ;; A plain guard rather than `skip-unless': the latter spuriously marks
  ;; this test SKIPPED in-suite under guilemacs even when the condition is
  ;; non-nil (works standalone — a guilemacs ERT divergence).  If no grepper
  ;; is available the test passes trivially.
  (when (or (executable-find "rg") (executable-find "grep")
            (executable-find "git"))
    (gptel-agent-tools-tests--in-temp-dir
      (gptel-agent-tools-tests--write "code.el" "(defun target-fn () 1)\n")
      (let ((out (gptel-agent--grep "target-fn" dir "*.el")))
        (should (string-match-p "target-fn" out))))))

(ert-deftest gptel-agent-tools-grep-no-match-is-not-an-error ()
  ;; grep/rg/git-grep all exit 1 for "no lines selected".  That is an empty
  ;; result, not a failure: reporting it as an error made the model retry
  ;; searches that had in fact succeeded.  Guard style per the note above.
  (when (or (executable-find "rg") (executable-find "grep")
            (executable-find "git"))
    (gptel-agent-tools-tests--in-temp-dir
      (gptel-agent-tools-tests--write "code.el" "(defun target-fn () 1)\n")
      (let ((out (gptel-agent--grep "no-such-symbol-anywhere" dir "*.el")))
        (should (string-match-p "No matches found" out))
        (should-not (string-match-p "Error" out))))))

(ert-deftest gptel-agent-tools-grep-real-failure-still-errors ()
  ;; The other half of the cond: exit >= 2 is a genuine failure and must
  ;; keep reporting as one.  An unterminated bracket expression is a
  ;; syntax error for every backend.
  (when (or (executable-find "rg") (executable-find "grep")
            (executable-find "git"))
    (gptel-agent-tools-tests--in-temp-dir
      (gptel-agent-tools-tests--write "code.el" "(defun target-fn () 1)\n")
      (let ((out (gptel-agent--grep "[" dir "*.el")))
        (should (string-match-p "Error" out))
        (should-not (string-match-p "No matches found" out))))))

;;;; Issue #5 — read-before-write ledger
;;
;; The ledger is applied at the dispatch layer -- by the wrapper
;; `gptel-agent--contextualize-tool' installs on the per-request tool copy
;; -- so these drive the WRAPPED tool.  Calling a body directly (as every
;; other suite here does) exercises the file operation and nothing else,
;; which is the point: the bodies hold no copy of the policy.

(defun gptel-agent-tools-tests--call (name &rest args)
  "Call tool NAME with ARGS the way a request does.

Through the copy `gptel-agent--contextualize-tool' makes, which is what
`gptel--handle-tool-use' resolves and applies -- and where the read
ledger lives."
  (apply (gptel-tool-function
          (gptel-agent--contextualize-tool (gptel-get-tool name)))
         args))

(ert-deftest gptel-agent-tools-ledger-edit-unread-refused ()
  (gptel-agent-tools-tests--in-temp-dir
    (let ((gptel--tool-call-context (list :ledger (make-hash-table :test 'equal)))
          (p (gptel-agent-tools-tests--write "a.txt" "hello\n")))
      (should-error (gptel-agent-tools-tests--call "Edit" p "hello" "bye")))))

(ert-deftest gptel-agent-tools-ledger-read-then-edit-ok ()
  (gptel-agent-tools-tests--in-temp-dir
    (let ((gptel--tool-call-context (list :ledger (make-hash-table :test 'equal)))
          (p (gptel-agent-tools-tests--write "a.txt" "hello\n")))
      (gptel-agent-tools-tests--call "Read" p)
      (gptel-agent-tools-tests--call "Edit" p "hello" "bye")
      (should (equal (gptel-agent-tools-tests--slurp p) "bye\n")))))

(ert-deftest gptel-agent-tools-ledger-stale-refused ()
  (gptel-agent-tools-tests--in-temp-dir
    (let ((gptel--tool-call-context (list :ledger (make-hash-table :test 'equal)))
          (p (gptel-agent-tools-tests--write "a.txt" "hello\n")))
      (gptel-agent-tools-tests--call "Read" p)
      ;; Simulate an external change after the read.
      (gptel-agent-tools-tests--write "a.txt" "changed\n")
      (should-error (gptel-agent-tools-tests--call "Edit" p "changed" "bye")))))

(ert-deftest gptel-agent-tools-ledger-write-new-allowed ()
  (gptel-agent-tools-tests--in-temp-dir
    (let ((gptel--tool-call-context (list :ledger (make-hash-table :test 'equal))))
      (gptel-agent-tools-tests--call "Write" dir "new.txt" "data\n")
      (should (equal (gptel-agent-tools-tests--slurp (expand-file-name "new.txt" dir))
                     "data\n")))))

(ert-deftest gptel-agent-tools-ledger-write-existing-unread-refused ()
  (gptel-agent-tools-tests--in-temp-dir
    (let ((gptel--tool-call-context (list :ledger (make-hash-table :test 'equal))))
      (gptel-agent-tools-tests--write "exist.txt" "old")
      (should-error (gptel-agent-tools-tests--call "Write" dir "exist.txt" "new")))))

(ert-deftest gptel-agent-tools-ledger-edit-after-write-ok ()
  ;; A successful write records the file, so a following edit doesn't re-trigger.
  (gptel-agent-tools-tests--in-temp-dir
    (let ((gptel--tool-call-context (list :ledger (make-hash-table :test 'equal))))
      (gptel-agent-tools-tests--call "Write" dir "f.txt" "alpha\n")
      (gptel-agent-tools-tests--call
       "Edit" (expand-file-name "f.txt" dir) "alpha" "beta")
      (should (equal (gptel-agent-tools-tests--slurp (expand-file-name "f.txt" dir))
                     "beta\n")))))

(ert-deftest gptel-agent-tools-ledger-insert-unread-refused ()
  (gptel-agent-tools-tests--in-temp-dir
    (let ((gptel--tool-call-context (list :ledger (make-hash-table :test 'equal)))
          (p (gptel-agent-tools-tests--write "a.txt" "hello\n")))
      (should-error (gptel-agent-tools-tests--call "Insert" p -1 "bye\n"))
      ;; Refused before the file was touched.
      (should (equal (gptel-agent-tools-tests--slurp p) "hello\n")))))

(ert-deftest gptel-agent-tools-ledger-read-then-insert-ok ()
  (gptel-agent-tools-tests--in-temp-dir
    (let ((gptel--tool-call-context (list :ledger (make-hash-table :test 'equal)))
          (p (gptel-agent-tools-tests--write "a.txt" "hello\n")))
      (gptel-agent-tools-tests--call "Read" p)
      (gptel-agent-tools-tests--call "Insert" p -1 "bye\n")
      (should (equal (gptel-agent-tools-tests--slurp p) "hello\nbye\n")))))

(ert-deftest gptel-agent-tools-ledger-edit-after-insert-ok ()
  ;; An Insert must refresh the ledger entry: otherwise it leaves the
  ;; pre-insert hash behind and the next Edit is refused as "changed on disk"
  ;; over a change this agent made itself.
  (gptel-agent-tools-tests--in-temp-dir
    (let ((gptel--tool-call-context (list :ledger (make-hash-table :test 'equal)))
          (p (gptel-agent-tools-tests--write "a.txt" "hello\n")))
      (gptel-agent-tools-tests--call "Read" p)
      (gptel-agent-tools-tests--call "Insert" p -1 "bye\n")
      (gptel-agent-tools-tests--call "Edit" p "bye" "ciao")
      (should (equal (gptel-agent-tools-tests--slurp p) "hello\nciao\n")))))

(ert-deftest gptel-agent-tools-ledger-insert-disabled-no-gating ()
  ;; With no ledger bound, Insert is ungated like the other write tools.
  (gptel-agent-tools-tests--in-temp-dir
    (let ((gptel--tool-call-context nil)
          (p (gptel-agent-tools-tests--write "a.txt" "hello\n")))
      (gptel-agent-tools-tests--call "Insert" p -1 "bye\n")
      (should (equal (gptel-agent-tools-tests--slurp p) "hello\nbye\n")))))

(ert-deftest gptel-agent-tools-ledger-disabled-no-gating ()
  ;; With no ledger bound (direct/standalone use) the guard is inert.
  (gptel-agent-tools-tests--in-temp-dir
    (let ((gptel--tool-call-context nil)
          (p (gptel-agent-tools-tests--write "a.txt" "hello\n")))
      (gptel-agent-tools-tests--call "Edit" p "hello" "bye")
      (should (equal (gptel-agent-tools-tests--slurp p) "bye\n")))))

(ert-deftest gptel-agent-tools-ledger-bodies-are-ungated ()
  "The bodies hold no guard of their own.

The whole point of applying the ledger at the dispatch layer: a body is
a file operation, and the policy about the CALL lives in exactly one
place above it.  A body that grew its own check would make this fail
and would be a second implementation again."
  (gptel-agent-tools-tests--in-temp-dir
    (let* ((ledger (make-hash-table :test 'equal))
           (gptel--tool-call-context (list :ledger ledger))
           (p (gptel-agent-tools-tests--write "a.txt" "hello\n")))
      (gptel-agent--edit-files p "hello" "bye")
      (should (equal (gptel-agent-tools-tests--slurp p) "bye\n"))
      (should (zerop (hash-table-count ledger))))))

(ert-deftest gptel-agent-tools-ledger-covers-a-dispatched-call ()
  "The guard governs a call whose body runs somewhere else.

This is what the dispatch layer buys: a runner that marshals bodies out
of process (`gptel-agent-tool-dispatch-function') is covered by the same
one implementation, with no mirror of the policy on its side.  The
refusal also lands BEFORE the call is marshalled anywhere."
  (gptel-agent-tools-tests--in-temp-dir
    (let* ((gptel--tool-call-context (list :ledger (make-hash-table :test 'equal)))
           (p (gptel-agent-tools-tests--write "a.txt" "hello\n"))
           (dispatched 0)
           (gptel-agent-tool-dispatch-function
            (lambda (tool args)          ;stand in for an out-of-process runner
              (cl-incf dispatched)
              (cons 'handled (apply (gptel-tool-function tool) args)))))
      (should-error (gptel-agent-tools-tests--call "Edit" p "hello" "bye"))
      (should (zerop dispatched))
      (gptel-agent-tools-tests--call "Read" p)
      (gptel-agent-tools-tests--call "Edit" p "hello" "bye")
      (should (= dispatched 2))
      (should (equal (gptel-agent-tools-tests--slurp p) "bye\n")))))

(ert-deftest gptel-agent-tools-ledger-facts-come-from-the-query-seam ()
  "Ledger facts come from `gptel-agent-file-query-function' when set.

The file a call is about need not be on this machine, so exists/regular/
truename/hash must be answerable where the call runs.  Here the seam
reports a file this Emacs does not have, and the ledger follows it --
key, staleness and all -- without consulting the local disk."
  (gptel-agent-tools-tests--in-temp-dir
    (let* ((ledger (make-hash-table :test 'equal))
           (gptel--tool-call-context (list :ledger ledger))
           (p (gptel-agent-tools-tests--write "a.txt" "hello\n"))
           (facts '(:exists t :regular t :truename "/elsewhere/a.txt" :hash "H1"))
           (gptel-agent-file-query-function
            (lambda (op _path)
              (when (eq op 'facts) (cons 'handled facts)))))
      (should-error (gptel-agent-tools-tests--call "Edit" p "hello" "bye"))
      (gptel-agent-tools-tests--call "Read" p)
      (should (equal (gethash "/elsewhere/a.txt" ledger) "H1"))
      (gptel-agent-tools-tests--call "Edit" p "hello" "bye")
      (should (equal (gptel-agent-tools-tests--slurp p) "bye\n"))
      ;; The seam now reports a different content hash: stale, refused,
      ;; even though the local file is untouched since the last write.
      (setq facts (plist-put (copy-sequence facts) :hash "H2"))
      (let ((err (should-error (gptel-agent-tools-tests--call "Edit" p "bye" "ciao"))))
        (should (string-match-p "changed on disk" (cadr err)))))))

;;;; Ledger evidence carried by the conversation
;;
;; The request ledger spans one `gptel-send'.  These cover the other half:
;; a stamp on the tool call, which gptel prints into the chat buffer, so a
;; `Read' from an earlier request still counts for as long as the model can
;; see it -- and stops counting the moment it cannot.

(defun gptel-agent-tools-tests--render-call (call result)
  "Render CALL with RESULT into the current buffer, as a chat would.

Drives `gptel--display-tool-results' itself rather than reproducing the
block format here.  That is the point: the stamp is only worth anything
if it survives gptel's own write-then-read-back, and a copy of the
format in this file would keep passing after the real one moved."
  (let* ((gptel-include-tool-results t)
         (tool (gptel-get-tool (plist-get call :name)))
         (info (list :position (copy-marker (point))
                     :tool-use (list call)
                     :tools (list tool)
                     ;; gptel calls this as (TEXT INFO RAW), and expects
                     ;; it to leave :tracking-marker behind, as the real
                     ;; insert-response callbacks do.
                     :callback (lambda (text info* &rest _)
                                 (goto-char (point-max))
                                 (insert text)
                                 (plist-put info* :tracking-marker
                                            (copy-marker (point)))))))
    (gptel--display-tool-results
     (list (list tool (plist-get call :args) result call)) info)))

(ert-deftest gptel-agent-tools-ledger-stamps-the-call ()
  "A note stamps the call, so gptel can carry it into the conversation."
  (gptel-agent-tools-tests--in-temp-dir
    (let* ((p (gptel-agent-tools-tests--write "a.txt" "hello\n"))
           (call (list :name "Read" :args '(:path "a.txt")))
           (gptel--tool-call-context
            (list :call call :ledger (make-hash-table :test 'equal))))
      (gptel-agent-tools-tests--call "Read" p)
      (let ((state (plist-get (plist-get call :meta) :file-state)))
        (should (equal (car state) (file-truename p)))
        (should (equal (cdr state)
                       (gptel-agent--file-content-hash p)))))))

(ert-deftest gptel-agent-tools-ledger-accepts-conversation-evidence ()
  "A Read visible in the chat licenses an Edit in a LATER request.

The request ledger is fresh each `gptel-send'; without this the model is
refused an edit to a file whose contents are still in front of it."
  (gptel-agent-tools-tests--in-temp-dir
    (let* ((p (gptel-agent-tools-tests--write "a.txt" "hello\n"))
           (read-call (list :name "Read" :args `(:path ,p))))
      ;; Request 1: a Read, which stamps its call.
      (let ((gptel--tool-call-context
             (list :call read-call
                   :ledger (make-hash-table :test 'equal))))
        (gptel-agent-tools-tests--call "Read" p))
      ;; gptel renders that call into the chat buffer.
      (with-temp-buffer
        (gptel-agent-tools-tests--render-call read-call "1\thello")
        ;; Request 2: a FRESH ledger, as a new send gets.
        (let ((gptel--tool-call-context
               (list :call (list :name "Edit" :args nil)
                     :ledger (make-hash-table :test 'equal)
                     :buffer (current-buffer))))
          (gptel-agent-tools-tests--call "Edit" p "hello" "bye")))
      (should (equal (gptel-agent-tools-tests--slurp p) "bye\n")))))

(ert-deftest gptel-agent-tools-ledger-conversation-evidence-goes-stale ()
  "Conversation evidence is a hash, not a permission: it still expires.
An out-of-band change after the visible Read is refused as stale."
  (gptel-agent-tools-tests--in-temp-dir
    (let* ((p (gptel-agent-tools-tests--write "a.txt" "hello\n"))
           (read-call (list :name "Read" :args `(:path ,p))))
      (let ((gptel--tool-call-context
             (list :call read-call
                   :ledger (make-hash-table :test 'equal))))
        (gptel-agent-tools-tests--call "Read" p))
      (gptel-agent-tools-tests--write "a.txt" "changed\n")
      (with-temp-buffer
        (gptel-agent-tools-tests--render-call read-call "1\thello")
        (let ((gptel--tool-call-context
               (list :call (list :name "Edit" :args nil)
                     :ledger (make-hash-table :test 'equal)
                     :buffer (current-buffer))))
          (let ((err (should-error
                      (gptel-agent-tools-tests--call "Edit" p "changed" "bye"))))
            (should (string-match-p "changed on disk" (cadr err)))))))))

(ert-deftest gptel-agent-tools-ledger-rewind-removes-the-evidence ()
  "Editing the Read out of the chat withdraws its licence.

This is the property that makes the chat buffer the right store: gptel
has no session, and a rewound or edited-away exchange is one the model
can no longer see, so the guard must stop honouring it.

NOT evidence on its own -- it asserts a refusal, which is also what a
guard that never reads the conversation at all produces (measured: it
stays green with the `:meta' write broken).  Its pair,
`...-accepts-conversation-evidence', is what shows the walk works;
together they say evidence is found when present and only when present."
  (gptel-agent-tools-tests--in-temp-dir
    (let* ((p (gptel-agent-tools-tests--write "a.txt" "hello\n"))
           (read-call (list :name "Read" :args `(:path ,p))))
      (let ((gptel--tool-call-context
             (list :call read-call
                   :ledger (make-hash-table :test 'equal))))
        (gptel-agent-tools-tests--call "Read" p))
      (with-temp-buffer
        (gptel-agent-tools-tests--render-call read-call "1\thello")
        (erase-buffer)                  ;the rewind
        (let ((gptel--tool-call-context
               (list :call (list :name "Edit" :args nil)
                     :ledger (make-hash-table :test 'equal)
                     :buffer (current-buffer))))
          (let ((err (should-error
                      (gptel-agent-tools-tests--call "Edit" p "hello" "bye"))))
            (should (string-match-p "has not been read" (cadr err)))))))))

(ert-deftest gptel-agent-tools-ledger-subagent-ignores-the-parents-chat ()
  "A sub-agent gets no licence from evidence its own model never saw.

Its calls are not rendered into any buffer, but it runs tool calls in the
PARENT's chat buffer -- so an unscoped walk would hand it the parent's
reads and let it edit a file blind."
  (gptel-agent-tools-tests--in-temp-dir
    (let* ((p (gptel-agent-tools-tests--write "a.txt" "hello\n"))
           (read-call (list :name "Read" :args `(:path ,p))))
      (let ((gptel--tool-call-context
             (list :call read-call
                   :ledger (make-hash-table :test 'equal))))
        (gptel-agent-tools-tests--call "Read" p))
      (with-temp-buffer
        (gptel-agent-tools-tests--render-call read-call "1\thello")
        (let* ((gptel--tool-call-context
                (list :call (list :name "Edit" :args nil)
                      :ledger (make-hash-table :test 'equal)
                      :buffer (current-buffer)))
               (edit (gptel-tool-function
                      (gptel-agent--contextualize-tool
                       (gptel-get-tool "Edit") 'subagent))))
          (let ((err (should-error (funcall edit p "hello" "bye"))))
            (should (string-match-p "has not been read" (cadr err))))
          ;; ...and the same call from the top-level agent is allowed,
          ;; so the refusal above is the sub-agent scoping and not a
          ;; broken walk.
          (gptel-agent-tools-tests--call "Edit" p "hello" "bye")
          (should (equal (gptel-agent-tools-tests--slurp p) "bye\n")))))))

(ert-deftest gptel-agent-tools-ledger-no-chat-buffer-still-refuses ()
  "A call whose context names no conversation is still refused.
The cross-request half degrades to today's behaviour rather than to a
hole -- a context carrying no chat :buffer (a harness, a caller driving
tool calls by hand) finds no evidence and the guard fails closed."
  (gptel-agent-tools-tests--in-temp-dir
    (let ((gptel--tool-call-context (list :ledger (make-hash-table :test 'equal)))
          (p (gptel-agent-tools-tests--write "a.txt" "hello\n")))
      (should-error (gptel-agent-tools-tests--call "Edit" p "hello" "bye")))))

(ert-deftest gptel-agent-tools-ledger-ambient-buffer-is-not-evidence ()
  "Evidence comes from the call's own conversation, not the current buffer.
A caller sitting in a buffer full of tool blocks must not lend that
buffer's licence to a call whose context names no conversation: the
walk keys off the context's :buffer alone, so whatever happens to be
current at apply time cannot vouch for a read this request never saw."
  (gptel-agent-tools-tests--in-temp-dir
    (let* ((p (gptel-agent-tools-tests--write "a.txt" "hello\n"))
           (read-call (list :name "Read" :args `(:path ,p))))
      (let ((gptel--tool-call-context
             (list :call read-call
                   :ledger (make-hash-table :test 'equal))))
        (gptel-agent-tools-tests--call "Read" p))
      (with-temp-buffer                 ;a buffer that HAS the evidence...
        (gptel-agent-tools-tests--render-call read-call "1\thello")
        ;; ...is current while a call whose context does not name it
        ;; is applied.
        (let ((gptel--tool-call-context
               (list :call (list :name "Edit" :args nil)
                     :ledger (make-hash-table :test 'equal))))
          (should-error
           (gptel-agent-tools-tests--call "Edit" p "hello" "bye")))))))

(ert-deftest gptel-agent-tools-ledger-async-tool-fails-closed ()
  "A ledgered tool that is async is refused, not silently unguarded.

No such tool exists; if one is added, \"did this call succeed\" stops
being the wrapper's return value and the note has to move into the
callback.  Failing loudly is what keeps that from being discovered as a
guard that quietly governs nothing."
  (gptel-agent-tools-tests--in-temp-dir
    (let* ((gptel--tool-call-context (list :ledger (make-hash-table :test 'equal)))
           (p (gptel-agent-tools-tests--write "a.txt" "hello\n"))
           (tool (gptel--copy-tool (gptel-get-tool "Read"))))
      (setf (gptel-tool-async tool) t)
      (let ((err (should-error
                  (funcall (gptel-tool-function
                            (gptel-agent--contextualize-tool tool))
                           #'ignore p))))
        (should (string-match-p "async" (cadr err)))))))

;;;; Issue #4 — Agent delegation enum narrowing

(defun gptel-agent-tools-tests--agent-tool (enum)
  "Make a throwaway Agent tool whose subagent_type :enum is ENUM."
  (gptel-make-tool
   :name "Agent"
   :function #'ignore
   :description "delegate"
   :args (list (list :name "subagent_type" :type 'string :enum enum
                     :description "agent")
               (list :name "prompt" :type 'string :description "task"))))

(ert-deftest gptel-agent-tools-copy-agent-tool-no-mutate ()
  ;; Narrowing a copy must not mutate the shared global Agent tool's enum.
  (let* ((orig (gptel-agent-tools-tests--agent-tool ["a" "b" "c"]))
         (copy (gptel-agent--copy-agent-tool orig ["a"])))
    (should (equal (plist-get (car (gptel-tool-args copy)) :enum) ["a"]))
    ;; Original untouched:
    (should (equal (plist-get (car (gptel-tool-args orig)) :enum) ["a" "b" "c"]))))

;; A narrowed :enum only *steers* the model -- nothing rejects a subagent_type
;; it invents, and `gptel-agent--task' would dispatch it, which is the escape
;; hatch the narrowing exists to close.  The guard makes the enum binding.

(ert-deftest gptel-agent-tools-agent-guard-allows-in-enum ()
  (let (ran replied)
    (funcall (gptel-agent--agent-tool-guard
              (lambda (_cb type _d _p) (setq ran type))
              ["researcher" "introspector"])
             (lambda (r) (setq replied r)) "researcher" "desc" "prompt")
    (should (equal ran "researcher"))
    (should-not replied)))

(ert-deftest gptel-agent-tools-agent-guard-refuses-out-of-enum ()
  (let (ran replied)
    (funcall (gptel-agent--agent-tool-guard
              (lambda (_cb type _d _p) (setq ran type))
              ["researcher" "introspector"])
             (lambda (r) (setq replied r)) "executor" "desc" "prompt")
    ;; Refused before dispatch, and reported back so the model can retry.
    (should-not ran)
    (should (string-match-p "not permitted" replied))
    (should (string-match-p "researcher, introspector" replied))))

(ert-deftest gptel-agent-tools-copy-agent-tool-enforces-enum ()
  ;; The guard must be installed BY the narrowing, on the per-request copy --
  ;; that copy is the struct `gptel--handle-tool-use' resolves from the
  ;; request's :tools, so the permission set travels with the request.
  (let* ((gptel--known-tools nil)
         (ran nil) (replied nil)
         (orig (gptel-agent-tools-tests--agent-tool ["a" "b" "c"])))
    (setf (gptel-tool-function orig) (lambda (_cb type _d _p) (setq ran type)))
    (let ((copy (gptel-agent--copy-agent-tool orig ["a"])))
      (funcall (gptel-tool-function copy) (lambda (r) (setq replied r)) "a" "d" "p")
      (should (equal ran "a"))
      (should-not replied)
      (setq ran nil)
      (funcall (gptel-tool-function copy) (lambda (r) (setq replied r)) "c" "d" "p")
      (should-not ran)
      (should (string-match-p "not permitted" replied)))
    ;; The shared global tool keeps its unguarded function: an agent selected
    ;; with no delegation restriction must still be able to reach any agent.
    (setq ran nil)
    (funcall (gptel-tool-function orig) #'ignore "c" "d" "p")
    (should (equal ran "c"))))

(ert-deftest gptel-agent-tools-narrow-agent-enum ()
  (let* ((gptel-agent--agents '(("planner" :delegates-to ("researcher" "introspector"))))
         (agent (gptel-agent-tools-tests--agent-tool ["researcher" "introspector" "executor"]))
         (other (gptel-make-tool :name "Read" :function #'ignore
                                 :description "r" :args nil))
         (narrowed (gptel-agent--narrow-agent-tool (list agent other) "planner"))
         (narrowed-agent (cl-find "Agent" narrowed
                                  :key #'gptel-tool-name :test #'equal)))
    ;; Non-Agent tools pass through; Agent enum is narrowed.
    (should (cl-find "Read" narrowed :key #'gptel-tool-name :test #'equal))
    (should (equal (plist-get (car (gptel-tool-args narrowed-agent)) :enum)
                   ["researcher" "introspector"]))
    ;; The shared tool's enum was not mutated.
    (should (equal (plist-get (car (gptel-tool-args agent)) :enum)
                   ["researcher" "introspector" "executor"]))))

(ert-deftest gptel-agent-tools-narrow-agent-no-delegates-drops-tool ()
  ;; An agent with no `delegates-to' gets no Agent tool at all.
  (let* ((gptel-agent--agents '(("locked" :delegates-to nil)))
         (agent (gptel-agent-tools-tests--agent-tool ["researcher"]))
         (narrowed (gptel-agent--narrow-agent-tool (list agent) "locked")))
    (should-not (cl-find "Agent" narrowed :key #'gptel-tool-name :test #'equal))))

;; The top-level-preset path (an agent selected directly, rather than
;; dispatched by `gptel-agent--task') narrows a preset :tools list, which holds
;; tool NAMES rather than structs.  Without this, picking the read-only
;; `gptel-plan' as a preset hands it the *global* subagent_type enum, and it can
;; delegate to `executor' to reach write tools.

(ert-deftest gptel-agent-tools-narrow-agent-enum-by-name ()
  (let* ((gptel--known-tools nil)       ;keep the throwaway tool out of the registry
         (gptel-agent--agents '(("planner" :delegates-to ("researcher"))))
         (agent (gptel-agent-tools-tests--agent-tool ["researcher" "executor"]))
         (narrowed (gptel-agent--narrow-agent-tool '("Agent" "Read") "planner"))
         (narrowed-agent (car narrowed)))
    ;; The Agent name resolved to a narrowed struct; other names pass through
    ;; untouched, for `gptel--apply-preset' to resolve as usual.
    (should (equal (cdr narrowed) '("Read")))
    (should (gptel-tool-p narrowed-agent))
    (should (equal (gptel-tool-name narrowed-agent) "Agent"))
    (should (equal (plist-get (car (gptel-tool-args narrowed-agent)) :enum)
                   ["researcher"]))
    ;; The registered tool's enum was not mutated.
    (should (equal (plist-get (car (gptel-tool-args agent)) :enum)
                   ["researcher" "executor"]))))

(ert-deftest gptel-agent-tools-narrow-agent-by-name-no-delegates-drops-tool ()
  (let ((gptel--known-tools nil)
        (gptel-agent--agents '(("locked" :delegates-to nil))))
    (gptel-agent-tools-tests--agent-tool ["researcher"])
    (should (equal (gptel-agent--narrow-agent-tool '("Agent" "Read") "locked")
                   '("Read")))))

;;;; Execution context (tool-call confinement)

;; The context wrapper rides the per-request tool copy (the struct
;; `gptel--handle-tool-use' resolves from the request's :tools) and resolves
;; `gptel-agent-execution-context-function' at CALL time, in the chat buffer
;; the call dispatches from.  Those two properties are what these tests pin
;; down: a wrapped copy registered while the feature is unconfigured must be
;; inert, and configuring the feature later must reach calls through the
;; already-registered copy.

(ert-deftest gptel-agent-tools-context-binds-default-directory ()
  ;; Strict mode off: this pins the legacy fail-open path, where the body
  ;; itself runs over the context.  The binding property it asserts also
  ;; carries the strict path -- the dispatcher reads the same binding --
  ;; which `gptel-agent-tools-dispatch-sees-execution-context' covers.
  (gptel-agent-tools-tests--in-temp-dir
    (let* ((gptel--known-tools nil)
           (seen nil)
           (ctx (file-name-as-directory (expand-file-name "ctx" dir)))
           (tool (gptel-make-tool :name "CtxProbe" :description "p" :args nil
                                  :function (lambda () (setq seen default-directory))))
           (gptel-agent-execution-context-function (lambda () ctx))
           (gptel-agent-execution-context-strict nil)
           (copy (gptel-agent--contextualize-tool tool)))
      (funcall (gptel-tool-function copy))
      (should (equal seen ctx))
      ;; The binding is scoped to the call; the ambient value is untouched.
      (should (equal default-directory dir))
      ;; The shared tool keeps its unwrapped function.
      (should-not (eq (gptel-tool-function copy) (gptel-tool-function tool))))))

(ert-deftest gptel-agent-tools-context-strict-refuses-undispatched ()
  "A confined call with no dispatcher signals; the body never runs.

This is the fail-closed policy: running the body over the context is a
second, observably divergent servicing path for the same call (TRAMP
coding fallbacks, shared-connection state), so by default it does not
exist.  The refusal must also arrive with no dispatcher configured AT
ALL -- the misconfigured-environment shape, which must fail loudly at
first use rather than quietly fall back."
  (gptel-agent-tools-tests--in-temp-dir
    (let* ((gptel--known-tools nil)
           (body-ran nil)
           (ctx (file-name-as-directory (expand-file-name "ctx" dir)))
           (tool (gptel-make-tool :name "CtxProbe" :description "p" :args nil
                                  :function (lambda () (setq body-ran t))))
           (gptel-agent-execution-context-function (lambda () ctx))
           (gptel-agent-tool-dispatch-function nil)
           (copy (gptel-agent--contextualize-tool tool)))
      (let ((err (should-error (funcall (gptel-tool-function copy)))))
        (should (string-match-p "fail-closed" (cadr err))))
      (should-not body-ran))))

(ert-deftest gptel-agent-tools-context-strict-refuses-declined ()
  "A dispatcher DECLINING a confined call refuses it the same way.
The dispatcher is consulted first -- decline means \"not routed\", and
in a confined context not-routed means not-run, never run-over-TRAMP."
  (gptel-agent-tools-tests--in-temp-dir
    (let* ((gptel--known-tools nil)
           (body-ran nil) (consulted 0)
           (ctx (file-name-as-directory (expand-file-name "ctx" dir)))
           (tool (gptel-make-tool :name "CtxProbe" :description "p" :args nil
                                  :function (lambda () (setq body-ran t))))
           (gptel-agent-execution-context-function (lambda () ctx))
           (gptel-agent-tool-dispatch-function
            (lambda (_tl _args) (cl-incf consulted) nil))
           (copy (gptel-agent--contextualize-tool tool)))
      (should-error (funcall (gptel-tool-function copy)))
      (should (= consulted 1))
      (should-not body-ran)
      ;; Outside any context the same decline still runs the body locally.
      (let ((gptel-agent-execution-context-function nil))
        (funcall (gptel-tool-function copy)))
      (should body-ran))))

(ert-deftest gptel-agent-tools-context-resolved-lazily ()
  ;; The copy is made while no context function is configured -- which is
  ;; the state at preset REGISTRATION -- and the function is set afterward.
  ;; Confinement must reach calls through the existing copy; that lazy
  ;; resolution is what makes wrapping at registration time correct.
  (gptel-agent-tools-tests--in-temp-dir
    (let* ((gptel--known-tools nil)
           (seen nil)
           (ctx (file-name-as-directory (expand-file-name "ctx" dir)))
           (tool (gptel-make-tool :name "CtxProbe" :description "p" :args nil
                                  :function (lambda () (setq seen default-directory))))
           (copy (let ((gptel-agent-execution-context-function nil))
                   (gptel-agent--contextualize-tool tool))))
      ;; Unconfigured: inert, the tool sees the ambient directory.
      (let ((gptel-agent-execution-context-function nil))
        (funcall (gptel-tool-function copy)))
      (should (equal seen dir))
      ;; Configured later: same copy, now confined (strict off to let
      ;; the body itself show which directory reached it).
      (let ((gptel-agent-execution-context-function (lambda () ctx))
            (gptel-agent-execution-context-strict nil))
        (funcall (gptel-tool-function copy)))
      (should (equal seen ctx)))))

(ert-deftest gptel-agent-tools-context-decline-leaves-unconfined ()
  ;; A context function returning nil declines that call.
  (gptel-agent-tools-tests--in-temp-dir
    (let* ((gptel--known-tools nil)
           (seen nil)
           (tool (gptel-make-tool :name "CtxProbe" :description "p" :args nil
                                  :function (lambda () (setq seen default-directory))))
           (gptel-agent-execution-context-function #'ignore)
           (copy (gptel-agent--contextualize-tool tool)))
      (funcall (gptel-tool-function copy))
      (should (equal seen dir)))))

(ert-deftest gptel-agent-tools-context-async-initiation ()
  ;; An async tool's callback is just its first argument; the context is in
  ;; effect during initiation, which is when the tool captures
  ;; `default-directory' into any process or buffer it creates.
  (gptel-agent-tools-tests--in-temp-dir
    (let* ((gptel--known-tools nil)
           (seen nil) (replied nil)
           (ctx (file-name-as-directory (expand-file-name "ctx" dir)))
           (tool (gptel-make-tool :name "CtxAsync" :description "p" :async t
                                  :args (list '( :name "x" :type string
                                                 :description "x"))
                                  :function (lambda (cb x)
                                              (setq seen default-directory)
                                              (funcall cb (concat "got " x)))))
           (gptel-agent-execution-context-function (lambda () ctx))
           (gptel-agent-execution-context-strict nil)
           (copy (gptel-agent--contextualize-tool tool)))
      (funcall (gptel-tool-function copy) (lambda (r) (setq replied r)) "arg")
      (should (equal seen ctx))
      (should (equal replied "got arg")))))

(ert-deftest gptel-agent-tools-context-exempt-tool-untouched ()
  ;; Exempt tools (session/harness tools) are passed through `eq'-identical:
  ;; no copy, no wrapper.
  (let* ((gptel--known-tools nil)
         (tool (gptel-make-tool :name "Agent" :description "a" :args nil
                                :function #'ignore)))
    (should (member "Agent" gptel-agent-execution-context-exempt-tools))
    (should (eq (gptel-agent--contextualize-tool tool) tool))))

(ert-deftest gptel-agent-tools-context-url-tools-exempt ()
  ;; The url-retrieve tools are host-by-design and take no file path, so
  ;; they are exempt rather than dispatched.  Under strict fail-closed
  ;; every registered tool must be one or the other: this pins the
  ;; classification so a confined chat does not lose them to refusals.
  (dolist (name '("WebSearch" "WebFetch" "YouTube"))
    (should (member name gptel-agent-execution-context-exempt-tools))))

;; The dispatch function is the whole-body counterpart of the context
;; binding: it rides the same wrapper on the same per-request copy, is
;; consulted at CALL time (so it can be configured after registration,
;; like the context function), and sees `default-directory' already
;; bound to the execution context.  The cons return distinguishes
;; "handled, result nil" from "declined".

(ert-deftest gptel-agent-tools-dispatch-owns-sync-call ()
  (gptel-agent-tools-tests--in-temp-dir
    (let* ((gptel--known-tools nil)
           (body-ran nil) (seen-tool nil) (seen-args nil)
           (tool (gptel-make-tool :name "DispProbe" :description "p"
                                  :args (list '( :name "x" :type string
                                                 :description "x"))
                                  :function (lambda (_x) (setq body-ran t) "local")))
           (gptel-agent-tool-dispatch-function
            (lambda (tl args)
              (setq seen-tool tl seen-args args)
              (cons 'handled "remote")))
           (copy (gptel-agent--contextualize-tool tool)))
      (should (equal (funcall (gptel-tool-function copy) "a") "remote"))
      (should-not body-ran)
      (should (eq seen-tool tool))
      (should (equal seen-args '("a"))))))

(ert-deftest gptel-agent-tools-dispatch-handled-nil-result ()
  ;; (handled . nil) means "I ran it, the result is nil" -- the body must
  ;; NOT also run.  This is what the cons wrapping exists for.
  (let* ((gptel--known-tools nil)
         (body-ran nil)
         (tool (gptel-make-tool :name "DispProbe" :description "p" :args nil
                                :function (lambda () (setq body-ran t) "local")))
         (gptel-agent-tool-dispatch-function (lambda (_tl _args) (cons 'handled nil)))
         (copy (gptel-agent--contextualize-tool tool)))
    (should (equal (funcall (gptel-tool-function copy)) nil))
    (should-not body-ran)))

(ert-deftest gptel-agent-tools-dispatch-decline-runs-body ()
  (let* ((gptel--known-tools nil)
         (tool (gptel-make-tool :name "DispProbe" :description "p" :args nil
                                :function (lambda () "local")))
         (gptel-agent-tool-dispatch-function #'ignore)
         (copy (gptel-agent--contextualize-tool tool)))
    (should (equal (funcall (gptel-tool-function copy)) "local"))))

(ert-deftest gptel-agent-tools-dispatch-sees-execution-context ()
  ;; The dispatcher runs inside the context binding, so it can read the
  ;; confined directory off `default-directory' (that is how a workspace
  ;; dispatcher finds its container).
  (gptel-agent-tools-tests--in-temp-dir
    (let* ((gptel--known-tools nil)
           (seen nil)
           (ctx (file-name-as-directory (expand-file-name "ctx" dir)))
           (tool (gptel-make-tool :name "DispProbe" :description "p" :args nil
                                  :function #'ignore))
           (gptel-agent-execution-context-function (lambda () ctx))
           (gptel-agent-tool-dispatch-function
            (lambda (_tl _args) (setq seen default-directory) (cons 'handled "r")))
           (copy (gptel-agent--contextualize-tool tool)))
      (funcall (gptel-tool-function copy))
      (should (equal seen ctx)))))

(ert-deftest gptel-agent-tools-dispatch-async-owns-callback ()
  ;; For an async tool the callback arrives as (car args); an owning
  ;; dispatcher calls it and the body never runs.
  (let* ((gptel--known-tools nil)
         (body-ran nil) (replied nil)
         (tool (gptel-make-tool :name "DispAsync" :description "p" :async t
                                :args nil
                                :function (lambda (_cb) (setq body-ran t))))
         (gptel-agent-tool-dispatch-function
          (lambda (_tl args)
            (funcall (car args) "async-remote")
            (cons 'handled t)))
         (copy (gptel-agent--contextualize-tool tool)))
    (funcall (gptel-tool-function copy) (lambda (r) (setq replied r)))
    (should (equal replied "async-remote"))
    (should-not body-ran)))

(ert-deftest gptel-agent-tools-dispatch-configured-late ()
  ;; Like the context function: the copy is made while no dispatcher is
  ;; configured, and setting one later reaches calls through it.
  (let* ((gptel--known-tools nil)
         (tool (gptel-make-tool :name "DispProbe" :description "p" :args nil
                                :function (lambda () "local")))
         (copy (let ((gptel-agent-tool-dispatch-function nil))
                 (gptel-agent--contextualize-tool tool))))
    (let ((gptel-agent-tool-dispatch-function nil))
      (should (equal (funcall (gptel-tool-function copy)) "local")))
    (let ((gptel-agent-tool-dispatch-function
           (lambda (_tl _args) (cons 'handled "remote"))))
      (should (equal (funcall (gptel-tool-function copy)) "remote")))))

(ert-deftest gptel-agent-tools-contextualize-tools-specs ()
  ;; Structs and resolvable names are wrapped; exempt tools and specs that
  ;; do not resolve pass through untouched -- the latter for
  ;; `gptel--apply-preset' to resolve, and such a tool runs unconfined.
  (let* ((gptel--known-tools nil)
         (real (gptel-make-tool :name "CtxReal" :description "r" :args nil
                                :function #'ignore))
         (exempt (gptel-make-tool :name "Agent" :description "a" :args nil
                                  :function #'ignore))
         (out (gptel-agent--contextualize-tools
               (list real "CtxReal" "NoSuchToolXyz" exempt))))
    (pcase-let ((`(,w-struct ,w-name ,missing ,kept) out))
      (should (gptel-tool-p w-struct))
      (should-not (eq w-struct real))
      (should-not (eq (gptel-tool-function w-struct) (gptel-tool-function real)))
      (should (gptel-tool-p w-name))
      (should (equal (gptel-tool-name w-name) "CtxReal"))
      (should-not (eq (gptel-tool-function w-name) (gptel-tool-function real)))
      (should (equal missing "NoSuchToolXyz"))
      (should (eq kept exempt)))))

(ert-deftest gptel-agent-tools-context-confines-read ()
  ;; End to end over the real Read tool: a relative path resolves inside
  ;; the context, not against the caller's own directory.
  (gptel-agent-tools-tests--in-temp-dir
    (let* ((ctx (file-name-as-directory (expand-file-name "ctx" dir)))
           (copy (gptel-agent--contextualize-tool (gptel-get-tool "Read"))))
      (make-directory ctx)
      (let ((default-directory ctx))
        (gptel-agent-tools-tests--write "probe.txt" "ctx-probe\n"))
      ;; Without a context the relative name misses (nothing at dir/probe.txt).
      (let ((gptel-agent-execution-context-function nil))
        (should-error (funcall (gptel-tool-function copy) "probe.txt")))
      ;; With one, it reads the file inside the context.  (Strict off:
      ;; this drives the BODY over the context to show which directory
      ;; relative names resolve against -- the legacy fail-open path.)
      (let ((gptel-agent-execution-context-function (lambda () ctx))
            (gptel-agent-execution-context-strict nil))
        (should (string-match-p "ctx-probe"
                                (funcall (gptel-tool-function copy)
                                         "probe.txt")))))))

;;;; Path rebasing (the absolute-path escape)

;; Inside a remote `default-directory' (an execution context), an absolute
;; LOCAL path ignores the remote prefix entirely and acts on the host --
;; only relative names follow `default-directory'.  `gptel-agent--rebase-path'
;; closes that; these tests pin the helper's contract and, via redirection
;; stubs, that every file-taking tool acts on the helper's RESULT rather
;; than its input.

(ert-deftest gptel-agent-tools-rebase-path-contract ()
  (require 'tramp)
  (let ((default-directory "/ssh:h:/tmp/"))
    ;; Absolute local names gain the remote prefix.
    (should (equal (gptel-agent--rebase-path "/etc/hostname")
                   "/ssh:h:/etc/hostname"))
    ;; Relative and already-remote names pass through.
    (should (equal (gptel-agent--rebase-path "foo.el") "foo.el"))
    (should (equal (gptel-agent--rebase-path "/ssh:h:/etc/hostname")
                   "/ssh:h:/etc/hostname"))
    (should-not (gptel-agent--rebase-path nil)))
  ;; Under a local default-directory the helper is inert.
  (gptel-agent-tools-tests--in-temp-dir
    (should (equal (gptel-agent--rebase-path "/etc/hostname") "/etc/hostname"))
    (should (equal (gptel-agent--rebase-path "foo.el") "foo.el"))))

(ert-deftest gptel-agent-tools-rebase-read-routed ()
  (gptel-agent-tools-tests--in-temp-dir
    (let ((real (gptel-agent-tools-tests--write "real.txt" "real-content\n")))
      (cl-letf (((symbol-function 'gptel-agent--rebase-path)
                 (lambda (_) real)))
        (should (string-match-p "real-content"
                                (gptel-agent--read-file-lines "phantom.txt")))))))

(ert-deftest gptel-agent-tools-rebase-edit-routed ()
  (gptel-agent-tools-tests--in-temp-dir
    (let ((real (gptel-agent-tools-tests--write "real.txt" "hello\n")))
      (cl-letf (((symbol-function 'gptel-agent--rebase-path)
                 (lambda (_) real)))
        (gptel-agent--edit-files "phantom.txt" "hello" "bye"))
      (should (equal (gptel-agent-tools-tests--slurp real) "bye\n")))))

(ert-deftest gptel-agent-tools-rebase-insert-routed ()
  (gptel-agent-tools-tests--in-temp-dir
    (let ((real (gptel-agent-tools-tests--write "real.txt" "hello\n")))
      (cl-letf (((symbol-function 'gptel-agent--rebase-path)
                 (lambda (_) real)))
        (gptel-agent--insert-in-file "phantom.txt" 0 "top\n"))
      (should (equal (gptel-agent-tools-tests--slurp real) "top\nhello\n")))))

(ert-deftest gptel-agent-tools-rebase-write-routed-joined ()
  ;; Write must rebase the JOINED path: an absolute `filename' argument
  ;; makes `expand-file-name' ignore the directory argument, so rebasing
  ;; only the directory (the old behavior) still escaped.
  (gptel-agent-tools-tests--in-temp-dir
    (let ((real (expand-file-name "real.txt" dir))
          (joined nil))
      (cl-letf (((symbol-function 'gptel-agent--rebase-path)
                 (lambda (p) (setq joined p) real)))
        (gptel-agent--write-file dir "/phantom/abs.txt" "written\n"))
      ;; The helper saw the joined name, with the absolute filename having
      ;; overridden the directory -- exactly the old escape's shape.
      (should (equal joined "/phantom/abs.txt"))
      (should (equal (gptel-agent-tools-tests--slurp real) "written\n")))))

(ert-deftest gptel-agent-tools-rebase-mkdir-routed ()
  (gptel-agent-tools-tests--in-temp-dir
    (let ((real (expand-file-name "made" dir)))
      (cl-letf (((symbol-function 'gptel-agent--rebase-path)
                 (lambda (_) real)))
        (gptel-agent--make-directory "/phantom" "sub"))
      (should (file-directory-p real)))))

(ert-deftest gptel-agent-tools-rebase-glob-routed ()
  ;; Not `skip-unless': it SKIPs spuriously under guilemacs batch ERT.
  (when (executable-find "tree")
    (gptel-agent-tools-tests--in-temp-dir
      (gptel-agent-tools-tests--write "real-target.txt" "x\n")
      (cl-letf (((symbol-function 'gptel-agent--rebase-path)
                 (lambda (_) dir)))
        (should (string-match-p "real-target"
                                (gptel-agent--glob "real-target*" "/phantom")))))))

(ert-deftest gptel-agent-tools-rebase-grep-routed ()
  (gptel-agent-tools-tests--in-temp-dir
    (gptel-agent-tools-tests--write "real.txt" "needle-xyz\n")
    (cl-letf (((symbol-function 'gptel-agent--rebase-path)
               (lambda (_) dir)))
      (should (string-match-p "needle-xyz"
                              (gptel-agent--grep "needle-xyz" "/phantom"))))))

;;;; Eval retargeting (gptel-agent-eval-function)

;; The Eval tool is async so a retargeted evaluation can complete from a
;; process filter; the local path calls the callback immediately.  The
;; handler contract: return non-nil having taken responsibility for calling
;; the callback exactly once, or return nil without touching it.

(ert-deftest gptel-agent-tools-eval-local-fallback ()
  ;; No handler configured: local evaluation, immediate callback.
  (let ((gptel-agent-eval-function nil)
        (replied nil))
    (gptel-agent--eval (lambda (r) (setq replied r)) "(+ 2 3)")
    (should (equal replied "Result:\n5"))))

(ert-deftest gptel-agent-tools-eval-local-captures-output ()
  (let ((gptel-agent-eval-function nil)
        (replied nil))
    (gptel-agent--eval (lambda (r) (setq replied r)) "(princ \"hi\")")
    (should (string-match-p "STDOUT:\nhi" replied))))

(ert-deftest gptel-agent-tools-eval-local-reports-errors ()
  (let ((gptel-agent-eval-function nil)
        (replied nil))
    (gptel-agent--eval (lambda (r) (setq replied r)) "(error \"boom\")")
    (should (string-match-p "Error: eval failed" replied))))

(ert-deftest gptel-agent-tools-eval-handler-takes-over ()
  ;; A handler that returns non-nil owns the evaluation: the expression is
  ;; NOT evaluated locally (it would signal), and the callback receives
  ;; whatever the handler sent.
  (let* ((seen nil) (replied nil)
         (gptel-agent-eval-function
          (lambda (cb expr)
            (setq seen expr)
            (funcall cb "remote-result")
            t)))
    (gptel-agent--eval (lambda (r) (setq replied r)) "(error \"never runs\")")
    (should (equal seen "(error \"never runs\")"))
    (should (equal replied "remote-result"))))

(ert-deftest gptel-agent-tools-eval-handler-declines ()
  ;; A handler returning nil leaves evaluation local.
  (let* ((asked nil) (replied nil)
         (gptel-agent-eval-function
          (lambda (_cb _expr) (setq asked t) nil)))
    (gptel-agent--eval (lambda (r) (setq replied r)) "(+ 20 22)")
    (should asked)
    (should (equal replied "Result:\n42"))))

(ert-deftest gptel-agent-tools-eval-dispatch-error-reported ()
  ;; A handler that signals must not kill the (async) tool call silently:
  ;; the error comes back through the callback for the model to read.
  (let* ((gptel-agent-eval-function (lambda (_cb _expr) (error "daemon down")))
         (replied nil))
    (gptel-agent--eval (lambda (r) (setq replied r)) "(+ 1 1)")
    (should (string-match-p "eval dispatch failed" replied))
    (should (string-match-p "daemon down" replied))))

;; The two tests that used to sit here pinned `gptel-agent-tool-ledger-alist'
;; / `-path' against the bodies' own ledger calls, because an out-of-process
;; runner had to re-derive the policy and the two encodings could drift apart
;; in silence.  The wrapper is now the only place the ledger is applied, so
;; there is no second encoding to pin: the alist does not describe what the
;; bodies do, it is what happens.

;;;; Url tools: libxml guard and the fetch error path

(defmacro gptel-agent-tools-tests--with-libxml (available &rest body)
  "Run BODY with `libxml-available-p' reporting AVAILABLE.
Controls the guard explicitly so the suite's verdicts do not depend on
which Emacs runs it (stock with libxml2, stock without, guilemacs)."
  (declare (indent 1))
  `(cl-letf (((symbol-function 'libxml-available-p)
              (lambda () ,available)))
     ,@body))

(ert-deftest gptel-agent-tools-url-guard-refuses-without-libxml ()
  "All three url tools report a readable error instead of fetching."
  (gptel-agent-tools-tests--with-libxml nil
    (cl-letf (((symbol-function 'url-retrieve)
               (lambda (&rest _) (ert-fail "url-retrieve reached past the guard"))))
      (dolist (call '((gptel-agent--web-search-eww "WebSearch" "query")
                     (gptel-agent--read-url "WebFetch" "https://example.com")
                     (gptel-agent--yt-read-url "YouTube"
                                               "https://youtube.com/watch?v=x")))
        (pcase-let ((`(,fn ,name ,arg) call)
                    (results nil))
          (funcall fn (lambda (r) (push r results)) arg)
          (should (= 1 (length results)))
          (should (string-match-p "requires HTML/XML parsing" (car results)))
          (should (string-match-p name (car results))))))))

(ert-deftest gptel-agent-tools-url-guard-inert-when-available ()
  "With libxml available the guard lets the fetch proceed."
  (gptel-agent-tools-tests--with-libxml t
    (let (fetched)
      (cl-letf (((symbol-function 'gptel-agent--fetch-with-timeout)
                 (lambda (url &rest _) (setq fetched url) nil)))
        (gptel-agent--read-url #'ignore "https://example.com")
        (should (equal fetched "https://example.com"))))))

(defun gptel-agent-tools-tests--fetch-sync (url-cb)
  "Drive `gptel-agent--fetch-with-timeout' with a synchronous fake url stack.
URL-CB is the callback under test.  Returns (RESULTS . BUFFER-LIVE-P):
every tool-callback invocation in order, and whether the fake response
buffer survived."
  (let (results resp-buf)
    (cl-letf (((symbol-function 'url-retrieve)
               (lambda (_url cb &optional cbargs _silent)
                 (setq resp-buf (generate-new-buffer " *fake-url-response*"))
                 (with-current-buffer resp-buf
                   (apply cb nil cbargs))
                 resp-buf)))
      (gptel-agent--fetch-with-timeout
       "https://example.invalid" url-cb
       (lambda (r) (push r results)) "Test fetch"))
    (cons (nreverse results) (buffer-live-p resp-buf))))

(ert-deftest gptel-agent-tools-fetch-error-reports-and-cleans-up ()
  "A signal out of the url callback reports through the tool callback.
This is the shape that used to wedge the request: the error escaped
into the process filter after the timer was already cancelled, so no
path was left that could complete the tool call."
  (pcase-let ((`(,results . ,live)
               (gptel-agent-tools-tests--fetch-sync
                (lambda (_cb) (error "Unbound variable: libxml-parse-html-region")))))
    (should (= 1 (length results)))
    (should (string-match-p "Error: Test fetch failed with error" (car results)))
    (should (string-match-p "libxml-parse-html-region" (car results)))
    (should-not live)))

(ert-deftest gptel-agent-tools-fetch-reports-at-most-once ()
  "A callback that reports and then signals produces exactly one result."
  (pcase-let ((`(,results . ,live)
               (gptel-agent-tools-tests--fetch-sync
                (lambda (cb) (funcall cb "ok") (error "after the fact")))))
    (should (equal results '("ok")))
    (should-not live)))

(provide 'gptel-agent-tools-tests)
;;; gptel-agent-tools-tests.el ends here
