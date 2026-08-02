;;; gptel-agent-agents-tests.el --- Tests for agent/tool coherence  -*- lexical-binding: t; -*-

;; Copyright (C) 2025  Karthik Chikmagalur

;; This program is free software; you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;;; Commentary:

;; ERT suites over the agent definitions and the shared per-tool
;; documentation they assemble via {{TOOLS}}.  No LLM backend is required:
;; the tests expand the agent bodies with `gptel-agent-update' and assert on
;; the resulting system prompts.
;;
;; The invariant worth the most here is `...-no-undeclared-tool-documented'.
;; Agent bodies used to carry a hand-written <tool> block per tool, and they
;; drifted: `executor' documented a "Search" tool that was never registered,
;; for months, because nothing checked the bodies against the tool registry.
;; Generating the blocks from each agent's own `tools:' list makes that
;; unrepresentable, and this suite is what keeps it that way.
;;
;; Unlike gptel-agent-tools-tests.el, this file DOES load gptel-agent.el --
;; the assembly under test lives there.
;;
;; Run with test/run.sh, or:
;;
;;   <emacs> --batch -L <gptel> -L <gptel-agent> \
;;     -l test/gptel-agent-agents-tests.el \
;;     -f ert-run-tests-batch-and-exit

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'gptel-agent)

;;;; Fixtures

(defvar gptel-agent-agents-tests--expanded nil
  "Cached result of expanding the shipped agents.  See `...--agents'.")

(defun gptel-agent-agents-tests--agents ()
  "Return the shipped agents with their templates expanded.

Computed once and cached.  `gptel-agent-update' is not cheap in a test
process: `gptel-agent--update-skills' evaluates `project-current' in a
`cl-loop' `with' clause, which runs even when the skill-dir list is empty
and shells out to git.  Calling it per test times the suite out.

Skill directories are bound to nil, and `project-current' stubbed, so the
expansion depends only on this repository and not on whatever skills or
VC state the machine running the tests happens to have."
  (or gptel-agent-agents-tests--expanded
      (setq gptel-agent-agents-tests--expanded
            (let ((gptel-agent-skill-dirs nil))
              (cl-letf (((symbol-function 'project-current) #'ignore))
                (gptel-agent-update))))))

(defmacro gptel-agent-agents-tests--with-agents (&rest body)
  "Bind `agents' to the expanded shipped agents, then run BODY."
  (declare (indent 0))
  `(let ((agents (gptel-agent-agents-tests--agents)))
     (ignore agents)
     ,@body))

(defun gptel-agent-agents-tests--blocks (system)
  "Return the tool names documented by `<tool>' blocks in SYSTEM."
  (let ((acc nil) (start 0))
    (while (string-match "<tool name=\"\\([^\"]+\\)\">" system start)
      (push (match-string 1 system) acc)
      (setq start (match-end 0)))
    (nreverse acc)))

(defun gptel-agent-agents-tests--declared (plist)
  "Return the tool names agent PLIST declares in its `tools:' frontmatter."
  (delete-dups
   (apply #'append
          (mapcar #'gptel-agent--tool-spec-names (plist-get plist :tools)))))

(defun gptel-agent-agents-tests--files ()
  "Return the shipped agent definition files."
  (let (files)
    (dolist (dir gptel-agent-dirs (nreverse files))
      (when (file-directory-p dir)
        (dolist (f (directory-files dir 'full "\\.\\(md\\|org\\)\\'"))
          (when (file-regular-p f) (push f files)))))))

(defun gptel-agent-agents-tests--uses-tools-template-p (file)
  "Return non-nil if agent FILE opts into the shared {{TOOLS}} blocks."
  (with-temp-buffer
    (insert-file-contents file)
    (save-excursion (search-forward "{{TOOLS}}" nil t))))

(defun gptel-agent-agents-tests--file-agent-name (file)
  "Return the name of the agent FILE defines.

`gptel-agent-read-file' would answer this properly, but it runs the
pure-Elisp YAML parser: about 2s per file under an interpreter, which on
top of the one-time expansion is enough to trip ERT's per-test timeout.
This mirrors that function's own rule -- the frontmatter `name:' if there
is one, otherwise the file's base name with spaces hyphenated -- using a
plain scan bounded to the frontmatter block."
  (with-temp-buffer
    (insert-file-contents file)
    (goto-char (point-min))
    (or (and (looking-at-p "^---[ \t]*$")
             (let ((end (save-excursion
                          (forward-line 1)
                          (re-search-forward "^---[ \t]*$" nil t))))
               (and end
                    (re-search-forward "^name:[ \t]*\\(.+?\\)[ \t]*$" end t)
                    (match-string 1))))
        (replace-regexp-in-string " " "-" (file-name-base file)))))

;;;; Tool documentation fragments

(ert-deftest gptel-agent-agents-tool-docs-load ()
  "Fragments load from `gptel-agent-tool-doc-dirs', and README is not one."
  (gptel-agent--update-tool-docs)
  (should gptel-agent--tool-docs)
  (should-not (assoc "README" gptel-agent--tool-docs))
  ;; Every fragment has a body.
  (pcase-dolist (`(,name . ,doc) gptel-agent--tool-docs)
    (should (stringp doc))
    (should (> (length doc) 0))
    (should-not (equal name ""))))

(ert-deftest gptel-agent-agents-tool-docs-name-registered-tools ()
  "Every fragment is named for a tool that actually exists.

A fragment whose filename does not match a registered tool is dead
weight: nothing will ever emit it.  That is how a typo silently costs you
the documentation you thought you wrote."
  (gptel-agent--update-tool-docs)
  (dolist (entry gptel-agent--tool-docs)
    (let ((name (car entry)))
      (should (equal (list name) (gptel-agent--tool-spec-names name))))))

;;;; Agent/tool coherence

(ert-deftest gptel-agent-agents-no-undeclared-tool-documented ()
  "No agent documents a tool it was not granted.

This is the `Search' regression guard.  It covers every shipped agent,
including those that do not use {{TOOLS}}, since a hand-written block can
go stale in any of them."
  (gptel-agent-agents-tests--with-agents
    (should agents)
    (pcase-dolist (`(,name . ,plist) agents)
      (let* ((declared (gptel-agent-agents-tests--declared plist))
             (documented (gptel-agent-agents-tests--blocks
                          (or (plist-get plist :system) "")))
             (undeclared (cl-set-difference documented declared :test #'equal)))
        (should (equal (cons name nil) (cons name undeclared)))))))

(ert-deftest gptel-agent-agents-every-declared-tool-documented ()
  "An agent using {{TOOLS}} documents every tool it declares."
  (gptel-agent-agents-tests--with-agents
    (let ((checked 0))
      (dolist (file (gptel-agent-agents-tests--files))
        (when (gptel-agent-agents-tests--uses-tools-template-p file)
          (let* ((name (gptel-agent-agents-tests--file-agent-name file))
                 (plist (cdr (assoc name agents)))
                 (declared (gptel-agent-agents-tests--declared plist))
                 (documented (gptel-agent-agents-tests--blocks
                              (or (plist-get plist :system) "")))
                 (missing (cl-set-difference declared documented :test #'equal)))
            ;; If the name scan ever disagreed with the loader, `declared'
            ;; and `documented' would both be empty and this would pass
            ;; while checking nothing.
            (should plist)
            (should declared)
            (cl-incf checked)
            (should (equal (cons name nil) (cons name missing))))))
      ;; Guard the guard: if the shipped agents stop using {{TOOLS}}, this
      ;; test would otherwise pass by checking nothing at all.
      (should (= checked 3)))))

(ert-deftest gptel-agent-agents-no-unexpanded-placeholders ()
  "No {{PLACEHOLDER}} survives into a shipped agent's system prompt.

{{TOOLS}} is expanded before {{AGENTS}} and {{SKILLS}} precisely so the
fragments it inserts (Skill.md holds {{SKILLS}}) are resolved by a later
pass.  Reorder those and this test fails."
  (gptel-agent-agents-tests--with-agents
    (pcase-dolist (`(,name . ,plist) agents)
      (let ((system (or (plist-get plist :system) "")))
        (should (equal (list name nil)
                       (list name (and (string-match "{{[A-Za-z_]+}}" system)
                                       (match-string 0 system)))))))))

;;;; Assembly

(ert-deftest gptel-agent-tools-system-message-orders-by-declaration ()
  "Blocks come out in the order the agent declared its tools."
  (gptel-agent--update-tool-docs)
  (let ((msg (gptel-agent--tools-system-message '("Bash" "Read" "Glob"))))
    (should (equal '("Bash" "Read" "Glob")
                   (gptel-agent-agents-tests--blocks msg)))))

(ert-deftest gptel-agent-tools-system-message-skips-undocumented ()
  "A tool with no fragment is left out instead of breaking assembly.

`Agent' is the standing example: its block stays in each agent's own body
because who an agent may delegate to is part of that agent's identity."
  (gptel-agent--update-tool-docs)
  (should-not (assoc "Agent" gptel-agent--tool-docs))
  (should (equal '("Read")
                 (gptel-agent-agents-tests--blocks
                  (gptel-agent--tools-system-message '("Agent" "Read"))))))

(ert-deftest gptel-agent-tools-system-message-tolerates-unknown-spec ()
  "An unresolvable tools: entry yields nothing rather than signalling."
  (gptel-agent--update-tool-docs)
  (should-not (gptel-agent--tool-spec-names "NoSuchToolExists"))
  (should (equal '("Read")
                 (gptel-agent-agents-tests--blocks
                  (gptel-agent--tools-system-message
                   '("NoSuchToolExists" "Read"))))))

(ert-deftest gptel-agent-tools-system-message-expands-categories ()
  "A category name stands for every tool in it, deduplicated.

`introspector' declares its tools this way, so category specs have to
resolve rather than be skipped as unknown."
  (gptel-agent--update-tool-docs)
  (let ((names (gptel-agent--tool-spec-names "gptel-agent")))
    (should (member "Read" names))
    (should (member "Bash" names))
    ;; A category plus one of its own members must not double up.
    (should (equal (gptel-agent-agents-tests--blocks
                    (gptel-agent--tools-system-message '("gptel-agent")))
                   (gptel-agent-agents-tests--blocks
                    (gptel-agent--tools-system-message
                     '("gptel-agent" "Read")))))))

;;;; Execution context in registered presets

(ert-deftest gptel-agent-agents-preset-tools-contextualized ()
  "The registered preset's :tools carry execution-context wrappers.

`gptel-agent--preset-spec' wraps at registration because the context is
resolved lazily at call time; this test drives that registered copy end
to end -- with no context function it behaves like the registry tool,
and configuring one afterward confines it with no re-registration."
  (gptel-agent-agents-tests--with-agents
    (let* ((spec (gptel-get-preset 'gptel-agent))
           (tools (cl-remove-if-not #'gptel-tool-p
                                    (flatten-list (plist-get spec :tools))))
           (read-copy (cl-find "Read" tools :key #'gptel-tool-name
                               :test #'equal)))
      ;; A confinable tool is baked in as a wrapped copy of the registry
      ;; struct, not as a name for `gptel--apply-preset' to resolve.
      (should read-copy)
      (should-not (eq read-copy (gptel-get-tool "Read")))
      (should-not (eq (gptel-tool-function read-copy)
                      (gptel-tool-function (gptel-get-tool "Read"))))
      ;; Setting a context function AFTER registration confines calls
      ;; through the already-registered copy.
      (let ((dir (file-name-as-directory
                  (make-temp-file "gptel-agent-ctx" t))))
        (unwind-protect
            (progn
              (with-temp-buffer
                (insert "ctx-probe\n")
                (write-region nil nil (expand-file-name "probe.txt" dir)
                              nil 'silent))
              ;; Strict off: the probe drives the BODY over the context
              ;; to show the registered copy picked the binding up; the
              ;; strict path itself is covered by the tools suite.
              (let ((gptel-agent-execution-context-function (lambda () dir))
                    (gptel-agent-execution-context-strict nil))
                (should (string-match-p
                         "ctx-probe"
                         (funcall (gptel-tool-function read-copy)
                                  "probe.txt")))))
          (delete-directory dir t))))))

(provide 'gptel-agent-agents-tests)
;;; gptel-agent-agents-tests.el ends here
