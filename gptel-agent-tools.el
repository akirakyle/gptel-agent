;;; gptel-agent-tools.el --- LLM tools for gptel-agent     -*- lexical-binding: t; -*-

;; Copyright (C) 2025  Karthik Chikmagalur

;; Author: Karthik Chikmagalur <karthikchikmagalur@gmail.com>
;; Keywords:

;; This program is free software; you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;; This program is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.

;; You should have received a copy of the GNU General Public License
;; along with this program.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; Adds the following gptel tools.
;; System:
;; - "Bash"           : Execute a Bash command.
;;
;; Web:
;; - "WebSearch"             : Search the web for the first five results to a query.
;; - "Read"               : Fetch and read the contents of a URL.
;; - "YouTube"       : Find the description and video transcript for a youtube video.
;;
;; Filesystem:
;; - "Mkdir"  : Create a new directory.
;; - "Glob"      : Find files matching a glob pattern
;; - "Grep"      : Grep for text in file(s).
;; - "Read" : Read a specific line range from a file.
;; - "Insert"  : Insert text at a specific line number in a file.
;; - "Edit"      : Replace text in a file by exact string match.
;; - "Write"      : Create a new file with content.

;;; Code:



(require 'gptel)
(require 'eww)
(require 'url-http)
(eval-when-compile (require 'cl-lib))

(declare-function org-escape-code-in-region "org-src")
(declare-function gptel-agent-read-file "gptel-agent")
(declare-function gptel-agent--plist-without "gptel-agent")

(defvar url-http-end-of-headers)
(defvar gptel-agent--agents)
(defvar gptel-agent--skills)
(defconst gptel-agent--hrule
  (propertize "\n" 'face '(:inherit shadow :underline t :extend t)))

;;; Customizable variables
(defcustom gptel-agent-read-file-size-threshold 400
  "Maximum file size in KB above which the \"Read\" tool refuses to read
the entire file and requires a line range.

Default: 400 KB."
  :type 'integer
  :group 'gptel-agent)

(defcustom gptel-agent-truncate-threshold 50000
  "Size in characters above which a tool result is spilled to a temp file.

Tool results (from Grep, Glob and Bash) larger than this are written to
a temporary file and replaced with a truncated preview that the model
must `Read' back.  Results at or below this size are returned inline.

Inline results are immediately actionable, so prefer them: raising this
keeps more results inline at the cost of context-window space.  Lower it
if the model in use has a small context window.

Default: 50000 characters."
  :type 'integer
  :group 'gptel-agent)

(defcustom gptel-agent-bash-timeout 120
  "Timeout in seconds for Bash commands run by the agent.

A command that runs longer than this is killed and its partial output
reported, so a hung or runaway command cannot stall the agent loop.

Default: 120 seconds."
  :type 'integer
  :group 'gptel-agent)

(defcustom gptel-agent-execution-context-function nil
  "Function returning the directory agent tool calls should run in.

When nil (the default), tools run wherever the chat buffer lives and
this feature is inert.

When set, it is called with no arguments in the chat buffer each time an
agent tool call is dispatched, and should return a directory -- possibly
a TRAMP remote directory -- or nil.  A returned directory is bound as
`default-directory' around the tool call and marks the call as
CONFINED: it is how `gptel-agent-tool-dispatch-function' learns where
the call belongs, and by default a confined call must be taken by that
dispatcher or it signals (see
`gptel-agent-execution-context-strict').  Only with strict mode
disabled does the tool body itself run over the returned directory --
with a TRAMP container method this confines the body's file
operations and processes to the container, fail-open.  Returning nil
leaves that call unconfined.

The function is consulted per call rather than once per session, so it
can key the context off the chat buffer's location -- for example,
mapping the buffer's project directory to the container serving that
project.

Tools named in `gptel-agent-execution-context-exempt-tools' always run
unconfined.  Note the boundary this draws: relative paths and processes
follow `default-directory' into the context, but a tool handed an
absolute local path still acts on it directly."
  :type '(choice (const :tag "No confinement" nil) function)
  :group 'gptel-agent)

(defcustom gptel-agent-execution-context-exempt-tools
  '("Agent" "Eval" "Diagnostics" "TodoWrite" "Skill"
    "WebSearch" "WebFetch" "YouTube")
  "Tools that always run outside any execution context.

These are the tools whose subject is the Emacs session, the agent
harness, or the network rather than the working tree: delegation
\(\"Agent\" -- the sub-agent's request must start on the host; the
sub-agent's own tools are confined individually), Elisp evaluation and
diagnostics in the running session (\"Eval\", \"Diagnostics\"),
session bookkeeping (\"TodoWrite\", \"Skill\"), and the url-retrieve
tools (\"WebSearch\", \"WebFetch\", \"YouTube\" -- the url stack lives
host-side, and none of them takes a file path, so a directory binding
confines nothing).  Binding `default-directory' to a remote context
around these confines nothing and can misdirect host-side work.

The exemption is a commitment, not a leftover: every tool is either
exempt here or must be taken by `gptel-agent-tool-dispatch-function'
when a context is in force (see
`gptel-agent-execution-context-strict').  A new tool that is neither
fails closed at first confined use, which is the intended pressure to
classify it.

\"Eval\" has its own confinement seam: `gptel-agent-eval-function' can
retarget evaluation to another Emacs instance entirely, which is
stronger than any directory binding.

See `gptel-agent-execution-context-function'."
  :type '(repeat string)
  :group 'gptel-agent)

(defcustom gptel-agent-execution-context-strict t
  "Non-nil means a confined tool call must be dispatched, or it errors.

When the execution context function returns a context for a call and
no dispatcher takes it (`gptel-agent-tool-dispatch-function' unset, or
it declines), the call signals an error instead of running the tool
body with `default-directory' bound to the context.

Running the body over the context -- typically a TRAMP remote
directory -- is fail-open confinement: it holds only while every file
operation in the body consults file name handlers, and its transfer
machinery (coding negotiation, base64 fallbacks, one shared connection)
diverges observably from an in-container runner.  A divergence between
two servicing paths for the same call is a correctness and security
surface, so the default refuses the weaker path outright: a confined
call is serviced inside the boundary or not at all.

Set to nil only for a deliberately TRAMP-serviced setup with no
runner, accepting the fail-open trade."
  :type 'boolean
  :group 'gptel-agent)

(defcustom gptel-agent-eval-function nil
  "Function that evaluates the Eval tool's expressions elsewhere.

When nil (the default), Eval expressions are evaluated in this Emacs.

When set, it is called with CALLBACK and EXPRESSION (the expression as
a string) in the chat buffer each time the Eval tool runs.  If it
returns non-nil, it has taken responsibility for evaluating EXPRESSION
and must arrange for CALLBACK to be called exactly once with the result
text; it must not call CALLBACK when returning nil.  If it returns nil,
the expression is evaluated locally as usual.

Deciding per call, in the chat buffer, lets the function key the target
off the buffer's location -- for example, sending expressions from a
chat inside a project to a dedicated development instance of Emacs for
that project (which the agent may inspect, mutate and even crash) while
chats elsewhere keep evaluating locally.  This is the Eval counterpart
of `gptel-agent-execution-context-function'."
  :type '(choice (const :tag "Evaluate locally" nil) function)
  :group 'gptel-agent)

(defcustom gptel-agent-tool-dispatch-function nil
  "Function that runs whole tool calls somewhere else entirely.

When nil (the default), tool bodies run in this Emacs (inside the
execution context's `default-directory' binding, if any).

When set, it is called with TOOL (the `gptel-tool' struct) and ARGS --
the exact argument list the tool's function would receive, including
the leading callback for an async tool -- in the chat buffer, with
`default-directory' already bound to the execution context.  Return
nil to decline: outside any execution context the tool's own function
then runs locally as usual, but a declined call INSIDE a context
signals instead of running the body over it (see
`gptel-agent-execution-context-strict').  To own the call, return a
cons cell (handled . RESULT): for a sync tool RESULT is used as the
tool call's result; for an async tool the function must have arranged
for the callback to be called exactly once, and RESULT is ignored.

This is the whole-body counterpart of
`gptel-agent-execution-context-function': instead of confining a
locally-running body through a remote `default-directory' (fail-open --
an operation that resolves paths without consulting file name handlers
escapes silently), a dispatcher can marshal the call to a runner inside
the boundary, where escapes are impossible by construction.  Tools
named in `gptel-agent-execution-context-exempt-tools' never reach this
function."
  :type '(choice (const :tag "Run tool bodies locally" nil) function)
  :group 'gptel-agent)

(defcustom gptel-agent-file-query-function nil
  "Function answering questions about a file where the tools run.

When nil (the default), these questions are answered by reading this
Emacs's own filesystem, as they always have.

Two things ask about a file from OUTSIDE the tool body, and so are not
reached by `gptel-agent-execution-context-function' (which binds
`default-directory' inside the tool's own function) or by
`gptel-agent-tool-dispatch-function' (which marshals the body itself):

- confirmation previews, which render in the chat buffer before the
  call runs;
- the read-before-write ledger, which must hash the file the call is
  about before and after that call.

Both would otherwise consult THIS machine at whatever path the model
named, even when the call they concern runs somewhere else entirely --
so the preview would show a same-named local file, and the ledger would
guard one.  Setting this function sends both questions wherever the
tool itself runs.

It is called with OP and PATH.  Return nil to decline, and the question
is answered locally as usual.  To own it, return a cons cell (handled
. VALUE).  OP is one of:

  `contents'  VALUE is the file's text, or nil if it cannot be read.
  `facts'     VALUE is a plist (:exists BOOL :regular BOOL :truename
              STRING :hash STRING-or-nil), where :hash is a content
              hash by the same recipe as
              `gptel-agent--file-content-hash'.

Answer every OP: a decline is \"read this machine instead\", which for
the ledger means guarding the wrong file rather than falling back to
something safe.

This is the out-of-body counterpart of
`gptel-agent-tool-dispatch-function'."
  :type '(choice (const :tag "Read files locally" nil) function)
  :group 'gptel-agent)

(defcustom gptel-agent-preset nil
  "gptel preset to apply when calling sub-agents.

If you want sub-agent calls to use a different backend or (typically
smaller or cheaper) model from the main LLM in use, you can specify it
here, along with any other gptel settings.

It can specified as the name (a symbol) of a preset defined with
`gptel-make-preset', or as a plist with preset keys like :backend and
:model.  See this function for recognized keys and types.

Note that you can also specify these parameters per-agent in the agent
files, in the Markdown frontmatter or Org properties.  Agent-specific
parameters take precedence over this value."
  :type '(choice (symbol :tag "Name of preset")
                 (plist  :tag "Preset plist spec"))
  :group 'gptel-agent)

;;; Tool use preview
(defun gptel-agent--confirm-overlay (from to &optional no-hide)
  "Set up tool call preview overlay FROM TO.

If NO-HIDE is non-nil, don't hide the overlay body by default."
  (let ((ov (make-overlay from to nil t)))
    (overlay-put ov 'evaporate t)
    (overlay-put ov 'gptel-agent-tool t)
    (overlay-put ov 'priority 10)
    (overlay-put ov 'keymap
                 (make-composed-keymap
                  (define-keymap
                    "n"     'gptel-agent--next-overlay
                    "p"     'gptel-agent--previous-overlay
                    "q"     'gptel--reject-tool-calls
                    "<tab>" 'gptel-agent--cycle-overlay
                    "TAB"   'gptel-agent--cycle-overlay)
                  gptel-tool-call-actions-map))
    (unless no-hide
      (gptel-agent--cycle-overlay ov))
    ov))

(defun gptel-agent--cycle-overlay (ov)
  "Cycle tool call preview overlay OV at point."
  (interactive (list (cdr (get-char-property-and-overlay
                           (point) 'gptel-agent-tool))))
  (save-excursion
    (goto-char (overlay-start ov))
    (let ((line-end (line-end-position))
          (end      (overlay-end ov)))
      (pcase-let ((`(,value . ,hide-ov)
                   (get-char-property-and-overlay line-end 'invisible)))
        (if (and hide-ov (eq value t))
            (delete-overlay hide-ov)
          (unless hide-ov (setq hide-ov (make-overlay line-end (1- end) nil t)))
          (overlay-put hide-ov 'evaporate t)
          (overlay-put hide-ov 'invisible t)
          (overlay-put hide-ov 'before-string " ▼"))))))

(defun gptel-agent--next-overlay ()
  "Jump to the next `gptel-agent' tool overlay."
  (interactive)
  (when-let* ((ov (cdr (get-char-property-and-overlay
                        (point) 'gptel-agent-tool)))
              (end (overlay-end ov)))
    (when (get-char-property end 'gptel-tool)
      (goto-char end))))

(defun gptel-agent--previous-overlay ()
  "Jump to the previous `gptel-agent' tool overlay."
  (interactive)
  (when-let* ((ov (cdr (get-char-property-and-overlay
                        (1- (point)) 'gptel-agent-tool))))
    (goto-char (overlay-start ov))))

(defsubst gptel-agent--block-bg ()
  "Return a background face suitable for displaying code."
  (cond
   ((derived-mode-p 'org-mode) 'org-block)
   ((derived-mode-p 'markdown-mode) 'markdown-code-face)
   (t `( :background ,(face-attribute 'mode-line-inactive :background)
         :extend t))))

(defun gptel-agent--fontify-block (path-or-mode start end)
  "Fontify region from START to END.

Fontification is assuming it is the contents of file PATH-OR-MODE (if it
is a string), or major-mode (if it is a symbol).  Applied font-lock-face
properties persist through refontification."
  (let ((lang-mode)                     ; (org-src-get-lang-mode lang)
        (org-buffer (current-buffer)))
    (with-temp-buffer
      (insert-buffer-substring-no-properties org-buffer start end)
      (insert " ")                      ; Add space to ensure property change
      (delay-mode-hooks
        (if (symbolp path-or-mode)
            (setq lang-mode path-or-mode)
          (let ((buffer-file-name path-or-mode))
            (setq lang-mode
                  (or (cdr (assoc-string
                            (concat
                             "\\." (file-name-extension path-or-mode) "\\'")
                            auto-mode-alist))
                      (progn (set-auto-mode t) major-mode)))))
        (funcall lang-mode))
      (font-lock-ensure)
      (let ((pos (point-min)))
        (while (< pos (1- (point-max))) ; Skip the added space
          (let* ((next (next-property-change pos nil (1- (point-max))))
                 (face-prop (get-text-property pos 'face)))
            (when face-prop
              (put-text-property
               (+ start (- pos (point-min)))
               (+ start (- (or next (1- (point-max))) (point-min)))
               'font-lock-face face-prop org-buffer))
            (setq pos (or next (1- (point-max))))))))))

;;; System tools
;; "Execute Bash commands to inspect files and system state.

;; This tool provides access to a Bash shell with GNU coreutils (or equivalents)
;; available. You can use any standard Linux commands including: cd, ls, file, cat,
;; grep, awk, sed, head, tail, wc, find, sort, uniq, cut, tr, and more.

;; PURPOSE:
;; - Efficiently inspect files and system state WITHOUT consuming excessive
;; tokens. This is preferred over reading entire large files.
;; - Modify files or system state as appropriate, using cp, mv, rm, patch,
;; git subcommands (git log, commit, branch and more) and so on.

;; BEST PRACTICES:
;; - Use pipes to combine commands: 'cat file.log | grep ERROR | tail -20'
;; - For large files, use head/tail: 'head -50 file.txt' or 'tail -100 file.log'
;; - Use grep with context: 'grep -A 5 -B 5 pattern file.txt'
;; - Check file sizes first: 'wc -l file.txt' before reading
;; - Use file command to identify file types: 'file *'
;; - Combine with other tools: 'find . -name \"*.el\" | head -10'

;; EXAMPLES:
;; - List files with details: 'ls -lah /path/to/dir'
;; - Print lines 25-35 of a long file/stream: 'sed -n \"25,35p\" app.log'
;; - Find recent errors: 'grep -i error /var/log/app.log | tail -20'
;; - Check file type: 'file document.pdf'
;; - Count lines: 'wc -l *.txt'
;; - Search with context: 'grep -A 3 \"function foo\" script.sh'

;; The command will be executed in the current working directory. Output is
;; returned as a string. Long outputs should be filtered/limited using pipes."

;; - Can run commands in background with `run_in_background: true`
;; - Default timeout is 2 minutes (120000ms), max is 10 minutes

(defun gptel-agent--eval-elisp-preview-setup (arg-values _info)
  "Setup preview overlay for Elisp evaluation tool call.

ARG-VALUES is the list of arguments for the tool call."
  (let ((expr (car arg-values))
        (from (point)) (inner-from))
    (insert
     "(" (propertize "Eval" 'font-lock-face 'font-lock-keyword-face)
     ")\n")
    (setq inner-from (point))
    (insert expr)
    (gptel-agent--fontify-block 'emacs-lisp-mode inner-from (point))
    ;; (add-text-properties inner-from (point) '(line-prefix "  " wrap-prefix "  "))
    (insert "\n\n")
    (font-lock-append-text-property
     inner-from (1- (point)) 'font-lock-face (gptel-agent--block-bg))
    (gptel-agent--confirm-overlay from (point) t)))

(defun gptel-agent--execute-bash-preview-setup (arg-values _info)
  "Setup preview overlay for Bash command execution tool call.

ARG-VALUES is the list of arguments for the tool call."
  (let ((command (car arg-values))
        (from (point)) (inner-from))
    (insert
     "(" (propertize "Bash" 'font-lock-face 'font-lock-keyword-face)
     ;; Show where the command will actually run: under an execution
     ;; context this is the confined (remote) directory, not the chat
     ;; buffer's own -- the confirmation must not claim the host when
     ;; the call is bound for a container.
     " in " (propertize (abbreviate-file-name (gptel-agent--execution-context))
                        'font-lock-face 'font-lock-string-face)
     ")\n")
    (setq inner-from (point))
    (insert command)
    (gptel-agent--fontify-block 'sh-mode inner-from (point))
    (insert "\n\n")
    (font-lock-append-text-property
     inner-from (1- (point)) 'font-lock-face (gptel-agent--block-bg))
    (gptel-agent--confirm-overlay from (point) t)))

(defun gptel-agent--execute-bash (callback command)
  "Execute COMMAND asynchronously in bash and call CALLBACK with output.

CALLBACK is called with the command output string when the process
finishes.  COMMAND is the bash command string to execute.

Output larger than `gptel-agent-truncate-threshold' is spilled to a temp
file (see `gptel-agent--truncate-buffer') so a chatty command cannot
flood the context window.  A command that runs longer than
`gptel-agent-bash-timeout' seconds is killed and reported, so a hung or
runaway command cannot stall the agent loop."
  (let* ((output-buffer (generate-new-buffer " *gptel-agent-bash*"))
         (finished nil)                 ;guard against double callback
         (timer nil)
         (proc (make-process
                :name "gptel-agent-bash"
                :buffer output-buffer
                :command (list "bash" "-c" command)
                :connection-type 'pipe
                :file-handler t
                :sentinel
                (lambda (process _event)
                  (when (and (not finished)
                             (memq (process-status process) '(exit signal)))
                    (setq finished t)
                    (when timer (cancel-timer timer))
                    (let* ((exit-code (process-exit-status process))
                           (output (with-current-buffer (process-buffer process)
                                     ;; Cap output: spill to a temp file if huge.
                                     (gptel-agent--truncate-buffer "bash")
                                     (buffer-string))))
                      (when (buffer-live-p (process-buffer process))
                        (kill-buffer (process-buffer process)))
                      (funcall callback
                               (if (zerop exit-code)
                                   output
                                 (format "Command failed with exit code %d:\nSTDOUT+STDERR:\n%s"
                                         exit-code output)))))))))
    (setq timer
          (run-at-time
           gptel-agent-bash-timeout nil
           (lambda ()
             (when (and (not finished) (process-live-p proc))
               (setq finished t)
               (let ((partial (with-current-buffer output-buffer
                                (gptel-agent--truncate-buffer "bash")
                                (buffer-string))))
                 (delete-process proc)
                 (when (buffer-live-p output-buffer) (kill-buffer output-buffer))
                 (funcall
                  callback
                  (format "Command timed out after %d seconds and was killed.\n\
Partial output (STDOUT+STDERR):\n%s"
                          gptel-agent-bash-timeout partial)))))))
    proc))

;;; Web tools

(defun gptel-agent--libxml-guard (tool-cb tool-name)
  "Report through TOOL-CB when this Emacs cannot parse HTML/XML.

The url tools render their results with the libxml parsing functions,
which exist only in an Emacs built with libxml2 (`libxml-available-p'
itself is absent from other builds).  Returns non-nil after calling
TOOL-CB with a readable tool error if parsing is unavailable, so
callers can guard their entry point; without this the parse call would
signal inside url-retrieve's process filter, where no tool callback
can be reached and the tool call never completes."
  (unless (and (fboundp 'libxml-available-p) (libxml-available-p))
    (funcall tool-cb
             (format "Error: %s requires HTML/XML parsing (libxml), \
which this Emacs does not provide" tool-name))
    t))

(defun gptel-agent--fetch-with-timeout (url url-cb tool-cb failed-msg &rest args)
  "Fetch URL and call URL-CB in the result buffer.

Call TOOL-CB if there is an error or a timeout.  TOOL-CB and ARGS are
passed to URL-CB.  FAILED-MSG is a fragment used for messaging.  Handles
cleanup.

TOOL-CB is called at most once, whichever of the timeout, the fetch
error path, URL-CB itself, or an error signalled out of URL-CB gets
there first.  The last case matters most: url-retrieve runs its
callback inside the connection's process filter, so an escaping signal
would otherwise cancel the timer on its way out and leave the tool
call pending forever, with no path left that could ever complete it."
  (let* ((timeout 30) timer done reported
         (inherit-process-coding-system t)
         (report (lambda (result)
                   (unless reported
                     (setq reported t)
                     (funcall tool-cb result))))
         (proc-buffer
          (url-retrieve
           url (lambda (status)
                 (setq done t)
                 (when timer (cancel-timer timer))
                 (let ((resp-buffer (current-buffer)))
                   (unwind-protect
                       (if-let* ((err (plist-get status :error)))
                           (funcall report
                                    (format "Error: %s failed with error: %S"
                                            failed-msg err))
                         (condition-case errdata
                             (apply url-cb report args)
                           (error
                            (funcall report
                                     (format "Error: %s failed with error: %S"
                                             failed-msg errdata)))))
                     (when (buffer-live-p resp-buffer)
                       (kill-buffer resp-buffer)))))
           args 'silent)))
    (setq timer
          (run-at-time
           timeout nil
           (lambda (buf cb)
             (unless done
               (setq done t)
               (let ((kill-buffer-query-functions)) (kill-buffer buf))
               (funcall
                cb (format "Error: %s timed out after %d seconds."
                           failed-msg timeout))))
           proc-buffer report))
    proc-buffer))

;;;; Web search
(defun gptel-agent--shr-next-link ()
  "Jump to the next SHR link in the buffer.  Return jump position."
  (let ((current-prop (get-char-property (point) 'shr-url))
        (next-pos (point)))
    (while (and (not (eobp))
                (setq next-pos
                      (or (next-single-property-change (point) 'shr-url)
                          (point-max)))
                (let ((next-prop (get-char-property next-pos 'shr-url)))
                  (or (equal next-prop current-prop)
                      (equal next-prop nil))))
      (goto-char next-pos))
    (goto-char next-pos)))

(defvar gptel-agent--web-search-active nil)

(defun gptel-agent--web-search-eww (tool-cb query &optional count)
  "Search the web using eww's default search engine (usually DuckDuckGo).

Call TOOL-CB with the results as a string.  QUERY is the search string.
COUNT is the number of results to return (default 5)."
  (unless (gptel-agent--libxml-guard tool-cb "WebSearch")
    ;; No more than two active searches at one time
    (setq gptel-agent--web-search-active
          (cl-delete-if-not
           (lambda (buf) (and (buffer-live-p buf)
                         (process-live-p (get-buffer-process buf))))
           gptel-agent--web-search-active))
    (if (>= (length gptel-agent--web-search-active) 2)
        (progn (message "Web search: waiting for turn")
               (run-at-time 5 nil #'gptel-agent--web-search-eww
                            tool-cb query count))
      (push (gptel-agent--fetch-with-timeout
             (concat eww-search-prefix (url-hexify-string query))
             #'gptel-agent--web-search-eww-callback
             tool-cb (format "Web search for \"%s\"" query))
            gptel-agent--web-search-active))))

(defun gptel-agent--web-fix-unreadable ()
  "Replace invalid characters from point to end in current buffer."
  (while (and (skip-chars-forward "\0-\x3fff7f")
              (not (eobp)))
    (display-warning
     '(gptel gptel-agent-tools)
     (format "Invalid character in buffer \"%s\"" (buffer-name)))
    (delete-char 1) (insert "?")))

(defun gptel-agent--web-search-eww-callback (cb)
  "Extract website text and run callback CB with it."
  (let* ((count 5) (results))
    (goto-char (point-min))
    (goto-char url-http-end-of-headers)
    ;; (gptel-agent--web-fix-unreadable)
    (let* ((dom (libxml-parse-html-region (point) (point-max)))
           (result-count 0))
      (eww-score-readability dom)
      ;; (erase-buffer) (buffer-disable-undo)
      (with-temp-buffer
        (shr-insert-document (eww-highest-readability dom))
        (goto-char (point-min))
        (while (and (not (eobp)) (< result-count count))
          (let ((pos (point))
                (url (get-char-property (point) 'shr-url))
                (next-pos (gptel-agent--shr-next-link)))
            (when-let* (((stringp url))
                        (idx (string-search "http" url))
                        (url-fmt (url-unhex-string (substring url idx))))
              (cl-incf result-count)
              (push (concat url-fmt "\n\n"
                            (string-trim
                             (buffer-substring-no-properties pos next-pos))
                            "\n\n----\n")
                    results))))))
    (funcall cb (apply #'concat (nreverse results)))))

;;;; Read URLs
(defun gptel-agent--read-url (tool-cb url)
  "Fetch URL text and call TOOL-CB with it."
  (unless (gptel-agent--libxml-guard tool-cb "WebFetch")
    (gptel-agent--fetch-with-timeout
     url
     (lambda (cb)
       (goto-char (point-min)) (forward-paragraph)
       (condition-case errdata
           (let ((dom (libxml-parse-html-region (point) (point-max))))
             (with-temp-buffer
               (eww-score-readability dom)
               (shr-insert-document (eww-highest-readability dom))
               (decode-coding-region (point-min) (point-max) 'utf-8)
               (funcall
                cb (buffer-substring-no-properties
                    (point-min) (point-max)))))
         (error (funcall cb (format "Error: Request failed with error data:\n%S"
                                    errdata)))))
     tool-cb (format "Fetch for \"%s\"" url))))

;;;; Fetch youtube transcript
(defun gptel-agent--yt-parse-captions (xml-string)
  "Parse YouTube caption XML-STRING and return DOM."
  (with-temp-buffer
    (insert xml-string)
    (set-buffer-multibyte t)
    (decode-coding-region (point-min) (point-max) 'utf-8)
    (goto-char (point-min))
    ;; Clean up the XML
    (dolist (reps '(("\n" . " ")
                    ("&amp;" . "&")
                    ("&quot;" . "\"")
                    ("&#39;" . "'")
                    ("&lt;" . "<")
                    ("&gt;" . ">")))
      (save-excursion
        (while (search-forward (car reps) nil t)
          (replace-match (cdr reps) nil t))))
    (libxml-parse-xml-region (point-min) (point-max))))

(defun gptel-agent--yt-format-captions (caption-dom &optional chunk-time)
  "Format CAPTION-DOM as paragraphs with timestamps.

CHUNK-TIME is the number of seconds per paragraph (default 30)."
  (when (and (listp caption-dom)
             (eq (car-safe caption-dom) 'transcript))
    (let ((chunk-time (or chunk-time 30))
          (result "")
          (current-para "")
          (para-start-time 0))
      (dolist (elem (cddr caption-dom)) ;; Process each text element
        (when (and (listp elem) (eq (car elem) 'text))
          (let* ((attrs (cadr elem))
                 (text (caddr elem))
                 (start (string-to-number (cdr (assoc 'start attrs))))
                 ;; Check if we've crossed into a new chunk-time boundary
                 (should-chunk (and (> (abs (- start para-start-time)) 3)
                                    (not (= (floor para-start-time chunk-time)
                                            (floor start chunk-time))))))
            (when (and should-chunk (> (length current-para) 0))
              ;; Add completed paragraph
              (setq result (concat result
                                   (format "[%d:%02d]\n%s\n\n"
                                           (floor para-start-time 60)
                                           (mod para-start-time 60)
                                           (string-trim current-para))))
              (setq current-para "")
              (setq para-start-time start))

            (when text
              (setq current-para (concat current-para " " text))))))

      ;; Add final paragraph
      (when (> (length current-para) 0)
        (setq result (concat result
                             (format "[%d:%02d]\n%s\n\n"
                                     (floor para-start-time 60)
                                     (mod para-start-time 60)
                                     (string-trim current-para)))))
      result)))

(defun gptel-agent--yt-fetch-watch-page (callback video-id)
  "Step 1: Fetch YouTube watch page for VIDEO-ID.

Call CALLBACK with error or proceeds to fetch InnerTube data."
  (url-retrieve
   (format "https://youtube.com/watch?v=%s" video-id)
   (lambda (status callback video-id)
     (if-let ((error (plist-get status :error)))
         (funcall callback (format "Error fetching page: %s" error))
       (goto-char (point-min))
       (search-forward "\n\n" nil t)
       (let* ((html (buffer-substring (point) (point-max)))
              (api-key (and (string-match
                             "\"INNERTUBE_API_KEY\":\"\\([a-zA-Z0-9_-]+\\)"
                             html)
                            (match-string 1 html))))
         (if api-key
             (gptel-agent--yt--fetch-innertube callback video-id api-key)
           (funcall callback "Error: Could not extract API key")))))
   (list callback video-id)))

(defun gptel-agent--yt--fetch-innertube (callback video-id api-key)
  "Step 2: Fetch VIDEO-ID metadata from YouTube InnerTube API.

Call CALLBACK with error or proceeds to fetch captions."
  (let ((url-request-method "POST")
        (url-request-extra-headers
         '(("Content-Type" . "application/json")
           ("Accept-Language" . "en-US")))
        (url-request-data
         (encode-coding-string
          (json-encode
           `((context . ((client . ((clientName . "ANDROID")
                                    (clientVersion . "20.10.38")))))
             (videoId . ,video-id)))
          'utf-8)))
    (url-retrieve
     (format "https://www.youtube.com/youtubei/v1/player?key=%s" api-key)
     (lambda (status callback)
       (if-let ((error (plist-get status :error)))
           (funcall callback (format "Error fetching metadata: %s" error))
         (goto-char (point-min))
         (search-forward "\n\n" nil t)
         (let* ((json-data (ignore-errors
                             (json-parse-buffer :object-type 'plist)))
                (video-details (plist-get json-data :videoDetails))
                (description (plist-get video-details :shortDescription))
                (caption-tracks (map-nested-elt
                                 json-data
                                 '(:captions
                                   :playerCaptionsTracklistRenderer
                                   :captionTracks))))
           (gptel-agent--yt-fetch-captions callback description caption-tracks))))
     (list callback))))

(defun gptel-agent--yt-fetch-captions (callback description caption-tracks)
  "Step 3: Find and fetch English captions for CAPTION-TRACKS.

Call CALLBACK with formatted result containing DESCRIPTION and transcript."
  (if (not caption-tracks)
      (funcall callback
               (format "# Description\n\n%s\n\n# Transcript\n\nNo transcript available."
                       (or description "No description available.")))
    (let ((en-caption
           (cl-find-if
            (lambda (track)
              (string-match-p "^en" (or (plist-get track :languageCode) "")))
            caption-tracks)))
      (if (not en-caption)
          (funcall callback
                   (format "# Description\n\n%s\n\n# Transcript\n\nNo English transcript available."
                           (or description "No description available.")))
        (let ((base-url (replace-regexp-in-string
                         "&fmt=srv3" ""
                         (plist-get en-caption :baseUrl))))
          (url-retrieve
           base-url
           (lambda (status callback description)
             (if-let ((error (plist-get status :error)))
                 (funcall callback
                          (format "# Description\n\n%s\n\n# Transcript\n\nError fetching transcript: %s"
                                  (or description "No description available.")
                                  error))
               (goto-char (point-min))
               (search-forward "\n\n" nil t)
               (let* ((xml-string (buffer-substring (point) (point-max)))
                      (caption-dom (gptel-agent--yt-parse-captions xml-string))
                      (formatted-transcript
                       (gptel-agent--yt-format-captions caption-dom 30)))
                 (funcall callback
                          (format "# Description\n\n%s\n\n# Transcript\n\n%s"
                                  (or description "No description available.")
                                  (or formatted-transcript "Error parsing transcript."))))))
           (list callback description)))))))

(defun gptel-agent--yt-read-url (callback url)
  "Fetch YouTube metadata and transcript for URL, calling CALLBACK with result.
CALLBACK is called with a markdown-formatted string containing the video
description and transcript formatted as timestamped paragraphs."
  (unless (gptel-agent--libxml-guard callback "YouTube")
    (if-let* ((video-id
               (and (string-match
                     (rx bol (opt "http" (opt "s") "://")
                         (opt "www.") "youtu" (or ".be" "be.com") "/"
                         (opt "watch?v=")
                         (group (one-or-more (not (any "?&")))))
                     url)
                    (match-string 1 url))))
        (gptel-agent--yt-fetch-watch-page callback video-id)
      (funcall callback "Error: Invalid YouTube URL"))))

;;; Code tools
;;;; Diagnostics from flymake
(declare-function flymake--project-diagnostics "flymake")
(declare-function flymake--diag-beg "flymake")
(declare-function flymake--diag-type "flymake")
(declare-function flymake--diag-text "flymake")
(declare-function flymake-diagnostic-buffer "flymake")

(defun gptel-agent--flymake-diagnostics (&optional all)
  "Collect flymake errors across all open buffers in the current project.

Errors with low severity are not collected.  With ALL, collect all
diagnostics."
  (let ((project (project-current)))
    (unless project
      (error "Not in a project.  Cannot collect flymake diagnostics"))
    (require 'flymake)
    (let ((results '()))
      (dolist (diag (flymake--project-diagnostics project))
        (let ((severity (flymake--diag-type diag)))
          (when (memq severity `(:error :warning ,@(and all '(:note))))
            (with-current-buffer (flymake-diagnostic-buffer diag)
              (let* ((beg (flymake--diag-beg diag))
                     (line-num (line-number-at-pos beg))
                     (line-text (buffer-substring-no-properties
                                 (line-beginning-position) (line-end-position))))
                (push (format "File: %s:%d\nSeverity: %s\nMessage: %s\n---\n%s"
                              (buffer-file-name)
                              line-num
                              severity
                              (flymake--diag-text diag)
                              line-text)
                      results))))))
      (string-join (nreverse results) "\n\n"))))

;;; Read-before-write ledger
;; Guards `Write'/`Edit'/`Insert' against clobbering a file the agent never
;; read, or that changed on disk since it was last read.  The ledger maps a
;; file's truename to a content hash, captured on `Read' and on successful
;; writes, and lives in the per-request FSM info (exposed as the :ledger of
;; `gptel--tool-call-context', the per-call context bound by gptel-core).
;;
;; It is applied at the DISPATCH layer -- by the wrapper
;; `gptel-agent--contextualize-tool' installs on the per-request tool copy --
;; and not inside the tool bodies.  The ledger is a policy about a CALL: which
;; tool, which arguments, did it succeed.  A body knows none of that about
;; itself, and (since a body may run out of process, see
;; `gptel-agent-tool-dispatch-function') is not even guaranteed to run where
;; the ledger lives.  Applying it once, around the call, is what keeps a
;; single implementation covering both cases; the file facts it needs travel
;; through `gptel-agent-file-query-function'.
;;
;; So the guard rides the wrapper, exactly as execution-context confinement
;; does, and covers what the wrapper covers: the agent presets and the
;; sub-agent dispatch, which is every path that assembles these tools for a
;; request.  A tool reached some other way -- `gptel-tools' set to raw
;; registry structs by hand, or a body called directly -- is unwrapped and
;; therefore unguarded, as it is also unconfined.  With no ledger bound the
;; guard is a no-op either way, so direct/standalone use is unaffected.
(defvar gptel--tool-call-context)

(defun gptel-agent--file-content-hash (path)
  "Return a content hash of regular file PATH, or nil if not hashable."
  (when (and (file-regular-p path) (file-readable-p path))
    (with-temp-buffer
      (insert-file-contents-literally path)
      (secure-hash 'sha256 (current-buffer)))))

(defun gptel-agent--file-query (op path)
  "Answer OP about PATH, where the tool call for it runs.

Routes through `gptel-agent-file-query-function' when one is set; see
that variable for OP and the shape of each answer."
  (if-let* ((handled (and gptel-agent-file-query-function
                          (funcall gptel-agent-file-query-function op path))))
      (cdr handled)
    (pcase op
      ('contents (and (file-readable-p path)
                      (file-regular-p path)
                      (with-temp-buffer
                        (insert-file-contents path)
                        (buffer-string))))
      ('facts (list :exists (and (file-exists-p path) t)
                    :regular (and (file-regular-p path) t)
                    :truename (file-truename path)
                    :hash (gptel-agent--file-content-hash path)))
      (_ (error "gptel-agent: unknown file query `%S'" op)))))

(defconst gptel-agent-tool-ledger-alist
  '(("Read"   nil t)
    ("Edit"   t   t)
    ("Insert" t   t)
    ("Write"  t   t))
  "Tools that consult the read ledger, as (NAME CHECK-P NOTE-P).

Together with `gptel-agent-tool-ledger-path' this describes which calls
the ledger governs and which file each one governs.  It is consulted by
the wrapper `gptel-agent--contextualize-tool' installs, which applies
the ledger around the call -- so this is the only description of the
policy there is, and adding a tool here is all it takes to bring it
under the guard.")

(defun gptel-agent-tool-ledger-ops (name)
  "Return (CHECK-P . NOTE-P) for tool NAME, or nil if it has no ledger."
  (when-let* ((entry (assoc name gptel-agent-tool-ledger-alist)))
    (cons (nth 1 entry) (nth 2 entry))))

(defun gptel-agent-tool-ledger-path (name arg-values)
  "Return the file tool NAME's ledger governs when called with ARG-VALUES.

Nil when NAME keeps no ledger or its arguments do not name a file.
Rebases exactly as the bodies do, and so must be called in the same
`default-directory' the call will run in.  Note \"Write\"'s JOINED
name: FILENAME may itself be absolute, in which case PATH is ignored
entirely."
  (pcase name
    ((or "Read" "Edit" "Insert")
     (and (stringp (nth 0 arg-values))
          (gptel-agent--rebase-path (nth 0 arg-values))))
    ("Write"
     (and (stringp (nth 0 arg-values)) (stringp (nth 1 arg-values))
          (gptel-agent--rebase-path
           (expand-file-name (nth 1 arg-values) (nth 0 arg-values)))))))

(defvar gptel-agent--in-subagent-call nil
  "Non-nil while a tool call dispatched by a sub-agent is running.

Bound by the wrapper on a sub-agent's own tool copies (see
`gptel-agent--contextualize-tools'), and consulted by the ledger to stay
off the conversation evidence in `gptel-agent--ledger-conversation-hash'
-- see there for why.  A dynamic binding rather than a flag on the copy
so that it holds even if a copy is wrapped twice: the sub-agent's
wrapper is the outer one, and its extent covers any inner wrapper for
the synchronous calls the ledger governs.")

(defun gptel-agent--ledger-stamp (truename hash)
  "Record TRUENAME's HASH on the tool call currently being applied.

Storage is `:meta' on gptel's own tool-call plist, reached as the :call
of `gptel--tool-call-context'.  gptel prints it into the chat buffer and
reads it back on later requests -- so the evidence lives exactly as long
as the call that produced it is visible in the conversation, and
rewinding or editing that call away takes it with them.  A no-op outside
a tool call, and wherever gptel is not carrying one (a body invoked
directly), which costs only the cross-request half of the guard."
  (when-let* (((and truename hash))
              (call (and (boundp 'gptel--tool-call-context)
                         (plist-get gptel--tool-call-context :call))))
    ;; `plist-put' on a non-nil plist mutates in place, so this reaches
    ;; every holder of the call -- including the display code that will
    ;; print it.
    (plist-put call :meta (list :file-state (cons truename hash)))))

(defun gptel-agent--ledger-block-file-state (pos)
  "Return the (TRUENAME . HASH) stamped on the tool block at POS, or nil.

POS is the start of a `(tool . ID)' region, whose first form is the
printed call.  Unreadable is treated as unstamped: hand-editing the
interior of a block can corrupt it, and gptel's own parser tolerates
that the same way."
  (save-excursion
    (goto-char pos)
    (condition-case nil
        (let ((call (read (current-buffer))))
          (and (consp call)
               (plist-get (plist-get call :meta) :file-state)))
      (error nil))))

(defun gptel-agent--ledger-conversation-hash (truename)
  "Return the hash TRUENAME was last stamped with in the visible chat, or nil.

This is the cross-request half of the guard.  The request ledger spans
one `gptel-send' plus its tool turns, but a `Read' from an earlier
request is still in front of the model, and refusing an edit it can see
the contents of is a false refusal.  So on a ledger miss, ask the
conversation.

The chat buffer is the right place to ask precisely because gptel has no
session: rewinding, or editing a past exchange away, removes the tool
block and with it this evidence, which is what keeps the guard honest
about what the model can still see.  Reading it back from the buffer
rather than from the request's `:data' is deliberate -- the parsed
prompts are in backend API format, and the converters drop `:meta'.

Nothing is consulted for a sub-agent: its calls are not rendered into
any buffer, so the blocks here belong to the PARENT's conversation, and
its own model never saw them.  Its whole life is one request anyway, so
the request ledger already covers it.

The buffer walked is the call context's :buffer -- the conversation the
call belongs to, per gptel, not whatever buffer happens to be current
at apply time.  A call carrying no context (a body invoked directly, a
caller applying tool calls by hand) names no conversation, finds no
evidence, and the guard refuses -- the safe direction.

Two things this rides on, both fail-safe.  It needs tool blocks to be
rendered at all: with `gptel-include-tool-results' nil there are none,
and the guard is back to spanning one request.  And with that set to
`call', the block is written but the RESULT text is replaced on replay
-- so the read is still attested here while its contents are no longer
in front of the model.  That is allowed deliberately: the read did
happen in this conversation, and eliding old results is the user's own
context trade-off, not a change of who read what."
  (when-let* (((not gptel-agent--in-subagent-call))
              (buffer (and (boundp 'gptel--tool-call-context)
                           (plist-get gptel--tool-call-context :buffer)))
              ((buffer-live-p buffer)))
    (with-current-buffer buffer
      (save-excursion
        (save-restriction
          (widen)
          (let ((pos (point-min)) (hash nil))
            (while (< pos (point-max))
              (let ((val (get-char-property pos 'gptel)))
                (when (and (consp val) (eq (car val) 'tool))
                  (when-let* ((state (gptel-agent--ledger-block-file-state pos))
                              ((equal (car state) truename)))
                    ;; Keep scanning: the newest stamp wins.
                    (setq hash (cdr state)))))
              (setq pos (next-single-char-property-change pos 'gptel)))
            hash))))))

(defun gptel-agent--ledger-recorded-hash (ledger truename)
  "Return the hash recorded for TRUENAME, or `absent' if there is none.

The request LEDGER first -- it is authoritative within a request, and
within one the context only grows, so it cannot go stale.  Then the
conversation, which is what extends the guard across requests."
  (let ((in-request (gethash truename ledger 'absent)))
    (if (not (eq in-request 'absent))
        in-request
      (or (gptel-agent--ledger-conversation-hash truename) 'absent))))

(defun gptel-agent--ledger-note (ledger path)
  "Record PATH's truename and current content hash in LEDGER.
Called after a `Read' or a successful write.  Also stamps the call, so
the record outlives this request.  No-op for a file that is not a
hashable regular file."
  (let ((facts (gptel-agent--file-query 'facts path)))
    (when (and (plist-get facts :regular) (plist-get facts :hash))
      (puthash (plist-get facts :truename) (plist-get facts :hash) ledger)
      (gptel-agent--ledger-stamp (plist-get facts :truename)
                                 (plist-get facts :hash)))))

(defun gptel-agent--ledger-check (ledger path)
  "Signal an error if PATH may not be safely modified, per LEDGER.

Refuses to modify an existing regular file that was not read in this
context, or whose content changed since it was last read or written.  A
brand-new file (one that does not yet exist) is always allowed.
\"Context\" spans the conversation, not just this request -- see
`gptel-agent--ledger-recorded-hash'."
  (let ((facts (gptel-agent--file-query 'facts path)))
    (when (and (plist-get facts :exists) (plist-get facts :regular))
      (let ((recorded (gptel-agent--ledger-recorded-hash
                       ledger (plist-get facts :truename))))
        (cond
         ((eq recorded 'absent)
          (error "Error: Refusing to modify %s: it has not been read in this \
context.  Use the Read tool on it first so you edit its current contents" path))
         ((not (equal recorded (plist-get facts :hash)))
          (error "Error: Refusing to modify %s: it changed on disk since you \
last read it.  Read it again before editing" path)))))))

(defun gptel-agent--ledger-apply (tool args thunk)
  "Call THUNK, the tool call for TOOL with ARGS, under the read ledger.

Check before, note after, for the tools and the file named by
`gptel-agent-tool-ledger-alist' / `gptel-agent-tool-ledger-path'.  THUNK
signalling propagates without a note, which is what makes the note mean
\"this call succeeded\".

Reads the :ledger of `gptel--tool-call-context' once, here, and holds
the table itself: this runs inside the binding gptel-core puts around
the apply, whether the call then runs locally or is marshalled
elsewhere, and capturing the table (rather than closing over one at
wrap time) is what gives a tool copy registered once the CURRENT
request's ledger."
  (let ((ledger (and (boundp 'gptel--tool-call-context)
                     (plist-get gptel--tool-call-context :ledger)))
        (ops (gptel-agent-tool-ledger-ops (gptel-tool-name tool))))
    (if (not (and ledger ops))
        (funcall thunk)
      (when (gptel-tool-async tool)
        ;; No such tool exists today.  Fail closed rather than silently
        ;; running it unguarded: an async call reports through its
        ;; callback, so "did it succeed" -- the whole meaning of the note
        ;; below -- is not this function's return value.  Guarding one
        ;; means wrapping that callback, and deciding what a failed async
        ;; write should record.
        (error "gptel-agent: tool %s keeps a read ledger but is async"
               (gptel-tool-name tool)))
      (if-let* ((path (gptel-agent-tool-ledger-path
                       (gptel-tool-name tool) args)))
          (progn
            (when (car ops) (gptel-agent--ledger-check ledger path))
            (let ((result (funcall thunk)))
              (when (cdr ops) (gptel-agent--ledger-note ledger path))
              result))
        (funcall thunk)))))

;;; Execution context (tool-call confinement)
;; When `gptel-agent-execution-context-function' is set, every confinable
;; tool call runs with `default-directory' bound to the directory it returns
;; -- typically a TRAMP remote path into a container, which makes the
;; container the boundary for the agent's file operations and processes.
;; The binding rides a wrapper installed on the per-request tool COPY (the
;; struct `gptel--handle-tool-use' resolves from the request's :tools), not
;; on a dynamic variable: sub-agent tool calls run async, after any binding
;; around their dispatch has unwound, and the copy is the only thing that
;; travels with the request.  Same pattern as `gptel-agent--agent-tool-guard'.

(defun gptel-agent--execution-context ()
  "Return the directory the current tool call should run in.

Consults `gptel-agent-execution-context-function' in the current (chat)
buffer; falls back to `default-directory' when it is unset or declines."
  (or (and gptel-agent-execution-context-function
           (funcall gptel-agent-execution-context-function))
      default-directory))

(defun gptel-agent--contextualize-tool (tool &optional subagent)
  "Return TOOL, or a copy of it that runs in the execution context.

With SUBAGENT non-nil the copy also binds
`gptel-agent--in-subagent-call' around the call, marking it as a
sub-agent's own -- which keeps the read ledger off conversation evidence
that belongs to the parent.

The copy's function binds `default-directory' to the value of
`gptel-agent--execution-context', applies the read-before-write ledger
 (`gptel-agent--ledger-apply') around the call, and then calls TOOL's
real function.
The context function is consulted per call, in the chat buffer the call
dispatches from, so wrapped copies can be registered in a preset ahead
of time: with no context function configured the wrapper is inert, and
setting one later takes effect without re-registration.  Exempt tools
 (see `gptel-agent-execution-context-exempt-tools') are returned
unchanged.  Works for sync and async tools alike -- an async tool's
callback is just its first argument, and anything the tool starts
 (processes, buffers) captures the bound `default-directory' at
initiation."
  (if (member (gptel-tool-name tool)
              gptel-agent-execution-context-exempt-tools)
      tool
    (let ((copy (gptel--copy-tool tool))
          (fn (gptel-tool-function tool)))
      (setf (gptel-tool-function copy)
            (lambda (&rest args)
              (let* ((context (and gptel-agent-execution-context-function
                                   (funcall
                                    gptel-agent-execution-context-function)))
                     (default-directory (or context default-directory))
                     (gptel-agent--in-subagent-call
                      (or subagent gptel-agent--in-subagent-call)))
                ;; Read-before-write guard around the whole call, inside
                ;; the context binding it resolves paths against.  It
                ;; wraps the dispatch below rather than sitting in the
                ;; bodies: the call is what it governs, and the body may
                ;; not run in this Emacs at all.
                (gptel-agent--ledger-apply
                 tool args
                 (lambda ()
                   ;; A dispatcher may take the whole call (see
                   ;; `gptel-agent-tool-dispatch-function'); the cons
                   ;; wrapping distinguishes "handled, result is nil"
                   ;; from "declined".
                   (let ((handled
                          (and gptel-agent-tool-dispatch-function
                               (funcall gptel-agent-tool-dispatch-function
                                        tool args))))
                     (cond
                      (handled (cdr handled))
                      ;; A confined call that no dispatcher took: refuse.
                      ;; Running the body here, over the context, is the
                      ;; fail-open TRAMP servicing path -- a second,
                      ;; observably divergent implementation of the same
                      ;; call (see
                      ;; `gptel-agent-execution-context-strict').
                      ((and context gptel-agent-execution-context-strict)
                       (error "%s is confined to %s, and no dispatcher took \
the call; tool bodies do not run over the execution context (fail-closed)"
                              (gptel-tool-name tool) context))
                      (t (apply fn args)))))))))
      copy)))

(defun gptel-agent--rebase-path (path)
  "Return PATH, rebased into a remote `default-directory' if necessary.

An absolute local file name used while `default-directory' is remote
escapes the remote context: `expand-file-name' and the file primitives
resolve absolute names as-is -- only relative names follow
`default-directory'.  Prefix such a name with the remote identification
so it denotes the same path on the remote side.  Relative names,
already-remote names, nil, and every name under a local
`default-directory' pass through unchanged, so tools behave exactly as
before outside a remote context.

Every file-taking tool routes its path arguments through this.  Keep it
that way: \"Write\" alone rebasing (and only its directory argument, at
that) is how absolute paths used to leak out of an execution context."
  (let ((remote (and path (file-remote-p default-directory))))
    (if (and remote
             (file-name-absolute-p path)
             (not (file-remote-p path)))
        (concat remote path)
      path)))

(defun gptel-agent--contextualize-tools (tools &optional subagent)
  "Return TOOLS with each confinable tool wrapped to run in the execution context.

SUBAGENT is passed through to `gptel-agent--contextualize-tool'; pass it
when wrapping the tools of a sub-agent being dispatched.

TOOLS is a list of `gptel-tool' structs or of tool specs accepted by
`gptel-get-tool' -- structs when wrapping the dynamic `gptel-tools' for
a sub-agent dispatched by `gptel-agent--task', name specs when wrapping
the :tools of a registered agent preset.  A spec that resolves to a
category is wrapped tool by tool.  A spec that does not resolve (a user
tool not yet defined at registration time) passes through untouched for
`gptel--apply-preset' to resolve -- such a tool runs unconfined."
  (mapcar
   (lambda (spec)
     (let ((resolved (if (gptel-tool-p spec) spec
                       (ignore-errors (gptel-get-tool spec)))))
       (cond
        ((gptel-tool-p resolved)
         (gptel-agent--contextualize-tool resolved subagent))
        ((consp resolved)
         (mapcar (lambda (t*) (gptel-agent--contextualize-tool t* subagent))
                 resolved))
        (t spec))))
   tools))

;;; Filesystem tools
;;;; Make directories
;;;; Writing to files
(defun gptel-agent--edit-files-preview-setup (arg-values _info)
  "Insert tool call preview for ARG-VALUES for \"Edit\" tool."
  (pcase-let ((from (point)) (files-affected) (description)
              (`(,path ,old-str ,new-str . ,_) arg-values))

    (when old-str                       ;Text replacement
      (push path files-affected)
      (setq description "ReplaceIn")
      (insert
       (propertize old-str 'font-lock-face 'diff-removed
                   'line-prefix (propertize "-" 'face 'diff-removed))
       "\n" (propertize new-str 'font-lock-face 'diff-added
                        'line-prefix (propertize "+" 'face 'diff-added))
       "\n"))
    (insert "\n")
    (font-lock-append-text-property
     from (1- (point)) 'font-lock-face (gptel-agent--block-bg))
    (when (derived-mode-p 'org-mode)
      (org-escape-code-in-region from (1- (point))))
    (save-excursion
      (goto-char from)
      (insert
       "(" (propertize description 'font-lock-face 'font-lock-keyword-face)
       " " (mapconcat (lambda (f) (propertize (concat "\"" f "\"")
                                         'font-lock-face 'font-lock-constant-face))
                      files-affected " ")
       ")\n"))
    (gptel-agent--confirm-overlay from (point) t)))

;;;; Create a directory
(defun gptel-agent--make-directory (parent name)
  "Create a directory NAME in PARENT directory.

Creates the directory and any missing parent directories.  If the
directory already exists, this is a no-op and returns success.

PARENT is the parent directory path,NAME is the name of the new
directory to create."
  (condition-case errdata
      (progn
        ;; Rebase the joined name: NAME may be absolute, making
        ;; `expand-file-name' ignore PARENT (see `gptel-agent--write-file').
        (make-directory (gptel-agent--rebase-path (expand-file-name name parent))
                        t)
        (format "Directory %s created/verified in %s" name parent))
    (error "Error creating directory %s in %s:\n%S" name parent errdata)))

(defun gptel-agent--edit-files (path &optional old-str new-str replace-all)
  "Replace text in the single file at PATH by exact string matching.

Searches for OLD-STR in PATH and replaces it with NEW-STR.  By default
OLD-STR must match exactly once (uniquely); with REPLACE-ALL non-nil,
every occurrence is replaced.  Operates on one file only -- to change
several files, call this tool once per file (calls issued in a single
response run in parallel).

Error conditions: PATH not readable, PATH is a directory, OLD-STR not
found, or (without REPLACE-ALL) OLD-STR matches more than once.

Returns a success message; signals an error on failure (caught and
displayed by gptel)."
  (setq path (gptel-agent--rebase-path path))
  (unless (file-readable-p path)
    (error "Error: File %s is not readable" path))
  (unless old-str
    (error "Required argument `old_str' missing"))
  (unless new-str
    (error "Required argument `new_str' missing"))
  (when (file-directory-p path)
    (error "Error: Edit operates on a single file, not a directory (%s)" path))

  ;; Replace literally: delete each matched span and insert the replacement
  ;; verbatim.  `replace-match' would interpret backslash sequences (\\N, \\&,
  ;; \\\\) in NEW-STR and silently corrupt regex/LaTeX/escape content.  Point
  ;; lands after each insertion, so a NEW-STR containing OLD-STR is not
  ;; re-matched.
  (cl-flet ((replace-here ()
              (let ((start (match-beginning 0)))
                (delete-region start (match-end 0))
                (goto-char start)
                (insert new-str))))
    (with-temp-buffer
      (insert-file-contents path)
      (goto-char (point-min))
      (if replace-all
          ;; Replace every occurrence.
          (let ((count 0))
            (while (search-forward old-str nil t)
              (replace-here)
              (cl-incf count))
            (if (zerop count)
                (error "Error: Could not find old_str \"%s\" in file %s"
                       (truncate-string-to-width old-str 20) path)
              (write-region nil nil path)
              (format "Successfully replaced %d occurrence(s) of %s with %s"
                      count
                      (truncate-string-to-width old-str 20 nil nil t)
                      (truncate-string-to-width new-str 20 nil nil t))))
        ;; Replace a single, unique occurrence.
        (if (search-forward old-str nil t)
            (if (save-excursion (search-forward old-str nil t))
                (error "Error: Match is not unique.  Provide more context, or \
set `replace_all' to replace every match")
              (replace-here)
              (write-region nil nil path)
              (format "Successfully replaced %s (truncated) with %s (truncated)"
                      (truncate-string-to-width old-str 20 nil nil t)
                      (truncate-string-to-width new-str 20 nil nil t)))
          (error "Error: Could not find old_str \"%s\" in file %s"
                 (truncate-string-to-width old-str 20) path))))))

(defun gptel-agent--preview-file-contents (path)
  "Return PATH's contents for a preview, or nil if it cannot be read.

Reads through `gptel-agent--file-query', so the preview shows the file
where the tool call will run rather than this machine at the same name."
  (gptel-agent--file-query 'contents path))

(defun gptel-agent--insert-in-file-preview-setup (arg-values _info)
  "Preview setup for Insert.
INFO is the tool call info plist.
ARG-VALUES is a list: (path line-number new-str)"
  (let ((from (point)) (line-offset)
        (face-bg (gptel-agent--block-bg))
        (cb (current-buffer)))
    (pcase-let ((`(,path ,line-number ,new-str) arg-values))
      (insert "("
              (propertize "insert_into_file " 'font-lock-face 'font-lock-keyword-face)
              (propertize (concat "\"" path "\"")
                          'font-lock-face 'font-lock-constant-face)
              ")\n")
      (if-let* ((contents (gptel-agent--preview-file-contents path)))
          (insert
           (with-temp-buffer       ;NEW-STR with context lines, styled as a diff
             (insert contents)
             (goto-char (point-min)) ;`insert' leaves point at the end
             (pcase line-number
               (-1 (goto-char (point-max)))
               (_ (forward-line line-number)))
             (save-excursion
               (forward-line -6)
               (setq line-offset (line-number-at-pos))
               (delete-region (point-min) (point))
               (dotimes (_ 12)
                 (put-text-property
                  (line-beginning-position) (line-end-position)
                  'line-prefix (propertize (format "%4d " line-offset) 'face
                                           `(:inherit ,face-bg :inherit line-number)))
                 (forward-line 1) (when (eolp) (insert " "))
                 (cl-incf line-offset)))
             (insert (propertize new-str 'font-lock-face 'diff-added
                                 'fontified t 'font-lock-multiline t
                                 'line-prefix (propertize "   + " 'face 'diff-added)))
             (save-excursion
               (forward-line 6)
               (delete-region (point) (point-max)))
             (font-lock-append-text-property
              (point-min) (point-max) 'font-lock-face face-bg)
             (when (provided-mode-derived-p
                    (buffer-local-value 'major-mode cb) 'org-mode)
               (org-escape-code-in-region (point-min) (point-max)))
             (buffer-string)) "\n")
        (insert (propertize "[File not readable]\n\n" 'font-lock-face 'error)))
      (gptel-agent--confirm-overlay from (point)))))

(defun gptel-agent--insert-in-file (path line-number new-str)
  "Insert NEW-STR at LINE-NUMBER in file at PATH.

LINE-NUMBER conventions:
- 0 inserts at the beginning of the file
- -1 inserts at the end of the file
- N > 1 inserts before line N"
  (setq path (gptel-agent--rebase-path path))
  (unless (file-readable-p path)
    (error "Error: File %s is not readable" path))

  (when (file-directory-p path)
    (error "Error: Cannot insert into directory %s" path))

  (with-temp-buffer
    (insert-file-contents path)

    (pcase line-number
      (0 (goto-char (point-min)))       ; Insert at the beginning
      (-1 (goto-char (point-max)))      ; Insert at the end
      (_ (goto-char (point-min))
         (forward-line line-number)))   ; Insert before line N

    ;; Insert the new string
    (insert new-str)

    ;; Ensure there's a newline after the inserted text if not already present
    (unless (or (string-suffix-p "\n" new-str) (eobp))
      (insert "\n"))

    ;; Write the modified content back to the file
    (write-region nil nil path)

    (format "Successfully inserted text at line %d in %s" line-number path)))

(defun gptel-agent--write-file-preview-setup (arg-values _info)
  "Setup preview overlay for Write file tool call.

ARG-VALUES is the list of arguments for the tool call."
  (pcase-let ((from (point))
              (`(,path ,filename ,content) arg-values))
    (insert
     "(" (propertize "Write " 'font-lock-face 'font-lock-keyword-face)
     (propertize (prin1-to-string path) 'font-lock-face 'font-lock-constant-face) " "
     (propertize (prin1-to-string filename) 'font-lock-face 'font-lock-constant-face)
     ")\n")
    (let ((inner-from (point)))
      (insert content)
      (gptel-agent--fontify-block filename inner-from (point))
      (insert "\n\n")
      (font-lock-append-text-property
       inner-from (1- (point)) 'font-lock-face (gptel-agent--block-bg))
      (when (derived-mode-p 'org-mode)
        (org-escape-code-in-region inner-from (1- (point)))))
    (gptel-agent--confirm-overlay from (point))))

;;;; Write content to a file
(defun gptel-agent--write-file (path filename content)
  "Write CONTENT to FILENAME in PATH.

PATH and FILENAME are expanded to create the full path.  CONTENT is
written to the file.  Returns a success message string, or signals an
error if writing fails.

PATH, FILENAME, and CONTENT must all be strings."
  (unless (and (stringp path) (stringp filename) (stringp content))
    (error "PATH, FILENAME or CONTENT is not a string, cancelling action"))
  ;; Rebase the JOINED name: FILENAME may itself be absolute, in which
  ;; case `expand-file-name' ignores PATH entirely -- rebasing only PATH
  ;; (as this code once did) left that escape open.
  (let ((full-path (gptel-agent--rebase-path (expand-file-name filename path))))
    (condition-case errdata
        (with-temp-buffer
          (insert content)
          (write-file full-path)
          (format "Created file %s in %s" filename path))
      (error "Error: Could not write file %s:\n%S" path errdata))))

;;;; Find files using regexes
(defun gptel-agent--truncate-buffer (prefix &optional max-lines)
  "Truncate the current buffer if it exceeds `gptel-agent-truncate-threshold'.

Save the full content to a temporary file and replace the buffer
with a truncated preview when the size limit is exceeded.

PREFIX is a string identifier for the temporary file name.
MAX-LINES is the number of lines to keep, defaulting to 50."
  ;; Too large - save to temp file and return truncated info
  (when (> (buffer-size) gptel-agent-truncate-threshold)
    (let* ((max-lines (or max-lines 50))
           (temp-file (make-nearby-temp-file
                       (format "gptel-agent-%s-%s" prefix
                               (format-time-string "%Y%m%d-%H%M%S"))
                       nil ".txt"))
           (orig-size (buffer-size))
           (orig-lines (line-number-at-pos (point-max))))
      ;; Save full content
      (write-region nil nil temp-file)
      ;; Insert truncated header
      (goto-char (point-min))
      (insert (format "%s results too large (%d chars, %d lines) \
 for context window.\nStored in: %s\n\nFirst %d lines:\n\n"
                      prefix orig-size orig-lines temp-file max-lines))
      ;; Truncate to first max-lines lines
      (forward-line max-lines)
      (delete-region (point) (point-max))
      ;; Add footer with read instruction
      (goto-char (point-max))
      (insert (format "\n\n[Use Read tool with file_path=\"%s\" to view full results]"
                      temp-file)))))

(defun gptel-agent--glob (pattern &optional path depth)
  "Find files matching PATTERN using the `tree' command.

PATTERN is a case-insensitive regex pattern to match filenames against.
PATH is the optional directory to search (defaults to current directory).
DEPTH limits recursion depth when provided (non-negative integer).

Returns a string listing matching files with full paths, sorted by
modification time.  If the output is too large (see
`gptel-agent-truncate-threshold'), it writes the full results to a
temporary file and returns a truncated version with instructions to use
`Read' for the full contents.

Raises an error if PATTERN is empty, PATH is not readable, or the
`tree' executable is not found."
  (when (string-empty-p pattern)
    (error "Error: pattern must not be empty"))
  (if path
      (progn
        (setq path (gptel-agent--rebase-path path))
        (unless (and (file-readable-p path) (file-directory-p path))
          (error "Error: path %s is not readable" path)))
    (setq path "."))
  (unless (executable-find "tree" t)
    (error "Error: Executable `tree` not found.  This tool cannot be used"))
  (let ((full-path (expand-file-name path)))
    (with-temp-buffer
      (let* ((args (list "-l" "-f" "-i" "-I" ".git"
                         "--sort=mtime" "--ignore-case"
                         "--prune" "-P" pattern
                         (file-local-name full-path)))
             (args (if (natnump depth)
                       (nconc args (list "-L" (number-to-string depth)))
                     args))
             (exit-code (apply #'process-file "tree" nil t nil args)))
        (when (/= exit-code 0)
          (goto-char (point-min))
          (insert (format "Glob failed with exit code %d\n.STDOUT:\n\n"
                          exit-code))))
      (gptel-agent--truncate-buffer "glob")
      (buffer-string))))

;;;; Read files or directories
(defun gptel-agent--number-lines (text first-line)
  "Return TEXT with each line prefixed by its line number, `cat -n' style.

Numbering starts at FIRST-LINE.  The prefix is a right-aligned number
followed by a tab.  This prefix is for the model's reference only; it is
not part of the file's contents (so `Edit' `old_str' must not include
it)."
  (if (string-empty-p text)
      text
    (with-temp-buffer
      (insert text)
      (let* ((nlines (count-lines (point-min) (point-max)))
             (width (length (number-to-string (+ first-line (max 0 (1- nlines))))))
             ;; Build a fixed-width format like "%3d\t" -- guilemacs `format'
             ;; does not support the `*' dynamic-width flag.
             (fmt (format "%%%dd\t" width))
             (n first-line))
        (goto-char (point-min))
        (while (not (eobp))
          (insert (format fmt n))
          (cl-incf n)
          (forward-line 1)))
      (buffer-string))))

(defun gptel-agent--read-file-lines (filename &optional start-line end-line offset limit)
  "Return lines START-LINE to END-LINE (both inclusive) from FILENAME.

OFFSET and LIMIT are accepted as aliases: OFFSET is the line to start
reading from (like START-LINE) and LIMIT is the number of lines to read.
With no range given the whole file is read, subject to
`gptel-agent-read-file-size-threshold'.

Each returned line is prefixed with its line number (`cat -n' style) via
`gptel-agent--number-lines'; the prefix is for reference only and is not
part of the file's contents."
  (setq filename (gptel-agent--rebase-path filename))
  (unless (file-readable-p filename)
    (error "Error: File %s is not readable" filename))

  (when (file-directory-p filename)
    (error "Error: Cannot read directory %s as file" filename))

  (when (file-symlink-p filename)
    (setq filename (file-truename filename)))

  ;; Accept Claude-Code-style offset/limit as aliases for start_line/end_line.
  (when (and offset (not start-line)) (setq start-line offset))
  (when (and limit (not end-line))
    (setq end-line (+ (or start-line 1) limit -1)))

  (if (and (not start-line) (not end-line)) ;read full file
      (if (> (file-attribute-size (file-attributes filename))
             (* gptel-agent-read-file-size-threshold 1024))
          (error "Error: File is too large (> %d KB).Please specify a line range to read"
                 gptel-agent-read-file-size-threshold)
        (with-temp-buffer
          (insert-file-contents filename)
          (gptel-agent--number-lines (buffer-string) 1)))
    ;; Normalize a partial range: missing start means line 1, missing end
    ;; means "to end of file" (a huge end-line makes the loop below read to
    ;; EOF and return).
    (setq start-line (or start-line 1)
          end-line   (or end-line most-positive-fixnum))
    (cl-decf start-line)
    (let* ((first-line (1+ start-line))  ;number lines from the requested start
           (file-size (nth 7 (file-attributes filename)))
           (chunk-size (min file-size (* gptel-agent-read-file-size-threshold 1024)))
           (byte-offset 0) (line-offset (- end-line start-line)))
      (with-temp-buffer
        ;; Go to start-line
        (while (and (> start-line 0)
                    (< byte-offset file-size))
          (insert-file-contents
           filename nil byte-offset (+ byte-offset chunk-size))
          (setq byte-offset (+ byte-offset chunk-size))
          (setq start-line (forward-line start-line))
          (when (eobp)
            (if (/= (line-beginning-position) (line-end-position))
                ;; forward-line counted 1 extra line
                (cl-incf start-line))
            (delete-region (point-min) (line-beginning-position))))

        (delete-region (point-min) (point))

        ;; Go to end-line, forward by line-offset
        (cl-block nil
          (while (> line-offset 0)
            (setq line-offset (forward-line line-offset))
            (when (and (eobp) (/= (line-beginning-position) (line-end-position)))
              ;; forward-line counted 1 extra line
              (cl-incf line-offset))
            (if (= line-offset 0)
                (delete-region (point) (point-max))
              (if (>= byte-offset file-size)
                  (cl-return)
                (insert-file-contents
                 filename nil byte-offset (+ byte-offset chunk-size))
                (setq byte-offset (+ byte-offset chunk-size))))))

        (gptel-agent--number-lines (buffer-string) first-line)))))

(defun gptel-agent--grep (regex path &optional glob context-lines)
  "Search for REGEX in file or directory at PATH using ripgrep.

REGEX is a PCRE-format regular expression to search for.
PATH can be a file or directory to search in.

Optional arguments:
GLOB restricts the search to files matching the glob pattern.
  Examples: \"*.el\", \"*.md\", \"*.rs\"
CONTEXT-LINES specifies the number of lines of context to show
  around each match (0-15 inclusive, defaults to 0).

Returns a string containing matches grouped by file, with line numbers
and optional context.  Results are limited to 1000 or fewer matches per
file.  Results are sorted by modification time.

A search that matches nothing returns a \"No matches found\" message:
the searchers exit 1 in that case, which reports an empty result, not a
failure.  Only exit codes of 2 or more are reported as errors."
  (setq path (gptel-agent--rebase-path path))
  (unless (file-readable-p path)
    (error "Error: File or directory %s is not readable" path))
  (let* ((full-path (expand-file-name (substitute-in-file-name path)))
         ;; Explicitly set remote to save ourselves multiple file-remote-p
         ;; checks inside `executable-find'
         (remote (file-remote-p default-directory))
         (git-root (and (executable-find "git" remote)
                        (locate-dominating-file full-path ".git")))
         (grepper (cond
                   (git-root "git")
                   ((executable-find "rg" remote) "rg")
                   ((executable-find "grep" remote) "grep")
                   (t (error "Error: ripgrep/grep/git-grep not available, \
this tool cannot be used")))))
    (with-temp-buffer
      (let* ((default-directory (or git-root default-directory))
             (args
              (cond
               ((string= "git" grepper)
                (let* ((rel-path (file-relative-name full-path git-root))
                       (pathspecs
                        (list (if (and glob (file-directory-p full-path))
                                  (file-name-concat rel-path glob)
                                rel-path))))
                  (delq nil
                        (nconc
                         (list "grep"
                               "--line-number"
                               "--no-color"
                               (and (natnump context-lines)
                                    (format "-C%d" context-lines))
                               "--max-count=1000"
                               "--untracked"
                               "-P" regex
                               "--")
                         pathspecs))))
               ((string= "rg" grepper)
                (delq nil (list "--sort=modified"
                                (and (natnump context-lines)
                                     (format "--context=%d" context-lines))
                                (and glob (format "--glob=%s" glob))
                                ;; "--files-with-matches"
                                "--max-count=1000"
                                "--heading" "--line-number" "-e" regex
                                (file-local-name full-path))))
               ((string= "grep" grepper)
                (delq nil (list "--recursive"
                                (and (natnump context-lines)
                                     (format "--context=%d" context-lines))
                                (and glob (format "--include=%s" glob))
                                "--max-count=1000"
                                "--line-number" "--regexp" regex
                                (file-local-name full-path))))))
             (exit-code (apply #'process-file grepper nil '(t t) nil args)))
        (goto-char (point-min))
        (cond
         ;; grep, ripgrep and git-grep all exit 1 for "no lines selected":
         ;; a successful search with an empty result, not a failure.
         ;; Reporting it as an error invites the model to retry the search
         ;; or to report the tool as broken, when the useful answer is that
         ;; nothing matched.  Genuine failures are exit >= 2.
         ((= exit-code 1)
          (insert (format "No matches found for %s in %s%s\n" regex path
                          (if glob (format " (glob %s)" glob) ""))))
         ((/= exit-code 0)
          (insert (format "Error: search failed with exit-code %d.  Tool output:\n\n"
                          exit-code))))
        (gptel-agent--truncate-buffer "grep")
        (buffer-string)))))

;;; Todo-write tool (task tracking)
(defvar-local gptel-agent--todos nil)

(defun gptel-agent-toggle-todos ()
  "Toggle the display of the gptel agent todo list."
  (interactive)
  (pcase-let ((`(,prop-value . ,ov)
               (or (get-char-property-and-overlay (point) 'gptel-agent--todos)
                   (get-char-property-and-overlay
                    (previous-single-char-property-change
                     (point) 'gptel-agent--todos nil (point-min))
                    'gptel-agent--todos))))
    (if-let* ((fmt (overlay-get ov 'after-string)))
        (progn (overlay-put ov 'gptel-agent--todos fmt)
               (overlay-put ov 'after-string nil))
      (overlay-put ov 'after-string
                   (and (stringp prop-value) prop-value))
      (overlay-put ov 'gptel-agent--todos t))))

(defun gptel-agent--write-todo (todos)
  "Display a formatted task list in the buffer.

TODOS is a list of plists with keys :content, :activeForm, and :status.
Completed items are displayed with strikethrough and shadow face.
Exactly one item should have status \"in_progress\"."
  (setq gptel-agent--todos todos)
  ;; Update overlay
  (let* ((info (gptel-fsm-info gptel--fsm-last))
         (where-from
          (previous-single-property-change
           (plist-get info :position) 'gptel nil (point-min)))
         (where-to (plist-get info :position)))
    (unless (= where-from where-to)
      (pcase-let ((`(,_ . ,todo-ov)
                   (get-char-property-and-overlay where-from 'gptel-agent--todos)))
        (if todo-ov
            ;; Move if reusing an old overlay and the text has changed.
            (move-overlay todo-ov where-from where-to)
          (setq todo-ov (make-overlay where-from where-to nil t))
          (overlay-put todo-ov 'gptel-agent--todos t)
          (overlay-put todo-ov 'evaporate t)
          (overlay-put todo-ov 'priority -40)
          (overlay-put todo-ov 'keymap (define-keymap
                                         "<tab>" #'gptel-agent-toggle-todos
                                         "TAB"   #'gptel-agent-toggle-todos))
          (plist-put
           info :post              ; Don't use push, see note in gptel-anthropic
           (cons (lambda (&rest _)      ; Clean up header line after tasks are done
                   (when (and gptel-mode gptel-use-header-line header-line-format)
                     (setf (nth 2 header-line-format) gptel--header-line-info)))
                 (plist-get info :post))))
        (let* ((formatted-todos         ; Format the todo list
                (mapconcat
                 (lambda (todo)
                   (pcase (plist-get todo :status)
                     ("completed"
                      (concat "✓ " (propertize (plist-get todo :content)
                                               'face '(:inherit shadow :strike-through t))))
                     ("in_progress"
                      (concat "● " (propertize (plist-get todo :activeForm)
                                               'face '(:inherit bold :inherit warning))))
                     (_ (concat "○ " (plist-get todo :content)))))
                 todos "\n"))
               (in-progress
                (cl-loop for todo across todos
                         when (equal (plist-get todo :status) "in_progress")
                         return (plist-get todo :activeForm)))
               (todo-display
                (concat
                 (unless (= (char-before (overlay-end todo-ov)) 10) "\n")
                 gptel-agent--hrule
                 (propertize "Task list: [ "
                             'face '(:inherit font-lock-comment-face :inherit bold))
                 (save-excursion
                   (goto-char (1- (overlay-end todo-ov)))
                   (propertize (substitute-command-keys "\\[gptel-agent-toggle-todos]")
                               'face 'help-key-binding))
                 (propertize " to toggle display ]\n" 'face 'font-lock-comment-face)
                 formatted-todos "\n"
                 gptel-agent--hrule)))
          (overlay-put todo-ov 'after-string todo-display)
          (when (and gptel-mode gptel-use-header-line in-progress header-line-format)
            (setf (nth 2 header-line-format)
                  (concat (propertize
                           " " 'display
                           `(space :align-to (- right ,(+ 5 (length in-progress)))))
                          (propertize (concat "Task: " in-progress)
                                      'face 'font-lock-escape-face))))))))
  t)

;;; Skill tool
(defun gptel-agent--get-skill (skill &optional _args)
  "Return the details of the SKILL.

This loads the body of the corresponding SKILL.  When using this as a
tool in gptel, make sure the known skills are added to the context
window.  `gptel-agent--skills-system-message' can be used to generate
the known skills as string ready to be included to the context."
  (let ((skill-dir
         (car-safe
          (alist-get skill gptel-agent--skills nil nil #'string-equal))))
    (if (not skill-dir)
        (format "Error: skill %s not found." skill)
      (let* ((skill-dir-expanded (expand-file-name skill-dir))
             (skill-files
              (mapcar
               (lambda (full-path)
                 (cons (file-relative-name full-path skill-dir-expanded)
                       full-path))
               (directory-files-recursively skill-dir-expanded ".*")))
             (body (plist-get
                    (cdr (gptel-agent-read-file
                          (expand-file-name "SKILL.md" skill-dir)))
                    :system)))
        (if body
            (let (start)
              (with-temp-buffer
                (insert "## Skill: " skill
                        "\n- base dir: " skill-dir-expanded "\n")
                (setq start (point))
                (insert body)
                (pcase-dolist (`(,rel-path . ,full-path) skill-files)
                  (unless (string-match-p "SKILL\\.md" rel-path)
                    (goto-char start)
                    (while (search-forward-regexp (regexp-quote rel-path) nil t)
                      (replace-match full-path t t))))
                (buffer-string)))
          (format "Could not load body of skill %s" skill))))))

;;; Task tool (sub-agent)
(defvar gptel-agent-request--handlers
  `((WAIT ,#'gptel-agent--indicate-wait
          ,#'gptel--handle-wait)
    (TPRE ,#'gptel--handle-pre-tool ,#'gptel--fsm-transition)
    (TOOL ,#'gptel-agent--indicate-tool-call
          ,#'gptel--handle-tool-use)
    (TRET ,#'gptel--handle-post-tool
          ,#'gptel--handle-tool-result))
  "See `gptel-request--handlers'.")

(defun gptel-agent--task-preview-setup (arg-values _info)
  "Preview setup for Agent.
INFO is the tool call info plist.
ARG-VALUES is a list: (type description prompt)"
  (pcase-let ((from (point))
              (`(,type ,desc ,prompt) arg-values))
    (insert "("
            (propertize "Agent " 'font-lock-face 'font-lock-keyword-face)
            (propertize (prin1-to-string type)
                        'font-lock-face 'font-lock-escape-face)
            " " (propertize (prin1-to-string desc)
                            'font-lock-face
                            '(:inherit font-lock-constant-face :inherit bold))
            "\n" (propertize (prin1-to-string prompt)
                             'line-prefix "  "
                             'wrap-prefix "  "
                             'font-lock-face 'font-lock-constant-face)
            ")\n\n")
    (gptel-agent--confirm-overlay from (point) t)))

(defun gptel-agent--indicate-wait (fsm)
  "Display waiting indicator for agent task FSM."
  (when-let* ((info (gptel-fsm-info fsm))
              (info-ov (plist-get info :context))
              (count (overlay-get info-ov 'count)))
    (run-at-time
     1.5 nil
     (lambda (ov count)
       (when (and (overlay-buffer ov)
                  (eql (overlay-get ov 'count) count))
         (let* ((task-msg (overlay-get ov 'msg))
                (new-info-msg
                 (concat task-msg
                         (concat
                          (propertize "Waiting... " 'face 'warning) "\n"
                          (propertize "\n" 'face
                                      '(:inherit shadow :underline t :extend t))))))
           (overlay-put ov 'after-string new-info-msg))))
     info-ov count)))

(defun gptel-agent--indicate-tool-call (fsm)
  "Display tool call indicator for agent task FSM."
  (when-let* ((info (gptel-fsm-info fsm))
              (tool-use (plist-get info :tool-use))
              (ov (plist-get info :context)))
    ;; Update overlay with tool calls
    (when (overlay-buffer ov)
      (let* ((task-msg (overlay-get ov 'msg))
             (info-count (overlay-get ov 'count))
             (new-info-msg))
        (setq new-info-msg
              (concat task-msg
                      (concat
                       (propertize "Calling Tools... " 'face 'mode-line-emphasis)
                       (if (= info-count 0) "\n" (format "(+%d)\n" info-count))
                       (mapconcat (lambda (call)
                                    (gptel--format-tool-call
                                     (plist-get call :name)
                                     (map-values (plist-get call :args))))
                                  tool-use)
                       "\n" gptel-agent--hrule)))
        (overlay-put ov 'count (+ info-count (length tool-use)))
        (overlay-put ov 'after-string new-info-msg)))))

(defun gptel-agent--task-overlay (where &optional agent-type description)
  "Create overlay for agent task at WHERE with AGENT-TYPE and DESCRIPTION."
  (let* ((bounds                  ;where to place the overlay, handle edge cases
          (save-excursion
            (goto-char where)
            (when (bobp) (insert "\n"))
            (if (and (bolp) (eolp))
                (cons (1- (point)) (point))
              (cons (line-beginning-position) (line-end-position)))))
         (ov (make-overlay (car bounds) (cdr bounds) nil t))
         (model
          (propertize (concat (gptel--model-name gptel-model))
                      'face 'font-lock-comment-face))
         (msg (concat
               (unless (eq (char-after (car bounds)) 10) "\n")
               "\n" gptel-agent--hrule
               (propertize (concat (capitalize agent-type) " Task: ")
                           'face 'font-lock-escape-face)
               (propertize (or description "(no description)") 'face 'font-lock-doc-face)
               (propertize
                " " 'display
                (if (and (display-graphic-p) (fboundp 'string-pixel-width))
                    `(space :align-to (- right (,(string-pixel-width model))))
                  `(space :align-to (- right ,(+ 5 (string-width model))))))
               model "\n")))
    (prog1 ov
      (overlay-put ov 'gptel-agent t)
      (overlay-put ov 'count 0)
      (overlay-put ov 'msg msg)
      (overlay-put ov 'line-prefix "")
      (overlay-put
       ov 'after-string
       (concat msg (propertize "Waiting..." 'face 'warning) "\n"
               gptel-agent--hrule)))))

(defun gptel-agent--agent-tool-guard (fn enum)
  "Wrap Agent-tool function FN so it refuses subagent types outside ENUM.

A narrowed :enum is only a schema hint: nothing rejects a `subagent_type'
the model invents, and `gptel-agent--task' would then dispatch an agent the
caller is not permitted to reach -- exactly the escape hatch the narrowing
exists to close.  Enforce it rather than advertise it.

The guard rides on the per-request tool copy the model was actually given,
which is the struct `gptel--handle-tool-use' resolves out of the request's
`:tools' when the call comes back.  That keeps the permission set attached
to the request it belongs to, with no global state to get out of step when
sub-agents run concurrently.

FN is called with the Agent tool's async signature; a refusal reports back
through the callback so the model can retry with a permitted agent."
  (let ((allowed (append enum nil)))
    (lambda (main-cb agent-type description prompt)
      (if (member agent-type allowed)
          (funcall fn main-cb agent-type description prompt)
        (funcall main-cb
                 (format "Error: not permitted to delegate to subagent_type %S here.  \
Allowed values: %s"
                         agent-type (mapconcat #'identity allowed ", ")))))))

(defun gptel-agent--copy-agent-tool (tool enum)
  "Return a copy of the Agent TOOL with its subagent_type :enum set to ENUM.

`gptel--copy-tool' is a shallow struct copier, so the :args plist holding
the subagent_type :enum is deep-copied here; otherwise narrowing would
mutate the shared global Agent tool that `gptel-agent-update' sets in
place.  The copy's function is wrapped to enforce ENUM -- see
`gptel-agent--agent-tool-guard'."
  (let ((copy (gptel--copy-tool tool)))
    (setf (gptel-tool-args copy)
          (mapcar (lambda (arg)
                    (if (equal (plist-get arg :name) "subagent_type")
                        (plist-put (copy-sequence arg) :enum enum)
                      arg))
                  (gptel-tool-args tool)))
    (setf (gptel-tool-function copy)
          (gptel-agent--agent-tool-guard (gptel-tool-function tool) enum))
    copy))

(defun gptel-agent--agent-tool-spec-p (spec)
  "Return non-nil if tool SPEC is, or names, the Agent tool.

SPEC is either a `gptel-tool' struct (as found in `gptel-tools') or a tool
name string (as found in a preset's :tools list)."
  (equal "Agent" (if (gptel-tool-p spec) (gptel-tool-name spec) spec)))

(defun gptel-agent--narrow-agent-tool (tools agent-name)
  "Return TOOLS with the Agent tool's subagent_type enum narrowed.

The enum is restricted to AGENT-NAME's `delegates-to' frontmatter list, so
a read-only agent cannot reach write tools transitively by delegating to a
write agent.  If AGENT-NAME declares no `delegates-to', the Agent tool is
dropped entirely (no delegation permitted).  Agents without the Agent tool
are unaffected.

TOOLS is a list of `gptel-tool' structs or of tool specs accepted by
`gptel-get-tool' — the former when narrowing the dynamic `gptel-tools' for
a sub-agent dispatched by `gptel-agent--task', the latter when narrowing
the :tools of the preset an agent is selected through at top level.  The
Agent entry is always returned as a struct, since only a struct can carry
the narrowed enum; other entries pass through untouched."
  (let ((delegates (plist-get (cdr (assoc agent-name gptel-agent--agents))
                              :delegates-to)))
    (delq nil
          (mapcar
           (lambda (tool)
             (if (gptel-agent--agent-tool-spec-p tool)
                 (and delegates
                      (gptel-agent--copy-agent-tool
                       (gptel-get-tool tool) (vconcat delegates)))
               tool))
           tools))))

(defun gptel-agent--task (main-cb agent-type description prompt)
  "Call a gptel agent to do specific compound tasks.

MAIN-CB is the main callback to return a value to the main loop.
AGENT-TYPE is the name of the agent.
DESCRIPTION is a short description of the task.
PROMPT is the detailed prompt instructing the agent on what is required."
  (gptel-with-preset
      (nconc (list :include-reasoning nil
                   :use-tools t
                   :context nil)       ;Can be overriden by agent
              (and gptel-agent-preset
                   (copy-sequence
                    (cl-etypecase gptel-agent-preset
                      (symbol (gptel-get-preset gptel-agent-preset))
                      (plist gptel-agent-preset))))
              ;; `:delegates-to' is gptel-agent's own key, consumed by the
              ;; narrowing below; `gptel-with-preset' warns (twice -- once
              ;; walking the plist for symbols, once applying it) about any key
              ;; it does not recognize.  `--plist-without' also returns a fresh
              ;; copy, so the assembled spec does not share list structure with
              ;; the live `gptel-agent--agents' entry.
              (gptel-agent--plist-without
               (cdr (assoc agent-type gptel-agent--agents)) :delegates-to))
    ;; Narrow the Agent tool's subagent_type enum to this agent's
    ;; `delegates-to', so delegation can't be used as an escape hatch to
    ;; tools the agent itself isn't allowed.  Then wrap the sub-agent's
    ;; tools for the execution context: `gptel-with-preset' above reset
    ;; `gptel-tools' to fresh registry structs, so the parent's own
    ;; context wrappers do not carry over.
    (let* ((gptel-tools (gptel-agent--contextualize-tools
                         (gptel-agent--narrow-agent-tool gptel-tools agent-type)
                         'subagent))
           (info (gptel-fsm-info gptel--fsm-last))
           (where (or (plist-get info :tracking-marker)
                      (plist-get info :position)))
           (partial (format "%s result for task: %s\n\n"
                            (capitalize agent-type) description)))
      (gptel--update-status " Calling Agent..." 'font-lock-escape-face)
      (gptel-request prompt
        :context (gptel-agent--task-overlay where agent-type description)
        :fsm (gptel-make-fsm :table gptel-send--transitions
                             :handlers gptel-agent-request--handlers)
        :transforms (list #'gptel--transform-add-context)
        :callback
        (lambda (resp info)
          (let ((ov (plist-get info :context)))
            (pcase resp
              ('nil
               (delete-overlay ov)
               (funcall main-cb
                        (format "Error: Task %s could not finish task \"%s\". \

Error details: %S"
                                agent-type description (plist-get info :error))))
              (`(tool-call . ,calls)
               (unless (plist-get info :tracking-marker)
                 (plist-put info :tracking-marker where))
               (gptel--display-tool-calls calls info))
              ((pred stringp)
               (setq partial (concat partial resp))
               ;; If tool use is pending, the agent isn't done, so we just
               ;; accumulate output without printing it.  We print at the end.
               (unless (plist-get info :tool-use)
                 (delete-overlay ov)
                 (when-let* ((transformer (plist-get info :transformer)))
                   (setq partial (funcall transformer partial)))
                 (funcall main-cb partial)))
              ('abort
               (delete-overlay ov)
               (funcall main-cb
                        (format "Error: Task \"%s\" was aborted by the user. \
%s could not finish."
                                description agent-type))))))))))

;;; Register tool call preview functions

(pcase-dolist (`(,tool-name . ,setup-fn)
               `(("Write"     ,#'gptel-agent--write-file-preview-setup)
                 ("Eval"     ,#'gptel-agent--eval-elisp-preview-setup)
                 ("Bash"   ,#'gptel-agent--execute-bash-preview-setup)
                 ("Edit"     ,#'gptel-agent--edit-files-preview-setup)
                 ("Insert" ,#'gptel-agent--insert-in-file-preview-setup)
                 ("Agent"     ,#'gptel-agent--task-preview-setup)))
  (setf (alist-get tool-name gptel--tool-preview-alist
                   nil nil #'equal)
        setup-fn))

;;; All tool declarations

(gptel-make-tool
 :name "Bash"
 :function #'gptel-agent--execute-bash
 :description "Execute Bash commands.

This tool provides access to a Bash shell with GNU coreutils (or equivalents) available.
Use this to inspect system state, run builds, tests or other development or system administration tasks.

Do NOT use this for file operations, finding, reading or editing files.
Use the provided file tools instead: `Read`, `Write`, `Edit`, \
`Glob`, `Grep`

- Quote file paths with spaces using double quotes.
- Chain dependent commands with && (or ; if failures are OK)
- Use absolute paths instead of cd when possible
- For parallel commands, make multiple `Bash` calls in one message
- Run tests, check your work or otherwise close the loop to verify changes you make.
- Commands time out after a couple of minutes and are then killed, so avoid \
long-running commands or run them with appropriate flags.
- Very large output is truncated and spilled to a temp file you can `Read`; \
prefer filtering output with pipes (head, tail, grep) to keep it small.

EXAMPLES:
- List files with details: 'ls -lah /path/to/dir'
- Find recent errors: 'grep -i error /var/log/app.log | tail -20'
- Check file type: 'file document.pdf'
- Count lines: 'wc -l *.txt'

The command will be executed in the current working directory.  Output is
returned as a string.  Long outputs should be filtered/limited using pipes."
 :args '(( :name "command"
           :type string
           :description "The Bash command to execute.  \
Can include pipes and standard shell operators.
Example: 'ls -la | head -20' or 'grep -i error app.log | tail -50'"))
 :category "gptel-agent"
 :confirm t
 :include t
 :async t)

(defun gptel-agent--eval-elisp (expression)
  "Evaluate EXPRESSION (a string) in this Emacs; return the result text.
The first sexp is read and evaluated with lexical binding; the
%S-formatted value and any output printed to `standard-output' come
back, and errors are reported as text."
  (let ((standard-output (generate-new-buffer " *gptel-agent-eval-elisp*"))
        (result nil) (output nil))
    (unwind-protect
        (condition-case err
            (progn
              (setq result (eval (read expression) t))
              (when (> (buffer-size standard-output) 0)
                (setq output (with-current-buffer standard-output (buffer-string))))
              (concat
               (format "Result:\n%S" result)
               (and output (format "\n\nSTDOUT:\n%s" output))))
          ((error user-error)
           (concat
            (format "Error: eval failed with error %S: %S"
                    (car err) (cdr err))
            (and output (format "\n\nSTDOUT:\n%s" output)))))
      (kill-buffer standard-output))))

(defun gptel-agent--eval (callback expression)
  "Evaluate EXPRESSION for the Eval tool, reporting through CALLBACK.

Offers the expression to `gptel-agent-eval-function' first -- the seam
that retargets evaluation at another Emacs instance -- and evaluates
locally when no such function is configured or it declines.  Async so a
retargeted evaluation can complete from a process filter; the local
path calls CALLBACK immediately."
  (condition-case err
      (unless (and gptel-agent-eval-function
                   (funcall gptel-agent-eval-function callback expression))
        (funcall callback (gptel-agent--eval-elisp expression)))
    (error (funcall callback
                    (format "Error: eval dispatch failed: %S" err)))))

(gptel-make-tool
 :name "Eval"
 :function #'gptel-agent--eval
 :description "Evaluate Elisp EXPRESSION and return result and any printed output.

EXPRESSION can be anything to evaluate.  It can be a function call, a
variable, a quasi-quoted expression.  The only requirement is that only
the first sexp will be read and evaluated, so if you need to evaluate
multiple expressions, make one call per expression.  Do not combine
expressions using progn etc.  Just go expression by expression and try
to make standalone single expressions.

Instead of saying \"I can't calculate that\" etc, use this tool to
evaluate the result.

The return value is formated to a string using %S, so a string will be
returned as an escaped embedded string and literal forms will be
compatible with `read' where possible.  Some forms have no printed
representation that can be read and will be represented with
#<hash-notation> instead.

Output from `print`, `prin1`, and `princ` is captured and returned as STDOUT.
Use `print` for diagnostic output, not `message` (which goes to *Messages* buffer
and is not captured).

You can use this to quickly change a user setting, check a variable, or
demonstrate something to the user."
 :args '(( :name "expression"
           :type string
           :description "A single elisp sexp to evaluate."))
 :category "gptel-agent"
 :confirm t
 :include t
 :async t)

(gptel-make-tool
 :name "WebSearch"
 :function 'gptel-agent--web-search-eww
 :description "Search the web for the first five results to a query.  The query can be an arbitrary string.  Returns the top five results from the search engine as a list of plists.  Each object has the keys `:url` and `:excerpt` for the corresponding search result.

This tool uses the Emacs web browser (eww) with its default search engine (typically DuckDuckGo) to perform searches. No API key is required.

If required, consider using the url as the input to the `Read` tool to get the contents of the url.  Note that this might not work as the `Read` tool does not handle javascript-enabled pages."
 :args '((:name "query"
                :type string
                :description "The natural language search query, can be multiple words.")
         (:name "count"
                :type integer
                :description "Number of results to return (default 5)"
                :optional t))
 :include t
 :async t
 :category "gptel-agent")

(gptel-make-tool
 :function #'gptel-agent--read-url
 :name "WebFetch"
 :description "Fetch and read the contents of a URL.

- Returns the text of the URL (not HTML) formatted for reading.
- Request times out after 30 seconds."
 :args '(( :name "url"
           :type "string"
           :description "The URL to read"))
 :async t
 :include t
 :category "gptel-agent")

(gptel-make-tool
 :name "YouTube"
 :function #'gptel-agent--yt-read-url
 :description "Find the description and video transcript for a youtube video.  Returns a markdown formatted string containing two sections:

\"description\": The video description added by the uploader
\"transcript\": The video transcript in SRT format"
 :args '((:name "url"
                :description "The youtube video URL, for example \"https://www.youtube.com/watch?v=H2qJRnV8ZGA\""
                :type "string"))
 :category "gptel-agent"
 :async t
 :include t)

(gptel-make-tool
 :name "Diagnostics"
 :description "Collect all code diagnostics with severity high/medium \
across all open buffers in the current project.

With optional argument `all`, collect notes and low-severity diagnostics
too."
 :function #'gptel-agent--flymake-diagnostics
 :args (list '( :name "all"
                :type boolean
                :description
                "Whether low-severity diagnostics (notes) should also be collected."
                :optional t))
 :category "gptel-agent"
 :include t)

(gptel-make-tool
 :name "Mkdir"
 :description "Create a new directory with the given name in the specified parent directory"
 :function #'gptel-agent--make-directory
 :args (list '( :name "parent"
                :type "string"
                :description "The parent directory where the new directory should be created, e.g. /tmp")
             '( :name "name"
                :type "string"
                :description "The name of the new directory to create, e.g. testdir"))
 :category "gptel-agent"
 :confirm t
 :include t)

(gptel-make-tool
 :name "Edit"
 :description
 "Replace text in a single file by exact string matching.

Provide the file `path`, the `old_str` to find, and the `new_str` to put \
in its place.  `old_str` must match one unique section of the file \
exactly, including all whitespace, so include enough surrounding context \
that the match is unambiguous.  The matched text is replaced verbatim.

- To replace every occurrence of `old_str` rather than requiring a unique \
match, set `replace_all` to true.
- To change several files, call this tool once per file.  Calls issued in \
a single response run in parallel.

`old_str` must be the file's actual text.  The line-number prefixes the \
\"Read\" tool adds to its output are NOT part of the file - do not include \
them in `old_str` or `new_str`.

To purely add text at a given line, use \"Insert\" instead.

You must \"Read\" a file in this session before modifying it.  Editing a \
file you have not read, or one that changed on disk since you read it, is \
refused; \"Write\" and \"Insert\" enforce the same rule, so they are not a \
way around it."
 :function #'gptel-agent--edit-files
 :args '(( :name "path"
           :description "Path of the single file to edit"
           :type string)
         ( :name "old_str"
           :description "Exact original text to replace (must be unique unless `replace_all')"
           :type string)
         ( :name "new_str"
           :description "Replacement text"
           :type string)
         ( :name "replace_all"
           :description "Replace every occurrence of `old_str` rather than \
requiring a unique match.  Defaults to false."
           :type boolean
           :optional t))
 :category "gptel-agent"
 :confirm t
 :include t)

(gptel-make-tool
 :name "Insert"
 :description "Insert `new_str` after `line_number` in file at `path`.

Use this tool for purely additive actions: adding text to a file at a \
specific location with no changes to the surrounding context.

`line_number` refers to the file's own line numbering (as shown by the \
\"Read\" tool's line-number prefixes); do not include those prefixes in \
`new_str`.

You must \"Read\" a file in this session before modifying it.  Inserting \
into a file you have not read, or one that changed on disk since you read \
it, is refused."
 :function #'gptel-agent--insert-in-file
 :args '(( :name "path"
           :description "Path of file to edit."
           :type string)
         ( :name "line_number"
           :description "The line number at which to insert `new_str`, with
- 0 to insert at the beginning, and
- -1 to insert at the end."
           :type integer)
         ( :name "new_str"
           :description "String to insert at `line_number`."
           :type string))
 :category "gptel-agent"
 :confirm t
 :include t)

(gptel-make-tool
 :name "Write"
 :description "Create a new file with the specified content.
Overwrites an existing file, so use with care!
Consider using the more granular tools \"Insert\" or \"Edit\" first.

If the file already exists you must \"Read\" it in this session before \
writing.  Overwriting a file you have not read, or one that changed on disk \
since you read it, is refused - this is not a way around \"Edit\"'s same \
requirement."
 :function #'gptel-agent--write-file
 :args (list '( :name "path"
                :type "string"
                :description "The directory where to create the file, \".\" is the current directory.")
             '( :name "filename"
                :type "string"
                :description "The name of the file to create.")
             '( :name "content"
                :type "string"
                :description "The content to write to the file"))
 :category "gptel-agent"
 :confirm t)

(gptel-make-tool
 :name "Glob"
 :description "Recursively find files matching a provided glob pattern.

- Supports glob patterns like \"*.md\" or \"*test*.py\".
  The glob applies to the basename of the file (with extension).
- Does not support double wildcard \"**/*\".
- Returns matching file paths at all depths sorted by modification time.
  Limit the depth of the search by providing the `depth` argument.
- When you are doing an open ended search that may require multiple rounds
  of globbing and grepping, use the \"Agent\" tool instead
- You can call multiple tools in a single response.  It is always better to
  speculatively perform multiple searches in parallel if they are potentially useful."
 :function #'gptel-agent--glob
 :args '(( :name "pattern"
           :type string
           :description "Glob pattern to match, for example \"*.el\". Must not be empty.
Use \"*\" to list all files in a directory.")
         ( :name "path"
           :type string
           :description "Directory to search in.  Supports relative paths and defaults to \".\""
           :optional t)
         ( :name "depth"
           :description "Limit directory depth of search, 1 or higher. Defaults to no limit."
           :type integer
           :optional t))
 :category "gptel-agent"
 :include t)

(gptel-make-tool
 :name "Read"
 :description (format "Read file contents between specified line numbers `start_line` and `end_line`,
with both ends included.

Consider using the \"Grep\" tool to find the right range to read first.

Reads the whole file if the line range is not provided.

Output is returned with each line prefixed by its line number in `cat -n` \
format (a number, then a tab, then the line).  These prefixes are for \
your reference when addressing `Insert`/`Edit`; they are NOT part of the \
file and must not be reproduced in `old_str` or written content.

`offset` and `limit` are accepted as aliases for `start_line`/`end_line`: \
`offset` is the line to start from and `limit` the number of lines to read.

Files over %d KB in size can only be read by specifying a line range."
                      gptel-agent-read-file-size-threshold)
 :function #'gptel-agent--read-file-lines
 :args '(( :name "file_path"
           :type string
           :description "The path to the file to be read.")
         ( :name "start_line"
           :type integer
           :description "The line to start reading from, defaults to the start of the file"
           :optional t)
         ( :name "end_line"
           :type integer
           :description "The line up to which to read, defaults to the end of the file."
           :optional t)
         ( :name "offset"
           :type integer
           :description "Alias for `start_line`: the line to start reading from."
           :optional t)
         ( :name "limit"
           :type integer
           :description "Number of lines to read, starting at `offset`/`start_line`."
           :optional t))
 :category "gptel-agent"
 :include t)

(gptel-make-tool
 :name "Grep"
 :description "Search for text in file(s) at `path`.

Use this tool to find relevant parts of files to read.

Returns a list of matches prefixed by the line number, and grouped by file.  Can search an individual file (if providing a file path) or a directory.  Consider using this tool to find the right line range for the \"Read\" tool.

If nothing matches, the result is a \"No matches found\" message.  That is a successful search reporting an empty result -- do not retry it as if the tool had failed.

When searching directories, optionally restrict the types of files in the search with a `glob`.  Can request context lines around each match using the `context_lines` parameters."
 :function #'gptel-agent--grep
 :args '(( :name "regex"
           :description "Regular expression to search for in file contents."
           :type string)
         ( :name "path"
           :description "File or directory to search in."
           :type string)
         ( :name "glob"
           :description "Optional glob to restrict file types to search for.
Only required when path is a directory.
Examples: *.md, *.rs"
           :type string
           :optional t)
         ( :name "context_lines"
           :description "Number of lines of context to retrieve around each match (0-15 inclusive).
Optional, defaults to 0."
           :optional t
           :type integer
           :maximum 15))
 :category "gptel-agent"
 :include t)

(gptel-make-tool
 :name "TodoWrite"
 :description "Create and manage a structured task list for your current session.  \
Helps track progress and organize complex tasks. Use proactively for multi-step work.

Only one todo can be `in_progress` at a time."
 :function #'gptel-agent--write-todo
 :args
 '(( :name "todos"
     :type array
     :items
     ( :type object
       :properties
       (:content
        ( :type string :minLength 1
          :description "Imperative form describing what needs to be done (e.g., 'Run tests')")
        :status
        ( :type string
          :enum ["pending" "in_progress" "completed"]
          :description "Task status: pending, in_progress, or completed (exactly one)")
        :activeForm
        ( :type string :minLength 1
          :description "Present continuous form shown during execution (e.g., 'Running tests')")))))
 :category "gptel-agent"
 :include nil)

(gptel-make-tool
 :name "Skill"
 :description "Load a skill into the current conversation.

Each skill provides guidance on how to execute a specific task.
You can invoke a skill with optional args, the args are for your future reference only.

When to use:
- When a skill is relevant, you must invoke this tool IMMEDIATELY
- This is a BLOCKING REQUIREMENT: invoke the relevant Skill tool before generating any other response about the task
- Only use skills listed in your prompt
- Do not invoke a skill that is already loaded.

How to use:
- Invoke with the skill name and optional args.  The args are for your reference only
- Examples:
    - `skill: \"pdf\"` - invoke the pdf skill
    - `skill: \"commit\", args: \"-m 'Fix bug'\"` - invoke with arguments
    - `skill: \"review-pr\", args: \"123\"` - invoke with arguments"
 :function #'gptel-agent--get-skill
 :args '(( :name "skill"
           :type string
           :description "Name of the skill, chosen from the list of available skills")
         ( :name "args"
           :type string
           :optional t
           :description "Args relevant to the skill, for your future reference"))
 :category "gptel-agent"
 :include t)

(gptel-make-tool
 :name "Agent"
 :description "Launch a specialized agent to handle complex, multi-step tasks autonomously.  \
Agents run independently and return results in one message.  \
Use for open-ended searches, complex research, or when uncertain about finding results in first few tries."
 :function #'gptel-agent--task
 :args '(( :name "subagent_type"
           :type string
           :enum ["researcher" "introspector"]
           :description "The type of specialized agent to use for this task")
         ( :name "description"
           :type string
           :description "A short (3-5 word) description of the task")
         ( :name "prompt"
           :type "string"
           :description "The detailed task for the agent to perform autonomously.  \
Should include exactly what information the agent should return."))
 :category "gptel-agent"
 :async t
 :confirm t
 :include t)

(provide 'gptel-agent-tools)
;;; gptel-agent-tools.el ends here

;; Local Variables:
;; elisp-flymake-byte-compile-load-path: ("~/.local/share/git/elpaca/repos/gptel/" "~/.local/share/git/elpaca/repos/transient/lisp" "~/.local/share/git/elpaca/repos/compat/")
;; End:
