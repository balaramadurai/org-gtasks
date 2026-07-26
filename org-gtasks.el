;;; org-gtasks.el --- Google Tasks integration for Org-mode -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Bala Ramadurai

;; Author: Bala Ramadurai <bala@balaramadurai.net>
;; Version: 0.1.0
;; Package-Requires: ((emacs "27.1") (org "9.0") (request "0.3.0") (aio "1.0"))
;; Keywords: convenience calendar org
;; URL: https://github.com/balaramadurai/org-gtasks

;; This file is not part of GNU Emacs.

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

;; org-gtasks provides bidirectional sync between Google Tasks and Org-mode.
;;
;; Features:
;; - Fetch Google Tasks into Org headings with full metadata
;; - Push Org heading changes back to Google Tasks
;; - Automatic state sync via `org-after-todo-state-change-hook'
;; - PARA-compatible file organization via list-to-file mappings
;; - Subtask support (parent/child relationships)
;;
;; Requirements:
;; - oauth2-auto and aio packages for authentication
;; - request.el for HTTP communication
;; - A Google Cloud project with Tasks API enabled
;;
;; Quick start:
;; 1. Set `org-gtasks-account' to your Google account email
;; 2. Ensure `oauth2-auto-google-client-id' and
;;    `oauth2-auto-google-client-secret' are configured
;; 3. Run `M-x org-gtasks-fetch-lists' to see available task lists
;; 4. Run `M-x org-gtasks-sync' to sync tasks

;;; Code:

(require 'org)
(require 'json)
(require 'request)
(require 'subr-x)
(require 'cl-lib)
(require 'aio)

;; Soft dependencies — loaded at runtime when auth is needed
(declare-function oauth2-auto-access-token "ext:oauth2-auto")
(defvar oauth2-auto-google-client-id)
(defvar oauth2-auto-google-client-secret)
(defvar oauth2-auto-additional-providers-alist)


;;; Customization

(defgroup org-gtasks nil
  "Google Tasks integration for Org-mode."
  :group 'org
  :prefix "org-gtasks-")

(defcustom org-gtasks-account nil
  "Google account email for OAuth2 authentication."
  :group 'org-gtasks
  :type '(choice (const nil) string))

(defcustom org-gtasks-default-file
  (expand-file-name "gtasks.org" org-directory)
  "Default Org file for tasks without a specific mapping."
  :group 'org-gtasks
  :type 'file)

(defcustom org-gtasks-list-file-alist nil
  "Alist mapping task list IDs to file and heading targets.
Each entry is (LIST-ID . (FILE . HEADING)) or (LIST-ID . FILE).
When HEADING is provided, tasks are inserted under that heading.
When only FILE is provided, tasks are inserted at the end of the file."
  :group 'org-gtasks
  :type '(alist :key-type string
                :value-type (choice file
                                    (cons file string))))

(defcustom org-gtasks-todo-state "TODO"
  "Org TODO keyword for tasks needing action."
  :group 'org-gtasks
  :type 'string)

(defcustom org-gtasks-done-state "DONE"
  "Org TODO keyword for completed tasks."
  :group 'org-gtasks
  :type 'string)

(defcustom org-gtasks-open-substates '("NEXT" "WAITING")
  "Open TODO states that should not be overwritten during pull sync.
If a task has one of these states locally and is still \"needsAction\"
on Google, the local state is preserved."
  :group 'org-gtasks
  :type '(repeat string))

(defcustom org-gtasks-sync-completed nil
  "Whether to pull completed tasks from Google.
When nil, only tasks with status \"needsAction\" are fetched."
  :group 'org-gtasks
  :type 'boolean)

(defcustom org-gtasks-handle-remote-deletion 'ask
  "How to handle tasks deleted from Google Tasks during pull.
When `ask', prompt for each deleted task.
When `archive', archive the Org heading.
When `delete', remove the Org heading entirely.
When `mark', set the heading to a CANCELLED state.
When nil, leave the heading as-is."
  :group 'org-gtasks
  :type '(choice (const :tag "Ask each time" ask)
                 (const :tag "Archive heading" archive)
                 (const :tag "Delete heading" delete)
                 (const :tag "Mark CANCELLED" mark)
                 (const :tag "Do nothing" nil)))

(defcustom org-gtasks-cancelled-state "CANCELLED"
  "Org TODO keyword for tasks deleted or cancelled remotely."
  :group 'org-gtasks
  :type 'string)


;;; Internal variables

(defvar org-gtasks--syncing nil
  "Non-nil when sync is in progress, to prevent feedback loops.")

(defvar org-gtasks--sync-in-progress nil
  "Non-nil when an async sync is running, to prevent concurrent syncs.")

(defconst org-gtasks--api-base "https://tasks.googleapis.com/tasks/v1"
  "Base URL for Google Tasks API v1.")

(defconst org-gtasks--scope "https://www.googleapis.com/auth/tasks"
  "OAuth2 scope for Google Tasks API.")


;;; OAuth2 authentication

(defun org-gtasks--ensure-provider ()
  "Register org-gtasks as an OAuth2 provider if not already present."
  (require 'oauth2-auto)
  (unless (assq 'org-gtasks (oauth2-auto-providers-alist))
    (add-to-list 'oauth2-auto-additional-providers-alist
                 `(org-gtasks
                   (authorize_url . "https://accounts.google.com/o/oauth2/auth")
                   (token_url . "https://oauth2.googleapis.com/token")
                   (scope . ,org-gtasks--scope)
                   (client_id . ,oauth2-auto-google-client-id)
                   (client_secret . ,oauth2-auto-google-client-secret)))))

;;; HTTP API layer

(defun org-gtasks--make-request (method url headers data params)
  "Return an aio promise for a single HTTP request.
Resolves to (STATUS . BODY) — STATUS is the HTTP code, BODY is parsed JSON."
  (let ((promise (aio-promise)))
    (request url
      :type method
      :headers headers
      :data data
      :params params
      :parser 'json-read
      :success (cl-function
                (lambda (&key data response &allow-other-keys)
                  (aio-resolve promise
                               (lambda ()
                                 (cons (request-response-status-code response) data)))))
      :error (cl-function
              (lambda (&key response &allow-other-keys)
                (aio-resolve promise
                             (lambda ()
                               (cons (or (request-response-status-code response) 0) nil))))))
    promise))

(aio-defun org-gtasks--api-request (method endpoint &optional data params)
  "Make an authenticated async API request.
METHOD, ENDPOINT, DATA, PARAMS same as before.  Returns parsed JSON."
  (unless org-gtasks-account
    (user-error "Set `org-gtasks-account' to your Google account email"))
  (org-gtasks--ensure-provider)
  (let* ((token (aio-await (oauth2-auto-access-token org-gtasks-account 'org-gtasks)))
         (url (concat org-gtasks--api-base endpoint))
         (headers `(("Authorization" . ,(format "Bearer %s" token))
                    ("Content-Type" . "application/json")))
         (body (when data (json-encode data)))
         (result (aio-await (org-gtasks--make-request method url headers body params)))
         (status (car result))
         (resp-body (cdr result)))
    (cond
     ((and status (>= status 200) (< status 300))
      resp-body)
     ((eq status 401)
      ;; Retry once — oauth2-auto should refresh on second call
      (let* ((new-token (aio-await (oauth2-auto-access-token org-gtasks-account 'org-gtasks)))
             (new-headers `(("Authorization" . ,(format "Bearer %s" new-token))
                            ("Content-Type" . "application/json")))
             (retry (aio-await (org-gtasks--make-request method url new-headers body params)))
             (retry-status (car retry))
             (retry-body (cdr retry)))
        (if (and retry-status (>= retry-status 200) (< retry-status 300))
            retry-body
          (error "Google Tasks API request failed after retry: %s %s → %s"
                 method endpoint retry-status))))
     (t
      (error "Google Tasks API request failed: %s %s → %s: %s"
             method endpoint status resp-body)))))

(aio-defun org-gtasks--fetch-task-lists ()
  "Fetch all task lists from Google Tasks API.
Returns a list of task list alists with keys `id', `title', etc."
  (let ((items nil)
        (page-token nil)
        (done nil))
    (while (not done)
      (let* ((params (append '(("maxResults" . "100"))
                             (when page-token `(("pageToken" . ,page-token)))))
             (response (aio-await (org-gtasks--api-request "GET" "/users/@me/lists" nil params))))
        (setq items (append items (append (alist-get 'items response) nil)))
        (setq page-token (alist-get 'nextPageToken response))
        (setq done (null page-token))))
    items))

(aio-defun org-gtasks--fetch-tasks (list-id)
  "Fetch all tasks from LIST-ID.
Returns a list of task alists.  Respects `org-gtasks-sync-completed'."
  (let ((items nil)
        (page-token nil)
        (done nil))
    (while (not done)
      (let* ((params (append `(("maxResults" . "100")
                               ("showCompleted" . ,(if org-gtasks-sync-completed "true" "false"))
                               ("showHidden" . ,(if org-gtasks-sync-completed "true" "false")))
                             (when page-token `(("pageToken" . ,page-token)))))
             (response (aio-await (org-gtasks--api-request
                                   "GET" (format "/lists/%s/tasks" list-id) nil params))))
        (setq items (append items (append (alist-get 'items response) nil)))
        (setq page-token (alist-get 'nextPageToken response))
        (setq done (null page-token))))
    items))

(aio-defun org-gtasks--create-task (list-id data &optional parent-id)
  "Create a new task in LIST-ID with DATA alist.
Optional PARENT-ID makes this a subtask."
  (let ((params (when parent-id `(("parent" . ,parent-id)))))
    (aio-await (org-gtasks--api-request "POST"
                                        (format "/lists/%s/tasks" list-id)
                                        data params))))

(aio-defun org-gtasks--update-task (list-id task-id data)
  "Update task TASK-ID in LIST-ID with DATA alist."
  (aio-await (org-gtasks--api-request "PATCH"
                                      (format "/lists/%s/tasks/%s" list-id task-id)
                                      data)))

(aio-defun org-gtasks--delete-task (list-id task-id)
  "Delete task TASK-ID from LIST-ID."
  (aio-await (org-gtasks--api-request "DELETE"
                                      (format "/lists/%s/tasks/%s" list-id task-id))))


;;; Conversion functions

(defun org-gtasks--status-to-todo (status)
  "Convert Google Tasks STATUS string to Org TODO keyword."
  (pcase status
    ("needsAction" org-gtasks-todo-state)
    ("completed" org-gtasks-done-state)
    (_ org-gtasks-todo-state)))

(defun org-gtasks--todo-to-status (todo-keyword)
  "Convert Org TODO-KEYWORD to Google Tasks status string."
  (if (or (string= todo-keyword org-gtasks-done-state)
          (member todo-keyword org-done-keywords))
      "completed"
    "needsAction"))

(defun org-gtasks--parse-rfc3339 (timestamp)
  "Parse RFC 3339 TIMESTAMP string to Emacs internal time.
Returns nil if TIMESTAMP is nil or empty."
  (when (and timestamp (not (string-empty-p timestamp)))
    (date-to-time timestamp)))

(defun org-gtasks--format-rfc3339 (time)
  "Format Emacs TIME as RFC 3339 string."
  (format-time-string "%Y-%m-%dT%H:%M:%S.000Z" time t))

(defun org-gtasks--format-deadline (due-str)
  "Convert Google Tasks DUE-STR (RFC 3339) to Org DEADLINE string.
Google Tasks stores due dates as T00:00:00.000Z (date-only in UTC).
We extract the date portion directly to avoid timezone offset errors.
Returns nil if DUE-STR is nil or empty."
  (when (and due-str (not (string-empty-p due-str))
             (string-match "\\`\\([0-9]\\{4\\}-[0-9]\\{2\\}-[0-9]\\{2\\}\\)" due-str))
    (let* ((date-str (match-string 1 due-str))
           (parts (mapcar #'string-to-number (split-string date-str "-")))
           (day-name (calendar-day-name
                      (list (nth 1 parts) (nth 2 parts) (nth 0 parts))
                      t)))
      (format "<%s %s>" date-str day-name))))

(defun org-gtasks--deadline-to-rfc3339 ()
  "Extract DEADLINE or SCHEDULED from Org heading at point as RFC 3339 date.
DEADLINE takes priority; SCHEDULED is used as fallback.
Google Tasks only supports date-only due dates (no time component).
Returns nil if neither DEADLINE nor SCHEDULED is set."
  (let ((timestamp (or (org-entry-get nil "DEADLINE")
                       (org-entry-get nil "SCHEDULED"))))
    (when (and timestamp
               (string-match "\\([0-9]\\{4\\}-[0-9]\\{2\\}-[0-9]\\{2\\}\\)" timestamp))
      (concat (match-string 1 timestamp) "T00:00:00.000Z"))))

(defun org-gtasks--format-links (links)
  "Format Google Tasks LINKS array as Org links.
Each link has `type', `description', and `link' fields."
  (when (and links (> (length links) 0))
    (mapconcat
     (lambda (l)
       (let ((url (alist-get 'link l))
             (desc (alist-get 'description l))
             (type (alist-get 'type l)))
         (if (and desc (not (string-empty-p desc)))
             (format "- [[%s][%s]]" url desc)
           (format "- [[%s][%s link]]" url (or type "")))))
     (append links nil)  ; convert vector to list
     "\n")))

(defun org-gtasks--task-to-org (task list-id list-title &optional level)
  "Convert Google Tasks TASK alist to an Org heading string.
LIST-ID and LIST-TITLE provide context.
LEVEL is the heading depth (default 2)."
  (let* ((level (or level 2))
         (stars (make-string level ?*))
         (id (alist-get 'id task))
         (title (or (alist-get 'title task) "Untitled"))
         (status (alist-get 'status task))
         (todo (org-gtasks--status-to-todo status))
         (notes (alist-get 'notes task))
         (due (alist-get 'due task))
         (updated (alist-get 'updated task))
         (etag (alist-get 'etag task))
         (parent (alist-get 'parent task))
         (web-link (alist-get 'webViewLink task))
         (links (alist-get 'links task))
         (deadline (org-gtasks--format-deadline due))
         (props (list (cons "GTASK_ID" id)
                      (cons "GTASK_LIST_ID" list-id)
                      (cons "GTASK_LIST" list-title)
                      (cons "GTASK_STATUS" status)
                      (cons "GTASK_UPDATED" (or updated ""))
                      (cons "GTASK_ETAG" (or etag "")))))
    (when web-link
      (push (cons "GTASK_URL" web-link) props))
    (when parent
      (push (cons "GTASK_PARENT" parent) props))
    (concat stars " " todo " " title "\n"
            (when deadline
              (concat (make-string (1+ level) ?\s) "DEADLINE: " deadline "\n"))
            ":PROPERTIES:\n"
            (mapconcat (lambda (p)
                         (format ":%s: %s" (car p) (cdr p)))
                       (nreverse props)
                       "\n")
            "\n:END:\n"
            (let ((body-parts nil))
              (when (and notes (not (string-empty-p notes)))
                (push notes body-parts))
              (let ((formatted-links (org-gtasks--format-links links)))
                (when formatted-links
                  (push formatted-links body-parts)))
              (when body-parts
                (concat (mapconcat #'identity (nreverse body-parts) "\n") "\n"))))))

(defun org-gtasks--org-to-task-data ()
  "Extract Google Tasks API data from Org heading at point.
Returns an alist suitable for POST/PATCH requests."
  (let* ((title (org-get-heading t t t t))
         (todo (org-get-todo-state))
         (status (if todo (org-gtasks--todo-to-status todo) "needsAction"))
         (notes (org-gtasks--get-body-text))
         (due (org-gtasks--deadline-to-rfc3339))
         (data `((title . ,title)
                 (status . ,status))))
    (when notes
      (push `(notes . ,notes) data))
    (when due
      (push `(due . ,due) data))
    (when (string= status "completed")
      (push `(completed . ,(org-gtasks--format-rfc3339 (current-time))) data))
    data))

(defun org-gtasks--content-hash (data)
  "Compute a stable hash of pushable fields in task DATA alist.
Covers title, status, notes, due — excludes `completed' which always
carries the current timestamp and would invalidate the hash every call."
  (md5 (format "%S" (mapcar (lambda (k) (cons k (alist-get k data)))
                             '(title status notes due)))))

(defun org-gtasks--get-body-text ()
  "Get the body text of the Org heading at point.
Excludes the property drawer, planning lines, and child headings."
  (save-excursion
    (org-back-to-heading t)
    (let ((heading-end (save-excursion (org-end-of-subtree t t) (point))))
      ;; Move past the heading line
      (forward-line 1)
      (when (< (point) heading-end)
        ;; Skip planning lines (DEADLINE, SCHEDULED, CLOSED)
        (when (looking-at org-planning-line-re)
          (forward-line 1))
        ;; Skip property drawer
        (when (looking-at org-property-drawer-re)
          (goto-char (match-end 0))
          (when (looking-at "\n") (forward-char 1)))
        (let* ((body-start (point))
               ;; Stop at first child heading or end of subtree
               (body-end (if (re-search-forward "^\\*+ " heading-end t)
                             (line-beginning-position)
                           heading-end))
               (text (string-trim
                      (buffer-substring-no-properties body-start body-end))))
          (unless (string-empty-p text) text))))))


;;; File/heading management

(defun org-gtasks--get-list-file (list-id)
  "Resolve the Org file for LIST-ID from `org-gtasks-list-file-alist'.
Falls back to `org-gtasks-default-file'."
  (let ((entry (assoc list-id org-gtasks-list-file-alist)))
    (cond
     ((and entry (consp (cdr entry)))
      (car (cdr entry)))
     ((and entry (stringp (cdr entry)))
      (cdr entry))
     (t org-gtasks-default-file))))

(defun org-gtasks--get-list-heading (list-id)
  "Resolve the target heading for LIST-ID from `org-gtasks-list-file-alist'.
Returns nil if no heading is configured."
  (let ((entry (assoc list-id org-gtasks-list-file-alist)))
    (when (and entry (consp (cdr entry)))
      (cdr (cdr entry)))))

(defun org-gtasks--find-or-create-list-heading (list-id list-title)
  "Find or create the heading for LIST-ID with LIST-TITLE.
Returns a marker to the heading position."
  (let ((file (org-gtasks--get-list-file list-id))
        (heading (or (org-gtasks--get-list-heading list-id) list-title)))
    (with-current-buffer (find-file-noselect file)
      (org-with-wide-buffer
       (goto-char (point-min))
       (if (re-search-forward
            (format org-complex-heading-regexp-format (regexp-quote heading))
            nil t)
           (point-marker)
         ;; Create heading at end of file
         (goto-char (point-max))
         (unless (bolp) (insert "\n"))
         (insert "* " heading "\n")
         (forward-line -1)
         (point-marker))))))

(defun org-gtasks--search-file-for-task (file task-id)
  "Search FILE for a heading with GTASK_ID matching TASK-ID.
Returns a marker or nil."
  (when (file-exists-p file)
    (with-current-buffer (find-file-noselect file)
      (org-with-wide-buffer
       (goto-char (point-min))
       (let ((found nil))
         (while (and (not found)
                     (re-search-forward ":GTASK_ID:" nil t))
           (when (string= (string-trim (or (org-entry-get nil "GTASK_ID") ""))
                           task-id)
             (setq found (point-marker))))
         found)))))

(defun org-gtasks--find-task-heading (list-id task-id)
  "Find the Org heading for TASK-ID.
Searches the mapped file for LIST-ID first, then falls back to
all `org-agenda-files' (including archive files) to find tasks
that may have been refiled or archived."
  ;; First: check the primary file for this list
  (let ((primary-file (org-gtasks--get-list-file list-id)))
    (or (org-gtasks--search-file-for-task primary-file task-id)
        ;; Fallback: search all org-agenda-files
        (cl-some (lambda (file)
                   (unless (string= (expand-file-name file)
                                    (expand-file-name primary-file))
                     (org-gtasks--search-file-for-task file task-id)))
                 (org-agenda-files t)))))

(defun org-gtasks--task-exists-p (list-id task-id)
  "Return non-nil if a task with TASK-ID exists in LIST-ID's file."
  (not (null (org-gtasks--find-task-heading list-id task-id))))


;;; Pull sync (Google → Org)

(defun org-gtasks--update-task-entry (task list-id list-title)
  "Update an existing Org heading from Google TASK data.
LIST-ID and LIST-TITLE provide context."
  (let* ((task-id (alist-get 'id task))
         (marker (org-gtasks--find-task-heading list-id task-id)))
    (when marker
      (with-current-buffer (marker-buffer marker)
        (org-with-wide-buffer
         (goto-char marker)
         (org-back-to-heading t)
         ;; Check if update is needed
         (let* ((local-updated (org-entry-get nil "GTASK_UPDATED"))
                (remote-updated (alist-get 'updated task)))
           (when (or (null local-updated)
                     (string< local-updated remote-updated))
             (let ((local-todo (org-get-todo-state))
                   (remote-status (alist-get 'status task))
                   (remote-todo (org-gtasks--status-to-todo
                                 (alist-get 'status task)))
                   (title (or (alist-get 'title task) "Untitled"))
                   (notes (alist-get 'notes task))
                   (due (alist-get 'due task))
                   (etag (alist-get 'etag task)))
               ;; Update title
               (org-edit-headline title)
               ;; Update TODO state (respect open substates)
               (unless (and (member local-todo org-gtasks-open-substates)
                            (string= remote-status "needsAction"))
                 (let ((org-gtasks--syncing t))
                   (org-todo remote-todo)))
               ;; Update DEADLINE
               (if due
                   (org-deadline nil (org-gtasks--format-deadline due))
                 (org-deadline '(4))) ; remove deadline
               ;; Update properties
               (org-entry-put nil "GTASK_STATUS" remote-status)
               (org-entry-put nil "GTASK_UPDATED" (or remote-updated ""))
               (org-entry-put nil "GTASK_ETAG" (or etag ""))
               (let ((web-link (alist-get 'webViewLink task)))
                 (when web-link
                   (org-entry-put nil "GTASK_URL" web-link)))
               ;; Update body text (notes + links)
               (let* ((links (alist-get 'links task))
                      (formatted-links (org-gtasks--format-links links))
                      (body-parts nil))
                 (when (and notes (not (string-empty-p notes)))
                   (push notes body-parts))
                 (when formatted-links
                   (push formatted-links body-parts))
                 (when body-parts
                   (org-gtasks--replace-body-text
                    (mapconcat #'identity (nreverse body-parts) "\n"))))
               ;; Snapshot content hash so push-all skips this task if unchanged
               (org-entry-put nil "GTASK_CONTENT_HASH"
                              (org-gtasks--content-hash
                               (org-gtasks--org-to-task-data)))))))))))

(defun org-gtasks--replace-body-text (new-text)
  "Replace the body text of the Org heading at point with NEW-TEXT."
  (save-excursion
    (org-back-to-heading t)
    (let* ((element (org-element-at-point))
           (contents-begin (org-element-property :contents-begin element))
           (contents-end (org-element-property :contents-end element))
           (end (org-entry-end-position)))
      (when contents-begin
        ;; Find where body text starts (after property drawer and planning)
        (goto-char contents-begin)
        ;; Skip planning lines
        (when (looking-at org-planning-line-re)
          (forward-line 1))
        ;; Skip property drawer
        (when (looking-at org-property-drawer-re)
          (goto-char (match-end 0))
          (when (looking-at "\n") (forward-char 1)))
        (let ((body-start (point))
              (body-end (or contents-end end)))
          ;; Delete existing body
          (delete-region body-start body-end)
          ;; Insert new body
          (goto-char body-start)
          (insert new-text "\n"))))))

(defun org-gtasks--insert-task (task list-id list-title &optional parent-marker)
  "Insert a new Org heading for Google TASK.
LIST-ID and LIST-TITLE provide context.
Optional PARENT-MARKER inserts as child of that heading."
  (let* ((level (if parent-marker 3 2))
         (org-text (org-gtasks--task-to-org task list-id list-title level))
         (task-id (alist-get 'id task)))
    (if parent-marker
        ;; Insert as subtask
        (with-current-buffer (marker-buffer parent-marker)
          (org-with-wide-buffer
           (goto-char parent-marker)
           (org-end-of-subtree t t)
           (insert org-text)))
      ;; Insert under list heading
      (let ((list-marker (org-gtasks--find-or-create-list-heading
                          list-id list-title)))
        (with-current-buffer (marker-buffer list-marker)
          (org-with-wide-buffer
           (goto-char list-marker)
           (org-end-of-subtree t t)
           (insert org-text)))))
    ;; Snapshot content hash so push-all skips this task if unchanged after pull
    (let ((new-marker (org-gtasks--find-task-heading list-id task-id)))
      (when new-marker
        (with-current-buffer (marker-buffer new-marker)
          (org-with-wide-buffer
           (goto-char new-marker)
           (org-back-to-heading t)
           (org-entry-put nil "GTASK_CONTENT_HASH"
                          (org-gtasks--content-hash
                           (org-gtasks--org-to-task-data)))))))))

(defun org-gtasks--collect-ids-in-file (file list-id)
  "Collect GTASK_IDs matching LIST-ID in FILE."
  (let ((ids nil))
    (when (file-exists-p file)
      (with-current-buffer (find-file-noselect file)
        (org-with-wide-buffer
         (goto-char (point-min))
         (while (re-search-forward ":GTASK_ID:" nil t)
           (let ((id (string-trim (or (org-entry-get nil "GTASK_ID") "")))
                 (lid (string-trim (or (org-entry-get nil "GTASK_LIST_ID") ""))))
             (when (and (not (string-empty-p id))
                        (string= lid list-id))
               (push id ids)))
           (org-end-of-subtree t t)))))
    ids))

(defun org-gtasks--collect-local-task-ids (list-id)
  "Collect all GTASK_IDs for LIST-ID across mapped file and agenda files.
Searches the primary file first, then all `org-agenda-files' (including
archives) so that refiled/archived tasks are not falsely flagged as deleted."
  (let* ((primary-file (expand-file-name (org-gtasks--get-list-file list-id)))
         (ids (org-gtasks--collect-ids-in-file primary-file list-id)))
    ;; Also search agenda files
    (dolist (file (org-agenda-files t))
      (unless (string= (expand-file-name file) primary-file)
        (setq ids (append ids (org-gtasks--collect-ids-in-file file list-id)))))
    (delete-dups ids)))

(defun org-gtasks--handle-deleted-task (list-id task-id)
  "Handle a task that was deleted from Google Tasks.
LIST-ID and TASK-ID identify the local Org heading."
  (let ((marker (org-gtasks--find-task-heading list-id task-id)))
    (when marker
      (with-current-buffer (marker-buffer marker)
        (org-with-wide-buffer
         (goto-char marker)
         (org-back-to-heading t)
         (let* ((title (org-get-heading t t t t))
                (action org-gtasks-handle-remote-deletion)
                (action (if (eq action 'ask)
                            (intern (completing-read
                                     (format "\"%s\" deleted from Google. Action: " title)
                                     '("archive" "delete" "mark" "nil")
                                     nil t nil nil "archive"))
                          action)))
           (pcase action
             ('archive
              (org-archive-subtree)
              (message "org-gtasks: archived \"%s\"" title))
             ('delete
              (org-cut-subtree)
              (message "org-gtasks: removed \"%s\"" title))
             ('mark
              (let ((org-gtasks--syncing t))
                (org-todo org-gtasks-cancelled-state))
              (org-entry-delete nil "GTASK_ID")
              (org-entry-delete nil "GTASK_LIST_ID")
              (message "org-gtasks: marked cancelled \"%s\"" title))
             ('nil nil))))))))

(aio-defun org-gtasks--pull-list (list-id list-title)
  "Pull all tasks from LIST-ID (LIST-TITLE) into Org."
  (message "org-gtasks: pulling tasks from \"%s\"..." list-title)
  (let* ((tasks (aio-await (org-gtasks--fetch-tasks list-id)))
         (remote-ids (mapcar (lambda (tk) (alist-get 'id tk)) tasks))
         (local-ids (org-gtasks--collect-local-task-ids list-id))
         (deleted-ids (cl-set-difference local-ids remote-ids :test #'string=))
         (new-count 0)
         (updated-count 0)
         (deleted-count 0)
         (root-tasks (cl-remove-if (lambda (tk) (alist-get 'parent tk)) tasks))
         (sub-tasks (cl-remove-if-not (lambda (tk) (alist-get 'parent tk)) tasks)))
    (dolist (task root-tasks)
      (let ((task-id (alist-get 'id task)))
        (if (org-gtasks--task-exists-p list-id task-id)
            (progn (org-gtasks--update-task-entry task list-id list-title)
                   (cl-incf updated-count))
          (org-gtasks--insert-task task list-id list-title)
          (cl-incf new-count))))
    (dolist (task sub-tasks)
      (let ((task-id (alist-get 'id task))
            (parent-id (alist-get 'parent task)))
        (if (org-gtasks--task-exists-p list-id task-id)
            (progn (org-gtasks--update-task-entry task list-id list-title)
                   (cl-incf updated-count))
          (let ((parent-marker (org-gtasks--find-task-heading list-id parent-id)))
            (org-gtasks--insert-task task list-id list-title parent-marker)
            (cl-incf new-count)))))
    (when (and deleted-ids org-gtasks-handle-remote-deletion)
      (dolist (task-id deleted-ids)
        (org-gtasks--handle-deleted-task list-id task-id)
        (cl-incf deleted-count)))
    (let ((file (org-gtasks--get-list-file list-id)))
      (when (get-file-buffer file)
        (with-current-buffer (get-file-buffer file)
          (save-buffer))))
    (message "org-gtasks: \"%s\" — %d new, %d updated, %d deleted"
             list-title new-count updated-count deleted-count)))


;;; Push sync (Org → Google)

(defun org-gtasks--infer-list-id ()
  "Infer the Google Tasks list ID for the heading at point.
Checks GTASK_LIST_ID property, then walks up to parent headings,
then checks `org-gtasks-list-file-alist' by current file."
  (or (org-entry-get nil "GTASK_LIST_ID")
      ;; Check parent headings
      (save-excursion
        (let ((found nil))
          (while (and (not found) (org-up-heading-safe))
            (setq found (org-entry-get nil "GTASK_LIST_ID")))
          found))
      ;; Match by file
      (let ((file (buffer-file-name)))
        (when file
          (car (cl-find-if
                (lambda (entry)
                  (let ((f (if (consp (cdr entry)) (cadr entry) (cdr entry))))
                    (string= (expand-file-name f) (expand-file-name file))))
                org-gtasks-list-file-alist))))))

(defun org-gtasks--infer-parent-id ()
  "Infer parent task ID from Org hierarchy.
If the parent heading has a GTASK_ID, use it.
Returns nil if at top level or parent has no GTASK_ID.
Google Tasks only supports one level of nesting."
  (or (org-entry-get nil "GTASK_PARENT")
      (save-excursion
        (when (org-up-heading-safe)
          (let ((parent-gtask-id (org-entry-get nil "GTASK_ID"))
                (parent-parent (org-entry-get nil "GTASK_PARENT")))
            ;; Only allow one level of nesting
            (when (and parent-gtask-id (not parent-parent))
              parent-gtask-id))))))

(aio-defun org-gtasks--push-single-task (list-id)
  "Push the Org heading at point as a single task to LIST-ID.
Creates a new task if no GTASK_ID property exists,
otherwise updates the existing task.
Returns the GTASK_ID of the pushed task."
  (let* ((task-id (org-entry-get nil "GTASK_ID"))
         (data (org-gtasks--org-to-task-data)))
    (if task-id
        (let ((result (aio-await (org-gtasks--update-task list-id task-id data))))
          (org-entry-put nil "GTASK_UPDATED" (or (alist-get 'updated result) ""))
          (org-entry-put nil "GTASK_ETAG" (or (alist-get 'etag result) ""))
          (org-entry-put nil "GTASK_STATUS" (or (alist-get 'status result) ""))
          (message "org-gtasks: updated task \"%s\"" (alist-get 'title data))
          task-id)
      (let* ((parent-id (org-gtasks--infer-parent-id))
             (result (aio-await (org-gtasks--create-task list-id data parent-id))))
        (org-entry-put nil "GTASK_ID" (alist-get 'id result))
        (org-entry-put nil "GTASK_LIST_ID" list-id)
        (org-entry-put nil "GTASK_UPDATED" (or (alist-get 'updated result) ""))
        (org-entry-put nil "GTASK_ETAG" (or (alist-get 'etag result) ""))
        (org-entry-put nil "GTASK_STATUS" (or (alist-get 'status result) ""))
        (when parent-id
          (org-entry-put nil "GTASK_PARENT" parent-id))
        (when (and parent-id
                   (save-excursion
                     (org-up-heading-safe)
                     (org-entry-get nil "GTASK_LIST")))
          (org-entry-put nil "GTASK_LIST"
                         (save-excursion
                           (org-up-heading-safe)
                           (org-entry-get nil "GTASK_LIST"))))
        (message "org-gtasks: created task \"%s\"%s"
                 (alist-get 'title data)
                 (if parent-id " (subtask)" ""))
        (alist-get 'id result)))))

(defun org-gtasks--collect-child-positions ()
  "Collect marker positions of direct child headings at point.
Returns a list of markers to avoid invalidation during edits."
  (let ((parent-level (org-current-level))
        (subtree-end (save-excursion (org-end-of-subtree t t) (point)))
        children)
    (save-excursion
      (org-back-to-heading t)
      (forward-line 1)
      (while (and (< (point) subtree-end)
                  (re-search-forward org-heading-regexp subtree-end t))
        (when (= (org-current-level) (1+ parent-level))
          (push (point-marker) children))
        ;; Skip deeper children to only collect direct children
        (unless (= (org-current-level) (1+ parent-level))
          (org-end-of-subtree t))))
    (nreverse children)))

(aio-defun org-gtasks--push-task-at-point ()
  "Push the Org heading at point to Google Tasks.
Creates a new task if no GTASK_ID property exists,
otherwise updates the existing task.
Also pushes direct child headings as subtasks.
For new tasks, infers list ID from hierarchy or file mapping,
and detects parent-child relationships from Org heading structure.
Note: Google Tasks only supports one level of subtasks."
  (let* ((list-id (org-gtasks--infer-list-id)))
    (unless list-id
      (let* ((lists (aio-await (org-gtasks--fetch-task-lists)))
             (list-names (mapcar (lambda (l)
                                   (cons (alist-get 'title l)
                                         (alist-get 'id l)))
                                 lists))
             (chosen (completing-read "Task list: " list-names nil t)))
        (setq list-id (cdr (assoc chosen list-names)))))
    (let ((parent-gtask-id (aio-await (org-gtasks--push-single-task list-id)))
          (child-markers (org-gtasks--collect-child-positions))
          (child-count 0))
      (when (and parent-gtask-id child-markers
                 (not (org-entry-get nil "GTASK_PARENT")))
        (dolist (marker child-markers)
          (when (marker-buffer marker)
            (let (child-task-id child-data)
              ;; Phase 1: set properties + read data synchronously
              ;; aio-await must not appear inside with-current-buffer / org-with-wide-buffer
              (with-current-buffer (marker-buffer marker)
                (org-with-wide-buffer
                 (goto-char marker)
                 (org-back-to-heading t)
                 (unless (org-entry-get nil "GTASK_PARENT")
                   (org-entry-put nil "GTASK_PARENT" parent-gtask-id))
                 (org-entry-put nil "GTASK_LIST_ID" list-id)
                 (setq child-task-id (org-entry-get nil "GTASK_ID")
                       child-data    (org-gtasks--org-to-task-data))))
              ;; Phase 2: network call at top level — outside unsupported special forms
              (let ((result (if child-task-id
                                (aio-await (org-gtasks--update-task
                                            list-id child-task-id child-data))
                              (aio-await (org-gtasks--create-task
                                          list-id child-data parent-gtask-id)))))
                ;; Phase 3: write back synchronously
                (with-current-buffer (marker-buffer marker)
                  (org-with-wide-buffer
                   (goto-char marker)
                   (org-back-to-heading t)
                   (unless child-task-id
                     (org-entry-put nil "GTASK_ID" (alist-get 'id result))
                     (org-entry-put nil "GTASK_LIST_ID" list-id))
                   (org-entry-put nil "GTASK_UPDATED" (or (alist-get 'updated result) ""))
                   (org-entry-put nil "GTASK_ETAG"    (or (alist-get 'etag result) ""))
                   (org-entry-put nil "GTASK_STATUS"  (or (alist-get 'status result) "")))))
              (setq child-count (1+ child-count)))
            (set-marker marker nil)))
        (when (> child-count 0)
          (message "org-gtasks: pushed %d subtask(s)" child-count))))))

(defun org-gtasks--on-todo-state-change ()
  "Hook for `org-after-todo-state-change-hook'.
Pushes state changes to Google Tasks when not already syncing."
  (when (and (not org-gtasks--syncing)
             (org-entry-get nil "GTASK_ID")
             (org-entry-get nil "GTASK_LIST_ID"))
    (let* ((list-id (org-entry-get nil "GTASK_LIST_ID"))
           (task-id (org-entry-get nil "GTASK_ID"))
           (todo (org-get-todo-state))
           (status (org-gtasks--todo-to-status todo))
           (data `((status . ,status)))
           (marker (point-marker)))
      (when (string= status "completed")
        (push `(completed . ,(org-gtasks--format-rfc3339 (current-time))) data))
      (aio-with-async
        (condition-case err
            (let ((result (aio-await (org-gtasks--update-task list-id task-id data))))
              (when (marker-buffer marker)
                (with-current-buffer (marker-buffer marker)
                  (save-excursion
                    (goto-char marker)
                    (org-back-to-heading t)
                    (org-entry-put nil "GTASK_STATUS" status)
                    (org-entry-put nil "GTASK_UPDATED" (or (alist-get 'updated result) ""))
                    (org-entry-put nil "GTASK_ETAG" (or (alist-get 'etag result) ""))
                    (org-entry-put nil "GTASK_CONTENT_HASH"
                                   (org-gtasks--content-hash (org-gtasks--org-to-task-data)))))
                (set-marker marker nil)))
          (error
           (message "org-gtasks: failed to push state change: %s"
                    (error-message-string err))))))))


;;; Bulk push helpers

(defun org-gtasks--collect-headings-in-file (file)
  "Collect all headings with GTASK_ID in FILE.
Returns a list of (MARKER . (TASK-ID . LIST-ID)) tuples."
  (let ((results nil))
    (when (file-exists-p file)
      (with-current-buffer (find-file-noselect file)
        (org-with-wide-buffer
         (goto-char (point-min))
         (while (re-search-forward ":GTASK_ID:" nil t)
           (let ((task-id (string-trim (or (org-entry-get nil "GTASK_ID") "")))
                 (list-id (string-trim (or (org-entry-get nil "GTASK_LIST_ID") ""))))
             (when (and (not (string-empty-p task-id))
                        (not (string-empty-p list-id)))
               (push (cons (point-marker) (cons task-id list-id)) results)))
           (org-end-of-subtree t t)))))
    (nreverse results)))

(defun org-gtasks--collect-all-task-headings ()
  "Collect all headings with GTASK_ID across agenda and mapped files.
Returns a list of (MARKER . (TASK-ID . LIST-ID)) tuples."
  (let ((results nil)
        (seen-files nil))
    ;; Collect from mapped files
    (dolist (entry org-gtasks-list-file-alist)
      (let ((file (expand-file-name
                   (if (consp (cdr entry)) (cadr entry) (cdr entry)))))
        (unless (member file seen-files)
          (push file seen-files)
          (setq results (append results
                                (org-gtasks--collect-headings-in-file file))))))
    ;; Collect from agenda files
    (dolist (file (org-agenda-files t))
      (let ((expanded (expand-file-name file)))
        (unless (member expanded seen-files)
          (push expanded seen-files)
          (setq results (append results
                                (org-gtasks--collect-headings-in-file expanded))))))
    ;; Also check the default file
    (let ((default (expand-file-name org-gtasks-default-file)))
      (unless (member default seen-files)
        (setq results (append results
                              (org-gtasks--collect-headings-in-file default)))))
    results))

(aio-defun org-gtasks--push-at-marker (marker)
  "Push the task at MARKER to Google Tasks.
Returns t on success, `skipped' when content is unchanged, nil on error."
  (condition-case err
      (let (task-id list-id data new-hash stored-hash)
        ;; Phase 1: read synchronously — aio-await must not appear inside
        ;; with-current-buffer / org-with-wide-buffer (unsupported by generator.el)
        (with-current-buffer (marker-buffer marker)
          (org-with-wide-buffer
           (goto-char marker)
           (org-back-to-heading t)
           (setq task-id     (org-entry-get nil "GTASK_ID")
                 list-id     (org-entry-get nil "GTASK_LIST_ID")
                 data        (org-gtasks--org-to-task-data)
                 new-hash    (org-gtasks--content-hash data)
                 stored-hash (org-entry-get nil "GTASK_CONTENT_HASH"))))
        (if (and stored-hash (string= stored-hash new-hash))
            'skipped
          ;; Phase 2: network call at top level — outside all unsupported special forms
          (let ((result (aio-await (org-gtasks--update-task list-id task-id data))))
            ;; Phase 3: write back synchronously — no aio-await inside
            (with-current-buffer (marker-buffer marker)
              (org-with-wide-buffer
               (goto-char marker)
               (org-back-to-heading t)
               (org-entry-put nil "GTASK_UPDATED" (or (alist-get 'updated result) ""))
               (org-entry-put nil "GTASK_ETAG"    (or (alist-get 'etag result) ""))
               (org-entry-put nil "GTASK_STATUS"  (or (alist-get 'status result) ""))
               (org-entry-put nil "GTASK_CONTENT_HASH" new-hash)))
            t)))
    (error
     (message "org-gtasks: push failed at %s: %s" marker (error-message-string err))
     nil)))


;;; Interactive commands

;;;###autoload
(defun org-gtasks-fetch-lists ()
  "Display available Google Tasks lists."
  (interactive)
  (aio-with-async
    (condition-case err
        (let ((lists (aio-await (org-gtasks--fetch-task-lists))))
          (if (null lists)
              (message "org-gtasks: no task lists found")
            (with-current-buffer (get-buffer-create "*Google Task Lists*")
              (let ((inhibit-read-only t))
                (erase-buffer)
                (insert "Google Task Lists\n")
                (insert (make-string 40 ?=) "\n\n")
                (dolist (lst lists)
                  (insert (format "%-40s %s\n"
                                  (alist-get 'title lst)
                                  (alist-get 'id lst))))
                (goto-char (point-min))
                (special-mode))
              (display-buffer (current-buffer)))))
      (error (message "org-gtasks: fetch-lists failed: %s" (error-message-string err))))))

;;;###autoload
(defun org-gtasks-pull (&optional list-id)
  "Pull tasks from Google Tasks into Org.
With LIST-ID, pull only that list.  Otherwise pull all configured lists."
  (interactive)
  (when org-gtasks--sync-in-progress
    (user-error "org-gtasks: sync already in progress"))
  (setq org-gtasks--sync-in-progress t)
  (message "org-gtasks: pulling...")
  (aio-with-async
    (unwind-protect
        (condition-case err
            (let ((org-gtasks--syncing t))
              (if list-id
                  (let* ((lists (aio-await (org-gtasks--fetch-task-lists)))
                         (lst (cl-find list-id lists
                                       :key (lambda (l) (alist-get 'id l))
                                       :test #'string=))
                         (title (or (and lst (alist-get 'title lst)) "Unknown")))
                    (aio-await (org-gtasks--pull-list list-id title)))
                (let ((lists (aio-await (org-gtasks--fetch-task-lists))))
                  (dolist (lst lists)
                    (let ((id (alist-get 'id lst))
                          (title (alist-get 'title lst)))
                      (when (or (null org-gtasks-list-file-alist)
                                (assoc id org-gtasks-list-file-alist))
                        (aio-await (org-gtasks--pull-list id title))))))))
          (error (message "org-gtasks: pull failed: %s" (error-message-string err))))
      (setq org-gtasks--sync-in-progress nil))))

;;;###autoload
(defun org-gtasks-push-all ()
  "Push all local Org headings with GTASK_ID to Google Tasks.
Iterates across agenda files and mapped files, pushing each
heading that has both GTASK_ID and GTASK_LIST_ID properties.
Skips headings whose content hash matches the last pushed state."
  (interactive)
  (when org-gtasks--sync-in-progress
    (user-error "org-gtasks: sync already in progress"))
  (setq org-gtasks--sync-in-progress t)
  (aio-with-async
    (unwind-protect
        (condition-case err
            (let* ((headings (org-gtasks--collect-all-task-headings))
                   (total (length headings))
                   (success 0) (skipped 0) (fail 0))
              (if (zerop total)
                  (message "org-gtasks: no task headings found to push")
                (let ((headings-left headings)
                      (i 0))
                  (while headings-left
                    (let* ((entry (car headings-left))
                           (marker (car entry)))
                      (cl-incf i)
                      (message "org-gtasks: checking %d/%d..." i total)
                      (pcase (aio-await (org-gtasks--push-at-marker marker))
                        (`skipped (cl-incf skipped))
                        (`t       (cl-incf success))
                        (_        (cl-incf fail))))
                    (setq headings-left (cdr headings-left))))
                (let ((saved-files nil))
                  (dolist (entry headings)
                    (let ((buf (marker-buffer (car entry))))
                      (when (and buf (buffer-modified-p buf)
                                 (not (member (buffer-file-name buf) saved-files)))
                        (with-current-buffer buf (save-buffer))
                        (push (buffer-file-name buf) saved-files)))))
                (message "org-gtasks: pushed %d, skipped %d unchanged, %d failed (of %d total)"
                         success skipped fail total)))
          (error (message "org-gtasks: push-all failed: %s" (error-message-string err))))
      (setq org-gtasks--sync-in-progress nil))))

;;;###autoload
(defun org-gtasks-sync (&optional list-id)
  "Perform bidirectional sync between Google Tasks and Org.
With LIST-ID, sync only that list.  Otherwise sync all configured lists.
Pull runs first (Google → Org), then local changes are pushed."
  (interactive)
  (when org-gtasks--sync-in-progress
    (user-error "org-gtasks: sync already in progress"))
  (setq org-gtasks--sync-in-progress t)
  (message "org-gtasks: starting sync...")
  (aio-with-async
    (unwind-protect
        (condition-case err
            (progn
              (let ((org-gtasks--syncing t))
                (if list-id
                    (let* ((lists (aio-await (org-gtasks--fetch-task-lists)))
                           (lst (cl-find list-id lists
                                         :key (lambda (l) (alist-get 'id l))
                                         :test #'string=))
                           (title (or (and lst (alist-get 'title lst)) "Unknown")))
                      (aio-await (org-gtasks--pull-list list-id title)))
                  (let ((lists (aio-await (org-gtasks--fetch-task-lists))))
                    (dolist (lst lists)
                      (let ((id (alist-get 'id lst))
                            (title (alist-get 'title lst)))
                        (when (or (null org-gtasks-list-file-alist)
                                  (assoc id org-gtasks-list-file-alist))
                          (aio-await (org-gtasks--pull-list id title))))))))
              ;; push-all runs outside org-gtasks--syncing so it can push
              (let* ((headings (org-gtasks--collect-all-task-headings))
                     (total (length headings))
                     (success 0) (skipped 0) (fail 0))
                (unless (zerop total)
                  (let ((headings-left headings)
                        (i 0))
                    (while headings-left
                      (let* ((entry (car headings-left))
                             (marker (car entry)))
                        (cl-incf i)
                        (message "org-gtasks: pushing %d/%d..." i total)
                        (pcase (aio-await (org-gtasks--push-at-marker marker))
                          (`skipped (cl-incf skipped))
                          (`t       (cl-incf success))
                          (_        (cl-incf fail))))
                      (setq headings-left (cdr headings-left))))
                  (let ((saved-files nil))
                    (dolist (entry headings)
                      (let ((buf (marker-buffer (car entry))))
                        (when (and buf (buffer-modified-p buf)
                                   (not (member (buffer-file-name buf) saved-files)))
                          (with-current-buffer buf (save-buffer))
                          (push (buffer-file-name buf) saved-files))))))
                (message "org-gtasks: sync complete — pushed %d, skipped %d, %d failed"
                         success skipped fail)))
          (error (message "org-gtasks: sync failed: %s" (error-message-string err))))
      (setq org-gtasks--sync-in-progress nil))))

;;; Agenda support

(aio-defun org-gtasks--agenda-do-at-point (fn)
  "Execute FN at the org heading corresponding to the current agenda item.
Switches to the source org buffer, runs FN at the heading, then
returns to the agenda and refreshes it."
  (let* ((agenda-buffer (current-buffer))
         (marker (or (org-get-at-bol 'org-hd-marker)
                     (org-get-at-bol 'org-marker)))
         (buffer (and marker (marker-buffer marker)))
         (pos (and marker (marker-position marker))))
    (unless (and buffer pos)
      (user-error "No Org heading at this agenda line"))
    ;; Navigate without with-current-buffer/save-excursion wrappers —
    ;; aio-await inside those is unsupported by generator.el's CPS transformer.
    (set-buffer buffer)
    (goto-char pos)
    (org-back-to-heading t)
    (aio-await (funcall fn))
    ;; Return to agenda buffer and refresh
    (set-buffer agenda-buffer)
    (org-agenda-redo-all)))

;;;###autoload
(defun org-gtasks-push-at-point ()
  "Push the Org heading at point to Google Tasks.
Works from both org-mode buffers and org-agenda."
  (interactive)
  (aio-with-async
    (condition-case err
        (if (derived-mode-p 'org-agenda-mode)
            (aio-await (org-gtasks--agenda-do-at-point #'org-gtasks--push-task-at-point))
          (unless (org-at-heading-p)
            (user-error "Not at an Org heading"))
          (aio-await (org-gtasks--push-task-at-point)))
      (error (message "org-gtasks: push failed: %s" (error-message-string err))))))

;;;###autoload
(defun org-gtasks-create-task ()
  "Create a new Google Task interactively.
Prompts for task list and title, creates both remotely and locally."
  (interactive)
  (aio-with-async
    (condition-case err
        (let* ((lists (aio-await (org-gtasks--fetch-task-lists)))
               (list-names (mapcar (lambda (l)
                                     (cons (alist-get 'title l)
                                           (alist-get 'id l)))
                                   lists))
               (chosen-name (completing-read "Task list: " list-names nil t))
               (list-id (cdr (assoc chosen-name list-names)))
               (title (read-string "Task title: "))
               (data `((title . ,title) (status . "needsAction")))
               (result (aio-await (org-gtasks--create-task list-id data))))
          (org-gtasks--insert-task result list-id chosen-name)
          (message "org-gtasks: created \"%s\" in \"%s\"" title chosen-name))
      (error (message "org-gtasks: create failed: %s" (error-message-string err))))))

;;;###autoload
(defun org-gtasks-browse-task ()
  "Open the task at point in Google Tasks web UI.
Works from both org-mode buffers and org-agenda."
  (interactive)
  (if (derived-mode-p 'org-agenda-mode)
      (org-gtasks--agenda-do-at-point
       (lambda ()
         (let ((url (org-entry-get nil "GTASK_URL")))
           (if url
               (browse-url url)
             (if (org-entry-get nil "GTASK_ID")
                 (browse-url "https://tasks.google.com/")
               (user-error "No Google Task at point"))))))
    (let ((url (org-entry-get nil "GTASK_URL")))
      (if url
          (browse-url url)
        (if (org-entry-get nil "GTASK_ID")
            (browse-url "https://tasks.google.com/")
          (user-error "No Google Task at point"))))))


(aio-defun org-gtasks--delete-at-point-impl ()
  "Internal implementation of delete-at-point."
  (unless (org-at-heading-p)
    (user-error "Not at an Org heading"))
  (let ((task-id (org-entry-get nil "GTASK_ID"))
        (list-id (org-entry-get nil "GTASK_LIST_ID"))
        (title (org-get-heading t t t t)))
    (unless (and task-id list-id)
      (user-error "No Google Task at point"))
    (when (yes-or-no-p (format "Delete \"%s\" from Google Tasks? " title))
      (aio-await (org-gtasks--delete-task list-id task-id))
      (let ((action (completing-read
                     (format "Task deleted from Google. Org heading: ")
                     '("archive" "delete" "mark cancelled" "keep as-is")
                     nil t nil nil "archive")))
        (pcase action
          ("archive"
           (org-archive-subtree)
           (message "org-gtasks: deleted and archived \"%s\"" title))
          ("delete"
           (org-cut-subtree)
           (message "org-gtasks: deleted and removed \"%s\"" title))
          ("mark cancelled"
           (let ((org-gtasks--syncing t))
             (org-todo org-gtasks-cancelled-state))
           (org-entry-delete nil "GTASK_ID")
           (org-entry-delete nil "GTASK_LIST_ID")
           (message "org-gtasks: deleted and marked cancelled \"%s\"" title))
          ("keep as-is"
           (org-entry-delete nil "GTASK_ID")
           (org-entry-delete nil "GTASK_LIST_ID")
           (message "org-gtasks: deleted from Google, kept locally \"%s\"" title)))))))

;;;###autoload
(defun org-gtasks-delete-at-point ()
  "Delete the Google Task at point and handle the Org heading.
Deletes the task from Google Tasks, then either archives or
removes the Org heading based on user choice.
Works from both org-mode buffers and org-agenda."
  (interactive)
  (aio-with-async
    (condition-case err
        (if (derived-mode-p 'org-agenda-mode)
            (aio-await (org-gtasks--agenda-do-at-point #'org-gtasks--delete-at-point-impl))
          (aio-await (org-gtasks--delete-at-point-impl)))
      (error (message "org-gtasks: delete failed: %s" (error-message-string err))))))


;;; Minor mode

;;;###autoload
(define-minor-mode org-gtasks-mode
  "Bidirectional Org ↔ Google Tasks sync.
When enabled, TODO state changes on headings with GTASK_ID properties
are automatically pushed to Google Tasks."
  :global t
  :lighter " GT"
  :group 'org-gtasks
  (if org-gtasks-mode
      (add-hook 'org-after-todo-state-change-hook
                #'org-gtasks--on-todo-state-change)
    (remove-hook 'org-after-todo-state-change-hook
                 #'org-gtasks--on-todo-state-change)))

(provide 'org-gtasks)

;;; org-gtasks.el ends here
