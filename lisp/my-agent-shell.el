;;; my-agent-shell.el --- Personal agent-shell extensions and Antigravity helpers -*- lexical-binding: t; -*-

;;; Commentary:
;;
;; Extracted from init.el to keep the main config manageable:
;; - Client-side allowlist workaround for agy acp (#1897, #1966)
;; - Session picker directory shortcuts, cross-directory session listing, missing CWD guard
;; - Antigravity account quota header indicator (`agy usage --json')
;; - Unified inline overlay above the live prompt showing:
;;   1. Live Antigravity subagent progress (by tailing brain `transcript.jsonl')
;;   2. Live Antigravity background bash tasks (by tailing brain `transcript.jsonl' + task logs)
;;   3. Queued follow-up prompts (`:pending-prompts')

;;; Code:

(require 'agent-shell)
(require 'ansi-color)
(require 'cl-lib)
(require 'map)
(require 'parse-time)
(require 'pp)
(require 'seq)
(require 'subr-x)

;;;; ============================================================
;;;; Client-side permission allowlist (agy acp #1897 / #1966)
;;;; ============================================================

(defvar my/agent-shell-allow-file
  (expand-file-name "agent-shell-allow.eld" user-emacs-directory)
  "File storing persisted regexp allow rules for `agent-shell'.")

(defvar my/agent-shell-extra-directories nil
  "Alist of (NAME . DIRECTORY) shortcuts added to the `agent-shell' session picker.")

(defvar my/agent-shell-allow-rules nil)
(defvar my/agent-shell-allow-file-mtime nil)
(defvar-local my/agent-shell-session-allow-rules nil)

(defun my/agent-shell-edit-allow-rules ()
  "Open the persisted `agent-shell' allow rules file for editing."
  (interactive)
  (unless (file-exists-p my/agent-shell-allow-file)
    (with-temp-file my/agent-shell-allow-file
      (insert ";; Regexp allow rules for agent-shell permission prompts.\n()\n")))
  (find-file my/agent-shell-allow-file))

(defun my/agent-shell-load-allow-rules ()
  "Return persisted allow rules, reloading if the file changed on disk."
  (if (file-exists-p my/agent-shell-allow-file)
      (let ((mtime (file-attribute-modification-time
                    (file-attributes my/agent-shell-allow-file))))
        (unless (equal mtime my/agent-shell-allow-file-mtime)
          (with-temp-buffer
            (insert-file-contents my/agent-shell-allow-file)
            (setq my/agent-shell-allow-rules
                  (ignore-errors (read (current-buffer)))
                  my/agent-shell-allow-file-mtime mtime))))
    (setq my/agent-shell-allow-rules nil
          my/agent-shell-allow-file-mtime nil))
  my/agent-shell-allow-rules)

(defun my/agent-shell-save-allow-rules ()
  "Write `my/agent-shell-allow-rules' to `my/agent-shell-allow-file'."
  (with-temp-file my/agent-shell-allow-file
    (insert ";; Regexp allow rules for agent-shell permission prompts.\n")
    (pp my/agent-shell-allow-rules (current-buffer)))
  (setq my/agent-shell-allow-file-mtime
        (file-attribute-modification-time
         (file-attributes my/agent-shell-allow-file))))

(defun my/agent-shell-permission-key (tool-call)
  "Return match key string for TOOL-CALL, or nil for user questions."
  (let* ((raw-input (map-elt tool-call :raw-input))
         (server (map-elt raw-input 'ServerName))
         (mcp-tool (map-elt raw-input 'ToolName))
         (cmd (or (and (stringp (map-elt raw-input 'CommandLine))
                       (map-elt raw-input 'CommandLine))
                  (agent-shell--raw-input-command raw-input)))
         (title (map-elt tool-call :title)))
    (unless (or (map-elt raw-input 'question)
                (map-elt raw-input 'questions))
      (cond
       ((and (stringp server) (stringp mcp-tool))
        (format "mcp:%s/%s" server mcp-tool))
       ((and (stringp cmd) (not (string-empty-p cmd)))
        cmd)
       ((and (stringp title) (not (string-empty-p title)))
        title)))))

(defun my/agent-shell-permission-responder (permission)
  "Auto-approve PERMISSION when its key matches a session or persisted rule."
  (when-let* ((key (my/agent-shell-permission-key (map-elt permission :tool-call)))
              (rules (append my/agent-shell-session-allow-rules
                             (my/agent-shell-load-allow-rules)))
              ((seq-some (lambda (re)
                           (and (stringp re)
                                (ignore-errors (string-match-p re key))))
                         rules))
              (choice (seq-find (lambda (opt)
                                  (equal (map-elt opt :kind) "allow_once"))
                                (map-elt permission :options))))
    (funcall (map-elt permission :respond) (map-elt choice :option-id))
    (message "Auto-allowed: %s" key)
    t))

(setq agent-shell-permission-responder-function
      #'my/agent-shell-permission-responder)

(defun my/agent-shell--allow-and-respond (tool-call tool-call-id client state persist)
  "Prompt for a regexp matching TOOL-CALL, record it, and approve."
  (let* ((shell-buffer (map-elt state :buffer))
         (key (my/agent-shell-permission-key tool-call))
         (allow-action (seq-find (lambda (a) (equal (map-elt a :kind) "allow_once"))
                                 (map-elt tool-call :permission-actions)))
         (default-re (concat "^" (regexp-quote key) "$"))
         (prompt (if persist "Persist allow regexp: " "Session allow regexp: "))
         (pattern (read-string prompt default-re)))
    (when (string-empty-p pattern)
      (user-error "Empty allow regexp"))
    (condition-case err
        (string-match-p pattern "")
      (invalid-regexp
       (user-error "Invalid regexp: %s" (error-message-string err))))
    (unless (string-match-p pattern key)
      (unless (y-or-n-p (format "Pattern %S does not match %S; save anyway? " pattern key))
        (user-error "Cancelled")))
    (if persist
        (progn
          (my/agent-shell-load-allow-rules)
          (unless (member pattern my/agent-shell-allow-rules)
            (setq my/agent-shell-allow-rules
                  (append my/agent-shell-allow-rules (list pattern)))
            (my/agent-shell-save-allow-rules)))
      (with-current-buffer shell-buffer
        (cl-pushnew pattern my/agent-shell-session-allow-rules :test #'equal)))
    (agent-shell--send-permission-response
     :client client
     :request-id (map-elt tool-call :permission-request-id)
     :option-id (map-elt allow-action :option-id)
     :state state
     :tool-call-id tool-call-id
     :message-text (format "Allowed (%s): %s"
                           (if persist "persisted" "session")
                           pattern))))

(defun my/agent-shell--augment-permission-dialog (orig-fn &rest args)
  "Add Session (!) and Persist (P) buttons to permission dialogs."
  (let* ((result (apply orig-fn args))
         (tool-call (plist-get args :tool-call))
         (tool-call-id (plist-get args :tool-call-id))
         (client (plist-get args :client))
         (state (plist-get args :state))
         (key (my/agent-shell-permission-key tool-call))
         (allow-action (seq-find (lambda (a) (equal (map-elt a :kind) "allow_once"))
                                 (map-elt tool-call :permission-actions)))
         (km-pos (next-single-property-change 0 'keymap result))
         (keymap (and km-pos (get-text-property km-pos 'keymap result))))
    (if (not (and key allow-action (keymapp keymap)
                  (string-match "\n\n\n╰─\\'" result)))
        result
      (let* ((insert-pos (match-beginning 0))
             (session-fn (lambda ()
                           (interactive)
                           (my/agent-shell--allow-and-respond
                            tool-call tool-call-id client state nil)))
             (persist-fn (lambda ()
                           (interactive)
                           (my/agent-shell--allow-and-respond
                            tool-call tool-call-id client state t)))
             (has-bang (lookup-key keymap (kbd "!")))
             (extra-buttons nil))
        (unless has-bang
          (define-key keymap (kbd "!") session-fn)
          (push (agent-shell--make-permission-button
                 :text "Session (!)"
                 :help "Edit regexp and allow for this session"
                 :action session-fn
                 :keymap keymap
                 :char "!"
                 :option "allow for this session"
                 :navigatable t)
                extra-buttons))
        (define-key keymap (kbd "P") persist-fn)
        (push (agent-shell--make-permission-button
               :text "Persist (P)"
               :help "Edit regexp and save to agent-shell-allow.eld"
               :action persist-fn
               :keymap keymap
               :char "P"
               :option "persist allow rule"
               :navigatable t)
              extra-buttons)
        (concat (substring result 0 insert-pos)
                " "
                (mapconcat #'identity (nreverse extra-buttons) " ")
                (substring result insert-pos))))))

(advice-add 'agent-shell--make-tool-call-permission-text
            :around #'my/agent-shell--augment-permission-dialog)

;;;; ============================================================
;;;; Session picker shortcuts, Codex listing, and missing CWD guard
;;;; ============================================================

(defvar my/agent-shell--in-prompt-select-session nil)

(defun my/agent-shell--insert-extra-directory-choices (choices)
  "Insert `my/agent-shell-extra-directories' after \"New shell\" in CHOICES."
  (if (not (and my/agent-shell--in-prompt-select-session
                my/agent-shell-extra-directories))
      choices
    (let ((extra (mapcar (lambda (entry)
                           (cons (format "New %s shell" (car entry))
                                 (cons :extra-dir (cdr entry))))
                         my/agent-shell-extra-directories)))
      (if (eq (cdar choices) :new-shell)
          (cons (car choices) (append extra (cdr choices)))
        (append extra choices)))))

(defun my/agent-shell--handle-extra-directory-choice (orig-fn &rest args)
  "Handle extra directory shortcuts and cross-directory session resume."
  (let* ((my/agent-shell--in-prompt-select-session t)
         (choice (apply orig-fn args)))
    (cond
     ((and (consp choice) (eq (car choice) :extra-dir))
      (let* ((config (map-elt (agent-shell--state) :agent-config))
             (dir (file-name-as-directory (expand-file-name (cdr choice))))
             (default-directory dir))
        (kill-buffer (map-elt (agent-shell--state) :buffer))
        (let ((shell-buffer (agent-shell--start
                             :config config
                             :session-strategy agent-shell-session-strategy
                             :new-session t
                             :no-focus t
                             :cwd dir)))
          (if agent-shell-prefer-viewport-interaction
              (agent-shell-viewport--show-buffer :shell-buffer shell-buffer)
            (agent-shell--display-buffer shell-buffer)))
        :other-shell))
     ((and (listp choice)
           (stringp (map-elt choice 'cwd))
           (file-directory-p (map-elt choice 'cwd)))
      (setq-local default-directory (file-name-as-directory (map-elt choice 'cwd)))
      choice)
     (t choice))))

;; Codex and Claude filter session/list strictly by cwd; omit cwd so all sessions appear.
(defvar my/agent-shell-list-all-sessions-agents '(codex claude-code)
  "Agent identifiers for which `agent-shell--list-sessions' omits :cwd.")

(defun my/agent-shell--list-all-sessions (args)
  "Drop :cwd from `agent-shell--list-sessions' ARGS for configured agents."
  (let ((state (plist-get args :state)))
    (if (memq (map-nested-elt state '(:agent-config :identifier))
              my/agent-shell-list-all-sessions-agents)
        (plist-put (copy-sequence args) :cwd nil)
      args)))

(defun my/agent-shell--prompt-dir-on-prefix (orig-fn &optional arg)
  "Prompt for a directory on `C-u agent-shell' or when the current CWD is gone."
  (let* ((prefix-p (and (eq this-command 'agent-shell)
                        (equal arg '(4))))
         (check-cwd-p (and (not prefix-p)
                           (not (equal arg '(16)))
                           (not (and (null arg)
                                     (derived-mode-p 'agent-shell-mode
                                                     'agent-shell-viewport-view-mode
                                                     'agent-shell-viewport-edit-mode)))))
         (cwd (when check-cwd-p
                (ignore-errors (agent-shell-cwd))))
         (missing-p (and check-cwd-p
                         (not (and (stringp cwd) (file-directory-p cwd))))))
    (if (or prefix-p missing-p)
        (let* ((default-directory (if (and (stringp default-directory)
                                           (file-directory-p default-directory))
                                      default-directory
                                    (expand-file-name "~/")))
               (prompt (if missing-p
                           "Directory missing; agent shell directory: "
                         "Agent shell directory: "))
               (dir (file-name-as-directory
                     (expand-file-name
                      (read-directory-name prompt default-directory nil t))))
               (project-current-directory-override dir)
               (agent-shell-cwd-function (lambda () dir)))
          (funcall orig-fn arg))
      (funcall orig-fn arg))))

(advice-add 'agent-shell
            :around #'my/agent-shell--prompt-dir-on-prefix)
(advice-add 'agent-shell--apply-session-choices
            :filter-return #'my/agent-shell--insert-extra-directory-choices)
(advice-add 'agent-shell--prompt-select-session
            :around #'my/agent-shell--handle-extra-directory-choice)
(advice-add 'agent-shell--list-sessions
            :filter-args #'my/agent-shell--list-all-sessions)

;;;; ============================================================
;;;; Persist temp shell transcripts outside /tmp/temp-XXXXXX
;;;; ============================================================

(defvar my/agent-shell-temp-transcript-dir
  (expand-file-name "agent-shell/temp/.agent-shell/transcripts"
                    user-emacs-directory)
  "Persistent transcript directory for `agent-shell-new-temp-shell' buffers.")

(defvar my/agent-shell--in-temp-shell nil)

(defun my/agent-shell--mark-temp-shell (orig-fn &rest args)
  "Bind `my/agent-shell--in-temp-shell' while creating a temp shell."
  (let ((my/agent-shell--in-temp-shell t))
    (apply orig-fn args)))

(defun my/agent-shell--transcript-file-path ()
  "Store temp shell transcripts persistently; use default path otherwise."
  (if my/agent-shell--in-temp-shell
      (expand-file-name (format-time-string "%F-%H-%M-%S.md")
                        my/agent-shell-temp-transcript-dir)
    (agent-shell--default-transcript-file-path)))

(setq agent-shell-transcript-file-path-function
      #'my/agent-shell--transcript-file-path)
(advice-add 'agent-shell-new-temp-shell
            :around #'my/agent-shell--mark-temp-shell)

;;;; ============================================================
;;;; Antigravity account quota indicator (`agy usage --json')
;;;; ============================================================

(defvar my/agent-shell-agy-quota-refresh-interval 120
  "Minimum seconds between automatic `agy usage' refreshes.")
(defvar my/agent-shell--agy-quota-buckets nil
  "Alist mapping bucket ID to (REMAINING-FRACTION . RESET-EPOCH).")
(defvar my/agent-shell--agy-quota-updated-at 0
  "Timestamp of the last completed `agy usage' fetch.")
(defvar my/agent-shell--agy-quota-process nil
  "Currently running `agy usage' process, if any.")

(defun my/agent-shell--agy-quota-parse (json-str)
  "Parse `agy usage --json' JSON-STR into an alist of (ID . (FRAC . RESET-EPOCH))."
  (let* ((data (json-parse-string json-str :object-type 'alist :array-type 'list))
         (groups (map-nested-elt data '(command data groups)))
         (buckets nil))
    (dolist (group groups)
      (dolist (b (map-elt group 'buckets))
        (when-let* ((id (map-elt b 'id))
                    (frac (map-elt b 'remaining_fraction))
                    ((numberp frac)))
          (let* ((reset-str (map-elt b 'reset_time))
                 (reset-epoch (when (and (stringp reset-str)
                                         (not (string-empty-p reset-str)))
                                (ignore-errors
                                  (float-time (parse-iso8601-time-string reset-str))))))
            (push (cons id (cons (float frac) reset-epoch)) buckets)))))
    (nreverse buckets)))

(defun my/agent-shell--agy-quota-fmt-reset (secs)
  "Format SECS countdown as XdYYh, XhYYm, or Xm."
  (when (and secs (> secs 0))
    (cond
     ((>= secs 86400) (format "%dd%02dh" (/ secs 86400) (/ (mod secs 86400) 3600)))
     ((>= secs 3600)  (format "%dh%02dm" (/ secs 3600) (/ (mod secs 3600) 60)))
     (t               (format "%dm" (/ secs 60))))))

(defun my/agent-shell--agy-quota-face (pct)
  "Return semantic face for remaining quota percentage PCT."
  (cond
   ((< pct 20) 'agent-shell-error)
   ((< pct 50) 'agent-shell-warning)
   (t 'agent-shell-success)))

(defun my/agent-shell--agy-quota-fmt-bucket (label entry window-secs)
  "Format one quota bucket ENTRY with LABEL and WINDOW-SECS.
Returns (TEXT . PCT) or nil."
  (when entry
    (let* ((frac (car entry))
           (reset-epoch (cdr entry))
           (pct (round (* frac 100.0)))
           (reset-secs (when reset-epoch
                         (max 0 (floor (- reset-epoch (float-time))))))
           (pct-fmt (if (and (eq agent-shell-header-style 'graphical)
                             (image-type-available-p 'svg))
                        "%d%%"
                      "%d%%%%"))
           (countdown (when (and reset-secs (> reset-secs 0)
                                 (< frac (/ (float reset-secs) window-secs)))
                        (my/agent-shell--agy-quota-fmt-reset reset-secs))))
      (cons (concat (propertize (concat label " ") 'face 'agent-shell-secondary)
                    (propertize (format pct-fmt pct)
                                'face (my/agent-shell--agy-quota-face pct))
                    (when countdown
                      (propertize (concat " " countdown)
                                  'face 'agent-shell-secondary)))
            pct))))

(defun my/agent-shell--agy-quota-fmt-provider (name id-5h id-wk)
  "Format provider NAME from bucket IDs ID-5H and ID-WK.
Returns (TEXT . MIN-PCT) or nil."
  (let* ((e5 (and id-5h (assoc-default id-5h my/agent-shell--agy-quota-buckets)))
         (ew (and id-wk (assoc-default id-wk my/agent-shell--agy-quota-buckets)))
         (show-5h (or (null ew) (> (round (* (car ew) 100.0)) 0)))
         (b5 (when show-5h (my/agent-shell--agy-quota-fmt-bucket "5h" e5 18000)))
         (bw (my/agent-shell--agy-quota-fmt-bucket "wk" ew 604800))
         (pcts (delq nil (list (cdr b5) (cdr bw)))))
    (when (or b5 bw)
      (cons (concat (propertize name 'face 'agent-shell-secondary)
                    (when b5 (concat " " (car b5)))
                    (when bw (concat " " (car bw))))
            (apply #'min pcts)))))

(defun my/agent-shell--agy-quota-indicator ()
  "Return a propertized Antigravity quota string for the header, or nil."
  (when my/agent-shell--agy-quota-buckets
    (let* ((groups (delq nil
                         (list (my/agent-shell--agy-quota-fmt-provider
                                "argon" nil "gemini-argon-wtu-weekly")
                               (my/agent-shell--agy-quota-fmt-provider
                                "gemini" "gemini-5h" "gemini-weekly")
                               (my/agent-shell--agy-quota-fmt-provider
                                "claude" "3p-5h" "3p-weekly")))))
      (when groups
        (let* ((min-pct (apply #'min (mapcar #'cdr groups)))
               (overall-face (cond ((< min-pct 20) 'agent-shell-error)
                                   ((< min-pct 50) 'agent-shell-warning)
                                   (t 'agent-shell-secondary)))
               (text (mapconcat #'car groups
                                (propertize " │ " 'face 'agent-shell-secondary))))
          ;; Set char 0's face so the SVG header picks up warning/error color.
          (put-text-property 0 1 'face overall-face text)
          text)))))

(defun my/agent-shell--agy-quota-refresh-buffers ()
  "Refresh headers in all live Antigravity `agent-shell' buffers."
  (dolist (buf (buffer-list))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (when (and (derived-mode-p 'agent-shell-mode)
                   (eq (map-nested-elt (agent-shell--state) '(:agent-config :identifier))
                       'antigravity))
          (agent-shell--update-header-and-mode-line))))))

(defun my/agent-shell-refresh-agy-quota (&optional force)
  "Asynchronously refresh Antigravity quota via `agy usage --json'.
With prefix argument FORCE, bypass the refresh cooldown."
  (interactive (list t))
  (when (and (not (process-live-p my/agent-shell--agy-quota-process))
             (or force
                 (>= (- (float-time) my/agent-shell--agy-quota-updated-at)
                     my/agent-shell-agy-quota-refresh-interval)))
    (let* ((cmd (or (car-safe agent-shell-antigravity-acp-command) "agy"))
           (out-buf (generate-new-buffer " *agy-usage-out*"))
           (err-buf (generate-new-buffer " *agy-usage-err*")))
      (setq my/agent-shell--agy-quota-process
            (make-process
             :name "agy-usage"
             :buffer out-buf
             :stderr err-buf
             :command (list cmd "usage" "--json")
             :connection-type 'pipe
             :noquery t
             :sentinel
             (lambda (proc _event)
               (unless (process-live-p proc)
                 (unwind-protect
                     (when (and (eq (process-status proc) 'exit)
                                (= (process-exit-status proc) 0)
                                (buffer-live-p out-buf))
                       (when-let* ((parsed (ignore-errors
                                             (my/agent-shell--agy-quota-parse
                                              (with-current-buffer out-buf
                                                (buffer-string))))))
                         (setq my/agent-shell--agy-quota-buckets parsed
                               my/agent-shell--agy-quota-updated-at (float-time))
                         (my/agent-shell--agy-quota-refresh-buffers)))
                   (setq my/agent-shell--agy-quota-process nil)
                   (when (buffer-live-p out-buf) (kill-buffer out-buf))
                   (when (buffer-live-p err-buf) (kill-buffer err-buf))))))))))

(defun my/agent-shell--add-agy-quota-to-header (orig-fn state &rest args)
  "Attach Antigravity quota to header model's :status when unset."
  (let ((model (apply orig-fn state args)))
    (when (and (null (map-elt model :status))
               (eq (map-nested-elt state '(:agent-config :identifier)) 'antigravity))
      (when-let* ((quota (my/agent-shell--agy-quota-indicator)))
        (map-put! model :status quota)))
    model))

(defun my/agent-shell--setup-agy-quota ()
  "Refresh Antigravity quota on shell start and after each turn."
  (when (eq (map-nested-elt (agent-shell--state) '(:agent-config :identifier))
            'antigravity)
    (my/agent-shell-refresh-agy-quota)
    (agent-shell-subscribe-to
     :shell-buffer (current-buffer)
     :event 'idle
     :on-event (lambda (_event)
                 (my/agent-shell-refresh-agy-quota)))))

(advice-add 'agent-shell--make-header-model
            :around #'my/agent-shell--add-agy-quota-to-header)
(add-hook 'agent-shell-mode-hook #'my/agent-shell--setup-agy-quota)

;;;; ============================================================
;;;; Live Antigravity subagent progress (tails brain transcript.jsonl)
;;;; ============================================================

(defcustom my/agent-shell-agy-brain-dir
  (expand-file-name "~/.gemini/antigravity-cli/brain")
  "Directory containing Antigravity conversation brain subdirectories."
  :type 'directory
  :group 'agent-shell)

(defcustom my/agent-shell-agy-subagent-poll-interval 2.0
  "Seconds between polls of active Antigravity subagent transcripts."
  :type 'number
  :group 'agent-shell)

(defvar-local my/agent-shell--agy-subagent-timer nil
  "Buffer-local timer polling live Antigravity subagent progress.")

(defvar-local my/agent-shell--agy-turn-start-time nil
  "Float epoch when the current busy turn started, or nil when idle.")

(defvar-local my/agent-shell--agy-subagent-cache nil
  "Hash table mapping subagent ID to ((MTIME . SIZE) . PARSED-STATUS).")

(defvar-local my/agent-shell--agy-subagent-lines nil
  "Cached list of propertized live subagent status lines for the prompt overlay.")

(defvar-local my/agent-shell--agy-task-scan-path nil
  "Path of the session `transcript.jsonl' last scanned for background tasks.")

(defvar-local my/agent-shell--agy-task-scan-pos 0
  "Byte offset in `my/agent-shell--agy-task-scan-path' already scanned.")

(defvar-local my/agent-shell--agy-tasks nil
  "Hash table mapping background task ID to status plist.")

(defvar-local my/agent-shell--agy-task-log-cache nil
  "Hash table mapping background task ID to ((MTIME . SIZE) . LAST-LINE).")

(defvar-local my/agent-shell--agy-task-lines nil
  "Cached propertized live background task lines for the prompt overlay.")

(defvar-local my/agent-shell--agy-subagent-subscribed nil
  "Non-nil once Antigravity live progress event subscriptions are installed.")

(defun my/agent-shell--agy-unquote-arg (value)
  "Unwrap a JSON-encoded string VALUE stored inside `transcript.jsonl' tool args."
  (when (stringp value)
    (let ((trimmed (string-trim value)))
      (if (and (>= (length trimmed) 2)
               (eq (aref trimmed 0) ?\")
               (eq (aref trimmed (1- (length trimmed))) ?\"))
          (or (ignore-errors (json-parse-string trimmed))
              (substring trimmed 1 -1))
        trimmed))))

(defun my/agent-shell--agy-thinking-heading (thinking)
  "Extract the last bold markdown heading from THINKING, or nil."
  (when (stringp thinking)
    (let ((pos 0)
          (last nil))
      (while (string-match "\\*\\*\\([^*\n]+\\)\\*\\*" thinking pos)
        (setq last (string-trim (match-string 1 thinking))
              pos (match-end 0)))
      last)))

(defun my/agent-shell--agy-format-tool-call (tool-call)
  "Return a short human-readable summary for a `transcript.jsonl' TOOL-CALL."
  (let* ((name (or (map-elt tool-call 'name) "tool"))
         (args (map-elt tool-call 'args))
         (summary (my/agent-shell--agy-unquote-arg (map-elt args 'toolSummary)))
         (path (my/agent-shell--agy-unquote-arg (map-elt args 'Path)))
         (query (my/agent-shell--agy-unquote-arg (map-elt args 'query)))
         (server (my/agent-shell--agy-unquote-arg (map-elt args 'ServerName)))
         (mcp-tool (my/agent-shell--agy-unquote-arg (map-elt args 'ToolName))))
    (cond
     ((and summary (not (string-empty-p summary))) summary)
     ((and path (not (string-empty-p path)))
      (format "%s %s" name (file-name-nondirectory (directory-file-name path))))
     ((and server mcp-tool) (format "%s/%s" server mcp-tool))
     ((and query (not (string-empty-p query))) (format "%s %s" name query))
     (t name))))

(defun my/agent-shell--agy-format-elapsed (secs)
  "Format elapsed SECS as Ns or XmYYs."
  (let ((n (max 0 (floor secs))))
    (if (>= n 60)
        (format "%dm%02ds" (/ n 60) (mod n 60))
      (format "%ds" n))))

(defun my/agent-shell--agy-read-tail-records (path &optional max-bytes)
  "Return the last few parsed JSONL objects from PATH (most recent first).
Reads only the trailing MAX-BYTES (default 64 KB, retrying up to 256 KB)."
  (let* ((size (file-attribute-size (file-attributes path)))
         (window (or max-bytes 65536))
         (start (max 0 (- size window)))
         (records nil))
    (when (> size 0)
      (with-temp-buffer
        (let ((coding-system-for-read 'utf-8-unix))
          (insert-file-contents path nil start size))
        (goto-char (point-max))
        (let ((limit 6))
          (while (and (> limit 0) (not (bobp)))
            (skip-chars-backward "\r\n")
            (let ((line-end (point)))
              (beginning-of-line)
              (let ((line (buffer-substring-no-properties (point) line-end)))
                (when (and (> (length line) 1) (eq (aref line 0) ?{))
                  (when-let* ((obj (ignore-errors
                                     (json-parse-string line
                                                        :object-type 'alist
                                                        :array-type 'list
                                                        :null-object nil
                                                        :false-object nil))))
                    (push obj records)
                    (setq limit (1- limit)))))
              (unless (bobp) (forward-char -1))))))
      (if (and (null records) (< window 262144) (> start 0))
          (my/agent-shell--agy-read-tail-records path 262144)
        (nreverse records)))))

(defun my/agent-shell--agy-parse-transcript-status (path)
  "Parse live status plist from subagent transcript PATH.
Returns `(:active BOOL :step INT :activity STRING)', or nil if unreadable."
  (when-let* ((records (my/agent-shell--agy-read-tail-records path)))
    (let* ((latest (car records))
           (type (map-elt latest 'type))
           (status (map-elt latest 'status))
           (step (or (map-elt latest 'step_index) 0))
           (tool-calls (map-elt latest 'tool_calls))
           (idle-p (and (equal type "PLANNER_RESPONSE")
                        (equal status "DONE")
                        (null tool-calls))))
      (if idle-p
          (list :active nil :step step :activity "done")
        (let* ((planner (if (equal type "PLANNER_RESPONSE")
                            latest
                          (seq-find (lambda (r) (equal (map-elt r 'type) "PLANNER_RESPONSE"))
                                    records)))
               (heading (and planner
                             (my/agent-shell--agy-thinking-heading
                              (map-elt planner 'thinking))))
               (activity
                (cond
                 ((and (equal type "PLANNER_RESPONSE") tool-calls)
                  (let* ((first (my/agent-shell--agy-format-tool-call (car tool-calls)))
                         (extra (1- (length tool-calls))))
                    (if (> extra 0)
                        (format "%s (+%d)" first extra)
                      first)))
                 (heading (format "thinking (%s)…" heading))
                 (t "thinking…"))))
          (list :active t :step step :activity activity))))))

(defun my/agent-shell--agy-read-subagent-descriptors (session-id)
  "Return alive subagent descriptor alists for SESSION-ID."
  (let ((dir (expand-file-name
              (format "%s/.system_generated/subagents" session-id)
              my/agent-shell-agy-brain-dir)))
    (when (file-directory-p dir)
      (delq nil
            (mapcar
             (lambda (file)
               (when-let* ((attrs (file-attributes file))
                           (data (ignore-errors
                                   (with-temp-buffer
                                     (insert-file-contents file)
                                     (json-parse-string (buffer-string)
                                                        :object-type 'alist
                                                        :array-type 'list
                                                        :null-object nil
                                                        :false-object nil))))
                           ((equal (map-elt data 'state) "SUBAGENT_STATE_ALIVE"))
                           (cid (map-elt data 'conversationId)))
                 (list (cons :id cid)
                       (cons :role (or (map-nested-elt data '(subagentDescriptor role))
                                       (map-nested-elt data '(subagentDescriptor typeName))
                                       "subagent"))
                       (cons :spawn-time (float-time (file-attribute-modification-time attrs))))))
             (directory-files dir t "\\.json\\'"))))))

(defun my/agent-shell--agy-active-subagent-entries ()
  "Return active subagent entry plists for the current Antigravity shell."
  (when-let* ((state (bound-and-true-p agent-shell--state))
              ((eq (map-nested-elt state '(:agent-config :identifier)) 'antigravity))
              (sid (map-nested-elt state '(:session :id)))
              (turn-start my/agent-shell--agy-turn-start-time))
    (unless (hash-table-p my/agent-shell--agy-subagent-cache)
      (setq my/agent-shell--agy-subagent-cache (make-hash-table :test #'equal)))
    (let ((cutoff (- turn-start 2.0))
          (now (float-time))
          (entries nil))
      (dolist (desc (my/agent-shell--agy-read-subagent-descriptors sid))
        (let* ((cid (map-elt desc :id))
               (role (map-elt desc :role))
               (spawn-time (map-elt desc :spawn-time))
               (tpath (expand-file-name
                       (format "%s/.system_generated/logs/transcript.jsonl" cid)
                       my/agent-shell-agy-brain-dir))
               (tattrs (file-attributes tpath)))
          (cond
           (tattrs
            (let* ((mtime (float-time (file-attribute-modification-time tattrs)))
                   (size (file-attribute-size tattrs))
                   (key (cons mtime size)))
              (when (>= mtime cutoff)
                (let* ((cached (gethash cid my/agent-shell--agy-subagent-cache))
                       (parsed (if (and cached (equal (car cached) key))
                                   (cdr cached)
                                 (let ((res (my/agent-shell--agy-parse-transcript-status tpath)))
                                   (puthash cid (cons key res) my/agent-shell--agy-subagent-cache)
                                   res))))
                  (when (plist-get parsed :active)
                    (push (list :id cid
                                :role role
                                :step (plist-get parsed :step)
                                :elapsed (- now (max spawn-time turn-start))
                                :activity (plist-get parsed :activity)
                                :transcript tpath)
                          entries))))))
           ((>= spawn-time cutoff)
            (push (list :id cid
                        :role role
                        :step 0
                        :elapsed (- now spawn-time)
                        :activity "starting…"
                        :transcript tpath)
                  entries)))))
      (nreverse entries))))

(defun my/agent-shell--agy-format-subagent-lines (entries width)
  "Format active subagent ENTRIES to fit WIDTH."
  (let ((help "Live Antigravity subagent progress (M-x my/agent-shell-open-subagent-transcript to view full log)"))
    (mapcar
     (lambda (entry)
       (let* ((tag "subagent")
              (meta (format "%s · step %d (%s) · %s"
                            (plist-get entry :role)
                            (plist-get entry :step)
                            (my/agent-shell--agy-format-elapsed (plist-get entry :elapsed))
                            (plist-get entry :activity)))
              (max-width (max 20 (- width (length tag) 2)))
              (clipped (truncate-string-to-width meta max-width nil nil "…")))
         (propertize
          (concat (propertize tag 'face 'agent-shell-section-heading)
                  "  "
                  (propertize clipped 'face 'agent-shell-secondary))
          'help-echo help)))
     entries)))

(defun my/agent-shell--agy-read-task-last-line (path)
  "Return the last non-empty ANSI-stripped line from background task log PATH."
  (when-let* ((attrs (file-attributes path))
              (size (file-attribute-size attrs))
              ((> size 0)))
    (let ((start (max 0 (- size 4096))))
      (with-temp-buffer
        (set-buffer-multibyte nil)
        (insert-file-contents-literally path nil start size)
        (when (> start 0)
          (goto-char (point-min))
          (while (and (not (eobp)) (= (logand (following-char) #xc0) #x80))
            (delete-char 1)))
        (let* ((decoded (decode-coding-string (buffer-string) 'utf-8-unix))
               (raw (ansi-color-filter-apply decoded))
               (normalized (replace-regexp-in-string "\r+" "\n" raw))
               (lines (split-string normalized "\n" t "[ \t]+")))
          (car (last lines)))))))

(defun my/agent-shell--agy-scan-tasks-transcript (session-id)
  "Incrementally scan SESSION-ID's `transcript.jsonl' for background tasks."
  (let ((path (expand-file-name
               (format "%s/.system_generated/logs/transcript.jsonl" session-id)
               my/agent-shell-agy-brain-dir)))
    (unless (equal path my/agent-shell--agy-task-scan-path)
      (setq my/agent-shell--agy-task-scan-path path
            my/agent-shell--agy-task-scan-pos 0
            my/agent-shell--agy-tasks (make-hash-table :test #'equal)
            my/agent-shell--agy-task-log-cache (make-hash-table :test #'equal)))
    (unless (hash-table-p my/agent-shell--agy-tasks)
      (setq my/agent-shell--agy-tasks (make-hash-table :test #'equal)))
    (unless (hash-table-p my/agent-shell--agy-task-log-cache)
      (setq my/agent-shell--agy-task-log-cache (make-hash-table :test #'equal)))
    (when-let* ((attrs (file-attributes path))
                (size (file-attribute-size attrs)))
      (when (< size my/agent-shell--agy-task-scan-pos)
        (setq my/agent-shell--agy-task-scan-pos 0)
        (clrhash my/agent-shell--agy-tasks)
        (clrhash my/agent-shell--agy-task-log-cache))
      (when (> size my/agent-shell--agy-task-scan-pos)
        (let ((tasks my/agent-shell--agy-tasks)
              (scan-pos my/agent-shell--agy-task-scan-pos)
              (new-pos nil))
          (with-temp-buffer
            (let ((coding-system-for-read 'utf-8-unix))
              (insert-file-contents path nil scan-pos size))
            (goto-char (point-max))
            (when (search-backward "\n" nil t)
              (let* ((nl-end (1+ (point)))
                     (incomplete-bytes
                      (length (encode-coding-string
                               (buffer-substring-no-properties nl-end (point-max))
                               'utf-8-unix))))
                (delete-region nl-end (point-max))
                (setq new-pos (- size incomplete-bytes)))
              (goto-char (point-min))
              (while (re-search-forward
                      "Tool is running as a background task with task id:\\|Task id \\\\\"\\|cancell?ed\\."
                      nil t)
                (let ((line (buffer-substring-no-properties
                             (line-beginning-position) (line-end-position))))
                  (forward-line 1)
                  (when-let* ((obj (ignore-errors
                                     (json-parse-string line
                                                        :object-type 'alist
                                                        :array-type 'list
                                                        :null-object nil
                                                        :false-object nil)))
                              (type (map-elt obj 'type))
                              (content (map-elt obj 'content))
                              ((stringp content)))
                    (cond
                     ((and (equal type "GENERIC")
                           (equal (map-elt obj 'status) "RUNNING")
                           (string-match
                            "^Tool is running as a background task with task id: \\([^\n]+\\)"
                            content))
                      (let* ((tid (string-trim (match-string 1 content)))
                             (desc (if (string-match "^Task Description: \\([^\n]+\\)" content)
                                       (string-trim (match-string 1 content))
                                     tid))
                             (log (if (string-match
                                       "^Task logs are available at: file://\\([^\n]+\\)"
                                       content)
                                      (string-trim (match-string 1 content))
                                    (expand-file-name
                                     (format "%s/.system_generated/tasks/%s.log"
                                             session-id
                                             (file-name-nondirectory tid))
                                     my/agent-shell-agy-brain-dir)))
                             (created (map-elt obj 'created_at))
                             (start-time
                              (or (and (stringp created)
                                       (ignore-errors
                                         (float-time (parse-iso8601-time-string created))))
                                  (float-time))))
                        (puthash tid
                                 (list :id tid
                                       :desc desc
                                       :log log
                                       :start-time start-time
                                       :active t)
                                 tasks)))
                     ((and (equal type "SYSTEM_MESSAGE")
                           (equal (map-elt obj 'source) "SYSTEM")
                           (string-match
                            "Task id \"\\([^\"]+\\)\" \\(finished\\|was cancell?ed\\|failed\\|timed out\\)"
                            content))
                      (when-let* ((tid (match-string 1 content))
                                  (task (gethash tid tasks)))
                        (puthash tid (plist-put (copy-sequence task) :active nil)
                                 tasks)))
                     ((and (equal type "GENERIC")
                           (string-match "^Task \"\\([^\"]+\\)\" cancell?ed\\." content))
                      (when-let* ((tid (match-string 1 content))
                                  (task (gethash tid tasks)))
                        (puthash tid (plist-put (copy-sequence task) :active nil)
                                 tasks)))))))))
          (when new-pos
            (setq my/agent-shell--agy-task-scan-pos new-pos)))))))

(defun my/agent-shell--agy-active-task-entries ()
  "Return active background task plists for the current Antigravity shell."
  (when-let* ((state (bound-and-true-p agent-shell--state))
              ((eq (map-nested-elt state '(:agent-config :identifier)) 'antigravity))
              (sid (map-nested-elt state '(:session :id)))
              (turn-start my/agent-shell--agy-turn-start-time))
    (my/agent-shell--agy-scan-tasks-transcript sid)
    (let ((cutoff (- turn-start 2.0))
          (now (float-time))
          (entries nil))
      (maphash
       (lambda (tid task)
         (when (plist-get task :active)
           (let* ((start-time (plist-get task :start-time))
                  (log (plist-get task :log))
                  (attrs (and log (file-attributes log)))
                  (log-mtime (and attrs
                                  (float-time (file-attribute-modification-time attrs)))))
             (when (or (>= start-time cutoff)
                       (and log-mtime (>= log-mtime cutoff)))
               (let* ((last-line
                       (when attrs
                         (let* ((key (cons log-mtime (file-attribute-size attrs)))
                                (cached (gethash tid my/agent-shell--agy-task-log-cache)))
                           (if (and cached (equal (car cached) key))
                               (cdr cached)
                             (let ((res (my/agent-shell--agy-read-task-last-line log)))
                               (puthash tid (cons key res) my/agent-shell--agy-task-log-cache)
                               res))))))
                 (push (list :id tid
                             :desc (plist-get task :desc)
                             :elapsed (- now start-time)
                             :last-line last-line
                             :log log
                             :start-time start-time)
                       entries))))))
       my/agent-shell--agy-tasks)
      (sort entries (lambda (a b)
                      (< (plist-get a :start-time)
                         (plist-get b :start-time)))))))

(defun my/agent-shell--agy-format-task-lines (entries width)
  "Format active background bash task ENTRIES to fit WIDTH."
  (let ((help "Live Antigravity background task (M-x my/agent-shell-open-task-log to view full log)"))
    (mapcar
     (lambda (entry)
       (let* ((tag "bg task")
              (max-width (max 20 (- width (length tag) 2)))
              (raw-desc (replace-regexp-in-string
                         "[ \t\n\r]+" " "
                         (string-trim (or (plist-get entry :desc) "command"))))
              (elapsed (my/agent-shell--agy-format-elapsed (plist-get entry :elapsed)))
              (last-line (plist-get entry :last-line))
              (meta (if (and last-line (not (string-empty-p last-line)))
                        (let ((desc-cap (max 24 (/ max-width 2))))
                          (format "%s (%s) · %s"
                                  (truncate-string-to-width raw-desc desc-cap nil nil "…")
                                  elapsed
                                  last-line))
                      (format "%s (%s)" raw-desc elapsed)))
              (clipped (truncate-string-to-width meta max-width nil nil "…")))
         (propertize
          (concat (propertize tag 'face 'agent-shell-section-heading)
                  "  "
                  (propertize clipped 'face 'agent-shell-secondary))
          'help-echo help)))
     entries)))

(defun my/agent-shell--agy-subagent-stop-polling ()
  "Stop live progress polling and clear live lines in the current buffer."
  (when (timerp my/agent-shell--agy-subagent-timer)
    (cancel-timer my/agent-shell--agy-subagent-timer))
  (setq my/agent-shell--agy-subagent-timer nil
        my/agent-shell--agy-turn-start-time nil
        my/agent-shell--agy-subagent-lines nil
        my/agent-shell--agy-task-lines nil)
  (my/agent-shell--update-prompt-overlay))

(defun my/agent-shell--agy-subagent-poll (buffer)
  "Poll active subagents and background tasks for BUFFER and update its overlay."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (if (not (and (derived-mode-p 'agent-shell-mode)
                    (bound-and-true-p shell-maker--busy)))
          (my/agent-shell--agy-subagent-stop-polling)
        (let* ((win (get-buffer-window buffer t))
               (width (if win (window-body-width win) 80))
               (sub-entries (my/agent-shell--agy-active-subagent-entries))
               (task-entries (my/agent-shell--agy-active-task-entries))
               (sub-lines (and sub-entries
                               (my/agent-shell--agy-format-subagent-lines sub-entries width)))
               (task-lines (and task-entries
                                (my/agent-shell--agy-format-task-lines task-entries width))))
          (setq my/agent-shell--agy-subagent-lines sub-lines
                my/agent-shell--agy-task-lines task-lines)
          (my/agent-shell--update-prompt-overlay))))))

(defun my/agent-shell--agy-subagent-start-polling (&optional initial-delay)
  "Start polling Antigravity subagent transcripts and background tasks."
  (unless my/agent-shell--agy-turn-start-time
    (setq my/agent-shell--agy-turn-start-time (float-time)))
  (unless (timerp my/agent-shell--agy-subagent-timer)
    (let ((buf (current-buffer))
          (interval (max 0.5 my/agent-shell-agy-subagent-poll-interval)))
      (setq my/agent-shell--agy-subagent-timer
            (run-at-time (or initial-delay interval)
                         interval
                         #'my/agent-shell--agy-subagent-poll
                         buf)))))

(defun my/agent-shell--agy-subagent-tool-p (tool-call)
  "Return non-nil if TOOL-CALL spawns or messages an Antigravity subagent."
  (let ((title (or (map-elt tool-call :title) ""))
        (raw (map-elt tool-call :raw-input)))
    (or (string-match-p "invoke_subagent\\|send_message" title)
        (and (listp raw)
             (or (map-elt raw 'TypeName)
                 (map-elt raw 'Recipient))))))

(defun my/agent-shell--agy-bg-task-tool-p (tool-call)
  "Return non-nil if TOOL-CALL runs or manages a shell command."
  (let ((title (or (map-elt tool-call :title) ""))
        (kind (map-elt tool-call :kind))
        (raw (map-elt tool-call :raw-input)))
    (or (equal kind "execute")
        (string-match-p "run_command\\|manage_task" title)
        (and (listp raw)
             (or (map-elt raw 'CommandLine)
                 (map-elt raw 'TaskId))))))

(defun my/agent-shell--agy-subagent-on-event (buffer event)
  "Handle `agent-shell' EVENT for Antigravity live progress tracking in BUFFER."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (pcase (map-elt event :event)
        ('input-submitted
         (setq my/agent-shell--agy-turn-start-time (float-time)
               my/agent-shell--agy-subagent-lines nil
               my/agent-shell--agy-task-lines nil)
         (when-let* ((sid (map-nested-elt (agent-shell--state) '(:session :id))))
           (when (or (file-directory-p
                      (expand-file-name
                       (format "%s/.system_generated/subagents" sid)
                       my/agent-shell-agy-brain-dir))
                     (file-directory-p
                      (expand-file-name
                       (format "%s/.system_generated/tasks" sid)
                       my/agent-shell-agy-brain-dir)))
             (my/agent-shell--agy-subagent-start-polling))))
        ('tool-call-update
         (let ((tool-call (map-nested-elt event '(:data :tool-call))))
           (when (or (my/agent-shell--agy-subagent-tool-p tool-call)
                     (my/agent-shell--agy-bg-task-tool-p tool-call))
             (my/agent-shell--agy-subagent-start-polling 0.5))))
        ((or 'turn-complete 'error 'clean-up)
         (my/agent-shell--agy-subagent-stop-polling))))))

(defun my/agent-shell--setup-agy-subagents ()
  "Subscribe to events in Antigravity shells to show live subagent progress."
  (when (and (not my/agent-shell--agy-subagent-subscribed)
             (eq (map-nested-elt (agent-shell--state) '(:agent-config :identifier))
                 'antigravity))
    (setq my/agent-shell--agy-subagent-subscribed t)
    (let ((buf (current-buffer)))
      (dolist (ev '(input-submitted tool-call-update turn-complete error clean-up))
        (agent-shell-subscribe-to
         :shell-buffer buf
         :event ev
         :on-event (lambda (event)
                     (my/agent-shell--agy-subagent-on-event buf event))))
      (add-hook 'kill-buffer-hook #'my/agent-shell--agy-subagent-stop-polling nil t))))

(defun my/agent-shell-open-subagent-transcript ()
  "Open a subagent's `transcript.jsonl' for the current Antigravity shell."
  (interactive)
  (unless (derived-mode-p 'agent-shell-mode)
    (user-error "Not in an agent-shell buffer"))
  (let* ((sid (or (map-nested-elt (agent-shell--state) '(:session :id))
                  (user-error "No session ID")))
         (descs (or (my/agent-shell--agy-read-subagent-descriptors sid)
                    (user-error "No subagents found for this session")))
         (choices (mapcar (lambda (d)
                            (cons (format "%s (%s)" (map-elt d :role)
                                          (substring (map-elt d :id) 0 8))
                                  (map-elt d :id)))
                          descs))
         (cid (if (= (length choices) 1)
                  (cdar choices)
                (cdr (assoc (completing-read "Subagent transcript: " choices nil t)
                            choices))))
         (path (expand-file-name
                (format "%s/.system_generated/logs/transcript.jsonl" cid)
                my/agent-shell-agy-brain-dir)))
    (unless (file-exists-p path)
      (user-error "Transcript not created yet: %s" path))
    (find-file-read-only-other-window path)))

(defun my/agent-shell-open-task-log ()
  "Open a background task's log file for the current Antigravity shell."
  (interactive)
  (unless (derived-mode-p 'agent-shell-mode)
    (user-error "Not in an agent-shell buffer"))
  (let* ((sid (or (map-nested-elt (agent-shell--state) '(:session :id))
                  (user-error "No session ID")))
         (_ (my/agent-shell--agy-scan-tasks-transcript sid))
         (tasks nil))
    (when (hash-table-p my/agent-shell--agy-tasks)
      (maphash (lambda (_ task) (push task tasks)) my/agent-shell--agy-tasks))
    (unless tasks
      (user-error "No background tasks found for this session"))
    (setq tasks
          (sort tasks
                (lambda (a b)
                  (let ((aa (plist-get a :active))
                        (ba (plist-get b :active)))
                    (if (eq (not (null aa)) (not (null ba)))
                        (> (plist-get a :start-time) (plist-get b :start-time))
                      aa)))))
    (let* ((choices
            (mapcar (lambda (task)
                      (let* ((short-id (file-name-nondirectory (plist-get task :id)))
                             (state (if (plist-get task :active) "running" "done"))
                             (desc (truncate-string-to-width
                                    (replace-regexp-in-string
                                     "[ \t\n\r]+" " "
                                     (string-trim (or (plist-get task :desc) "")))
                                    60 nil nil "…")))
                        (cons (format "[%s] %s — %s" state short-id desc) task)))
                    tasks))
           (chosen (if (= (length choices) 1)
                       (cdar choices)
                     (cdr (assoc (completing-read "Background task log: " choices nil t)
                                 choices))))
           (path (plist-get chosen :log)))
      (unless (and path (file-exists-p path))
        (user-error "Task log not found: %s" path))
      (find-file-read-only-other-window path)
      (when (plist-get chosen :active)
        (auto-revert-tail-mode 1)))))

(add-hook 'agent-shell-mode-hook #'my/agent-shell--setup-agy-subagents)

;; Attach to any already-open Antigravity shells (e.g. on hot-reload),
;; and kick off polling immediately if a turn is already in progress.
(dolist (buf (buffer-list))
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (when (and (derived-mode-p 'agent-shell-mode)
                 (eq (map-nested-elt (agent-shell--state)
                                     '(:agent-config :identifier))
                     'antigravity))
        (my/agent-shell--setup-agy-subagents)
        (when (bound-and-true-p shell-maker--busy)
          (my/agent-shell--agy-subagent-start-polling 0.1))))))

;;;; ============================================================
;;;; Unified inline overlay above live prompt (subagents + queue)
;;;; ============================================================

(defvar-local my/agent-shell--prompt-overlay nil
  "Overlay showing subagent progress and queued prompts above the live prompt.")

(defun my/agent-shell--format-queue-lines (pending width)
  "Return propertized preview lines for PENDING queued prompts fitting WIDTH."
  (let ((count (length pending))
        (help "Queued prompt (M-x agent-shell-prompt-queue-remove to remove, M-RET on empty prompt to steer last)"))
    (seq-map-indexed
     (lambda (prompt idx)
       (let* ((tag (if (= count 1)
                       "queued"
                     (format "queued %d/%d" (1+ idx) count)))
              (max-width (max 20 (- width (length tag) 2)))
              (raw-lines (split-string (string-trim (substring-no-properties prompt))
                                       "\n" t))
              (first (or (car raw-lines) ""))
              (multi (if (cdr raw-lines) " …" ""))
              (preview (truncate-string-to-width
                        (concat first multi) max-width nil nil "…")))
         (propertize
          (concat (propertize tag 'face 'agent-shell-warning)
                  "  "
                  (propertize preview 'face 'agent-shell-secondary))
          'help-echo help)))
     pending)))

(defun my/agent-shell--update-prompt-overlay (&rest _)
  "Create, update, or remove the inline overlay above the live prompt."
  (when (derived-mode-p 'agent-shell-mode)
    (save-restriction
      (widen)
      (let* ((win (get-buffer-window (current-buffer) t))
             (width (if win (window-body-width win) 80))
             (pending (and (bound-and-true-p agent-shell--state)
                           (map-elt agent-shell--state :pending-prompts)))
             (lines (append my/agent-shell--agy-subagent-lines
                            my/agent-shell--agy-task-lines
                            (when pending
                              (my/agent-shell--format-queue-lines pending width)))))
        (if (null lines)
            (when (overlayp my/agent-shell--prompt-overlay)
              (delete-overlay my/agent-shell--prompt-overlay)
              (setq my/agent-shell--prompt-overlay nil))
          (let* ((text (string-join lines "\n"))
                 (live-p (agent-shell--live-input-prompt-p comint-last-prompt))
                 (beg (if live-p (marker-position (car comint-last-prompt)) (point-max)))
                 (end (if live-p (marker-position (cdr comint-last-prompt)) (point-max)))
                 (prop (if live-p 'before-string 'after-string))
                 (rendered (if live-p (concat text "\n") (concat "\n" text)))
                 (ov my/agent-shell--prompt-overlay))
            (unless (and (overlayp ov)
                         (overlay-buffer ov)
                         (eq (overlay-get ov 'my/agent-shell-live-p) live-p)
                         (eql (overlay-start ov) beg)
                         (eql (overlay-end ov) end)
                         (equal (overlay-get ov prop) rendered))
              (when (overlayp ov)
                (delete-overlay ov))
              (setq ov (make-overlay beg end nil t (not live-p)))
              (overlay-put ov 'my/agent-shell-live-p live-p)
              (overlay-put ov 'priority -10)
              (overlay-put ov prop rendered)
              (setq my/agent-shell--prompt-overlay ov))))))))

(defun my/agent-shell--refresh-all-prompt-overlays (&rest _)
  "Refresh inline prompt overlays in all live `agent-shell' buffers."
  (dolist (buf (buffer-list))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (when (derived-mode-p 'agent-shell-mode)
          (my/agent-shell--update-prompt-overlay))))))

(advice-add 'agent-shell--prompt-queue-enqueue
            :after #'my/agent-shell--update-prompt-overlay)
(advice-add 'agent-shell--prompt-queue-process-next
            :after #'my/agent-shell--update-prompt-overlay)
(advice-add 'agent-shell-busy-submit-reroute-queue-to-steer
            :after #'my/agent-shell--update-prompt-overlay)
(advice-add 'agent-shell-prompt-queue-remove
            :after #'my/agent-shell--refresh-all-prompt-overlays)
(advice-add 'agent-shell--print-prompt
            :after #'my/agent-shell--update-prompt-overlay)
(add-hook 'shell-maker-finish-output-hook
          #'my/agent-shell--update-prompt-overlay)

;;;; ============================================================
;;;; Model + thought-level preset picker
;;;; ============================================================

(defvar my/agent-shell-presets nil
  "Alist of (LABEL . (MODEL-ID . THOUGHT-LEVEL)) for `my/agent-shell-set-preset'.")

;;;###autoload
(defun my/agent-shell-set-preset ()
  "Switch model and thought level from `my/agent-shell-presets'.
Places the first inactive preset at the top and sets it as the default
so pressing RET immediately switches away from the current preset."
  (interactive)
  (unless my/agent-shell-presets
    (user-error "No presets configured in `my/agent-shell-presets'"))
  (let* ((shell-buffer (or (agent-shell-shell-buffer :no-create t)
                           (user-error "No active agent-shell buffer")))
         (_ (unless (with-current-buffer shell-buffer
                      (agent-shell-initialized-p))
              (user-error "Shell not initialized yet: %s"
                          (buffer-name shell-buffer))))
         (cur-model (agent-shell-config-option-value
                     :shell-buffer shell-buffer :category "model"))
         (cur-thought (agent-shell-config-option-value
                       :shell-buffer shell-buffer :category "thought_level"))
         (preferred (seq-find (lambda (preset)
                                (not (and (equal (cadr preset) cur-model)
                                          (equal (cddr preset) cur-thought))))
                              my/agent-shell-presets))
         (ordered (if preferred
                      (cons preferred (remq preferred my/agent-shell-presets))
                    my/agent-shell-presets))
         (labels (mapcar #'car ordered))
         (default (car labels))
         (label (completing-read
                 (format-prompt "Preset" default)
                 (lambda (string pred action)
                   (if (eq action 'metadata)
                       '(metadata
                         (display-sort-function . identity)
                         (cycle-sort-function . identity))
                     (complete-with-action action labels string pred)))
                 nil t nil nil default))
         (preset (cdr (assoc label my/agent-shell-presets)))
         (model (car preset))
         (thought (cdr preset))
         (set-thought
          (lambda (_)
            (agent-shell-set-config-option-value
             :shell-buffer shell-buffer
             :category "thought_level"
             :value thought
             :on-success (lambda (_) (message "Switched to %s" label))
             :on-failure (lambda (err)
                           (message "Failed to set thought_level: %s"
                                    (or (map-nested-elt err '(:acp-error message))
                                        (map-elt err :acp-error))))))))
    (cond
     ((and (equal model cur-model) (equal thought cur-thought))
      (message "Already on %s" label))
     ((equal model cur-model)
      (funcall set-thought nil))
     (t
      (agent-shell-set-config-option-value
       :shell-buffer shell-buffer
       :category "model"
       :value model
       :on-success set-thought
       :on-failure (lambda (err)
                     (message "Failed to set model: %s"
                              (or (map-nested-elt err '(:acp-error message))
                                  (map-elt err :acp-error)))))))))

(provide 'my-agent-shell)
;;; my-agent-shell.el ends here
