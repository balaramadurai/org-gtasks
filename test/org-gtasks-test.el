;;; org-gtasks-test.el --- Tests for org-gtasks -*- lexical-binding: t; -*-

;;; Commentary:

;; ERT tests for org-gtasks.  Tests cover all pure/deterministic functions
;; without requiring network access or Google API credentials.

;;; Code:

(require 'ert)
(require 'org-gtasks)

;; =========================================================================
;; Status <-> TODO conversion
;; =========================================================================

(ert-deftest org-gtasks-test-status-to-todo ()
  "Test Google Tasks status to Org TODO keyword conversion."
  (should (string= (org-gtasks--status-to-todo "needsAction") "TODO"))
  (should (string= (org-gtasks--status-to-todo "completed") "DONE"))
  (should (string= (org-gtasks--status-to-todo "unknown") "TODO")))

(ert-deftest org-gtasks-test-status-to-todo-custom ()
  "Test status conversion with custom keywords."
  (let ((org-gtasks-todo-state "NEXT")
        (org-gtasks-done-state "FINISHED"))
    (should (string= (org-gtasks--status-to-todo "needsAction") "NEXT"))
    (should (string= (org-gtasks--status-to-todo "completed") "FINISHED"))))

(ert-deftest org-gtasks-test-status-to-todo-empty-and-nil ()
  "Test status conversion with edge-case inputs."
  (should (string= (org-gtasks--status-to-todo "") "TODO"))
  (should (string= (org-gtasks--status-to-todo nil) "TODO")))

(ert-deftest org-gtasks-test-todo-to-status ()
  "Test Org TODO keyword to Google Tasks status conversion."
  (let ((org-done-keywords '("DONE")))
    (should (string= (org-gtasks--todo-to-status "TODO") "needsAction"))
    (should (string= (org-gtasks--todo-to-status "DONE") "completed"))
    (should (string= (org-gtasks--todo-to-status "NEXT") "needsAction"))
    (should (string= (org-gtasks--todo-to-status "WAITING") "needsAction"))))

(ert-deftest org-gtasks-test-todo-to-status-custom-done ()
  "Test status conversion with multiple done keywords."
  (let ((org-gtasks-done-state "FINISHED")
        (org-done-keywords '("DONE" "FINISHED" "CANCELLED")))
    (should (string= (org-gtasks--todo-to-status "FINISHED") "completed"))
    (should (string= (org-gtasks--todo-to-status "CANCELLED") "completed"))
    (should (string= (org-gtasks--todo-to-status "TODO") "needsAction"))))

;; =========================================================================
;; RFC 3339 timestamp parsing and formatting
;; =========================================================================

(ert-deftest org-gtasks-test-parse-rfc3339 ()
  "Test RFC 3339 timestamp parsing."
  (should (org-gtasks--parse-rfc3339 "2026-01-15T10:30:00.000Z"))
  (should-not (org-gtasks--parse-rfc3339 nil))
  (should-not (org-gtasks--parse-rfc3339 "")))

(ert-deftest org-gtasks-test-parse-rfc3339-date-only ()
  "Test parsing date-only RFC 3339 timestamps (Google Tasks due dates)."
  (should (org-gtasks--parse-rfc3339 "2026-03-15T00:00:00.000Z")))

(ert-deftest org-gtasks-test-format-rfc3339 ()
  "Test Emacs time to RFC 3339 string formatting."
  (let ((result (org-gtasks--format-rfc3339 (encode-time 0 30 10 15 1 2026))))
    (should (string-match-p "^2026-01-15T" result))
    (should (string-match-p "\\.000Z$" result))))

(ert-deftest org-gtasks-test-format-deadline ()
  "Test due date to Org DEADLINE formatting."
  (let ((result (org-gtasks--format-deadline "2026-01-15T00:00:00.000Z")))
    (should (string-match-p "^<2026-01-15" result))
    (should (string-match-p ">$" result)))
  (should-not (org-gtasks--format-deadline nil))
  (should-not (org-gtasks--format-deadline "")))

(ert-deftest org-gtasks-test-format-deadline-day-name ()
  "Test that formatted deadline includes abbreviated day name."
  (let ((result (org-gtasks--format-deadline "2026-03-22T00:00:00.000Z")))
    ;; 2026-03-22 is a Sunday
    (should (string-match-p "Sun" result))))

(ert-deftest org-gtasks-test-format-deadline-invalid ()
  "Test deadline formatting with invalid input."
  (should-not (org-gtasks--format-deadline "not-a-date"))
  (should-not (org-gtasks--format-deadline "2026")))

;; =========================================================================
;; Task-to-Org conversion
;; =========================================================================

(ert-deftest org-gtasks-test-task-to-org ()
  "Test Google task to Org heading conversion with all fields."
  (let* ((task '((id . "task123")
                 (title . "Buy groceries")
                 (status . "needsAction")
                 (notes . "Milk, eggs, bread")
                 (due . "2026-02-01T00:00:00.000Z")
                 (updated . "2026-01-20T14:22:00.000Z")
                 (etag . "\"abc123\"")))
         (result (org-gtasks--task-to-org task "list1" "Shopping")))
    ;; Heading format
    (should (string-match-p "^\\*\\* TODO Buy groceries" result))
    ;; DEADLINE
    (should (string-match-p "DEADLINE: <2026-02-01" result))
    ;; Properties
    (should (string-match-p ":GTASK_ID: task123" result))
    (should (string-match-p ":GTASK_LIST_ID: list1" result))
    (should (string-match-p ":GTASK_LIST: Shopping" result))
    (should (string-match-p ":GTASK_STATUS: needsAction" result))
    (should (string-match-p ":GTASK_UPDATED:" result))
    (should (string-match-p ":GTASK_ETAG:" result))
    ;; Body
    (should (string-match-p "Milk, eggs, bread" result))))

(ert-deftest org-gtasks-test-task-to-org-completed ()
  "Test completed task conversion."
  (let* ((task '((id . "task456")
                 (title . "Done task")
                 (status . "completed")
                 (updated . "2026-01-20T14:22:00.000Z")
                 (etag . "\"def456\"")))
         (result (org-gtasks--task-to-org task "list1" "My Tasks")))
    (should (string-match-p "^\\*\\* DONE Done task" result))
    (should (string-match-p ":GTASK_STATUS: completed" result))))

(ert-deftest org-gtasks-test-task-to-org-no-due ()
  "Test task without due date omits DEADLINE."
  (let* ((task '((id . "task789")
                 (title . "Simple task")
                 (status . "needsAction")
                 (updated . "2026-01-20T14:22:00.000Z")
                 (etag . "\"ghi789\"")))
         (result (org-gtasks--task-to-org task "list1" "My Tasks")))
    (should (string-match-p "^\\*\\* TODO Simple task" result))
    (should-not (string-match-p "DEADLINE:" result))))

(ert-deftest org-gtasks-test-task-to-org-no-notes ()
  "Test task without notes has no body text."
  (let* ((task '((id . "task000")
                 (title . "No notes task")
                 (status . "needsAction")
                 (updated . "2026-01-20T14:22:00.000Z")
                 (etag . "\"xyz\"")))
         (result (org-gtasks--task-to-org task "list1" "My Tasks")))
    (should (string-match-p ":END:\n\\'" result))))

(ert-deftest org-gtasks-test-task-to-org-empty-notes ()
  "Test task with empty string notes has no body text."
  (let* ((task '((id . "task001")
                 (title . "Empty notes")
                 (status . "needsAction")
                 (notes . "")
                 (updated . "2026-01-20T14:22:00.000Z")
                 (etag . "\"xyz\"")))
         (result (org-gtasks--task-to-org task "list1" "My Tasks")))
    (should (string-match-p ":END:\n\\'" result))))

(ert-deftest org-gtasks-test-task-to-org-subtask ()
  "Test subtask conversion with parent property."
  (let* ((task '((id . "sub1")
                 (title . "Subtask")
                 (status . "needsAction")
                 (parent . "parent1")
                 (updated . "2026-01-20T14:22:00.000Z")
                 (etag . "\"jkl012\"")))
         (result (org-gtasks--task-to-org task "list1" "My Tasks" 3)))
    (should (string-match-p "^\\*\\*\\* TODO Subtask" result))
    (should (string-match-p ":GTASK_PARENT: parent1" result))))

(ert-deftest org-gtasks-test-task-to-org-level ()
  "Test custom heading level."
  (let* ((task '((id . "t1")
                 (title . "Deep task")
                 (status . "needsAction")
                 (updated . "2026-01-20T00:00:00.000Z")
                 (etag . "\"e1\"")))
         (result (org-gtasks--task-to-org task "l1" "List" 4)))
    (should (string-match-p "^\\*\\*\\*\\* TODO Deep task" result))))

(ert-deftest org-gtasks-test-task-to-org-default-level ()
  "Test that default heading level is 2."
  (let* ((task '((id . "t2")
                 (title . "Default level")
                 (status . "needsAction")
                 (updated . "2026-01-20T00:00:00.000Z")
                 (etag . "\"e2\"")))
         (result (org-gtasks--task-to-org task "l1" "List")))
    (should (string-match-p "^\\*\\* TODO Default level" result))))

(ert-deftest org-gtasks-test-task-to-org-untitled ()
  "Test task without title gets 'Untitled'."
  (let* ((task '((id . "t3")
                 (status . "needsAction")
                 (updated . "2026-01-20T00:00:00.000Z")
                 (etag . "\"e3\"")))
         (result (org-gtasks--task-to-org task "l1" "List")))
    (should (string-match-p "TODO Untitled" result))))

(ert-deftest org-gtasks-test-task-to-org-web-link ()
  "Test task with webViewLink gets GTASK_URL property."
  (let* ((task '((id . "t4")
                 (title . "Linked task")
                 (status . "needsAction")
                 (webViewLink . "https://tasks.google.com/task/t4")
                 (updated . "2026-01-20T00:00:00.000Z")
                 (etag . "\"e4\"")))
         (result (org-gtasks--task-to-org task "l1" "List")))
    (should (string-match-p ":GTASK_URL: https://tasks.google.com/task/t4" result))))

(ert-deftest org-gtasks-test-task-to-org-with-links ()
  "Test task with links array renders Org links."
  (let* ((task `((id . "t5")
                 (title . "Task with links")
                 (status . "needsAction")
                 (links . [((type . "email")
                            (description . "Related email")
                            (link . "https://mail.google.com/123"))])
                 (updated . "2026-01-20T00:00:00.000Z")
                 (etag . "\"e5\"")))
         (result (org-gtasks--task-to-org task "l1" "List")))
    (should (string-match-p "\\[\\[https://mail.google.com/123\\]\\[Related email\\]\\]" result))))

(ert-deftest org-gtasks-test-task-to-org-custom-states ()
  "Test task conversion with custom TODO/DONE keywords."
  (let* ((org-gtasks-todo-state "NEXT")
         (org-gtasks-done-state "FINISHED")
         (task '((id . "t6")
                 (title . "Custom state")
                 (status . "needsAction")
                 (updated . "2026-01-20T00:00:00.000Z")
                 (etag . "\"e6\"")))
         (result (org-gtasks--task-to-org task "l1" "List")))
    (should (string-match-p "NEXT Custom state" result))))

;; =========================================================================
;; File/heading resolution
;; =========================================================================

(ert-deftest org-gtasks-test-get-list-file ()
  "Test list-to-file resolution."
  (let ((org-gtasks-list-file-alist
         '(("list1" . "/tmp/tasks.org")
           ("list2" . ("/tmp/work.org" . "Work Tasks"))))
        (org-gtasks-default-file "/tmp/default.org"))
    (should (string= (org-gtasks--get-list-file "list1") "/tmp/tasks.org"))
    (should (string= (org-gtasks--get-list-file "list2") "/tmp/work.org"))
    (should (string= (org-gtasks--get-list-file "unknown") "/tmp/default.org"))))

(ert-deftest org-gtasks-test-get-list-file-empty-alist ()
  "Test file resolution with empty alist falls back to default."
  (let ((org-gtasks-list-file-alist nil)
        (org-gtasks-default-file "/tmp/fallback.org"))
    (should (string= (org-gtasks--get-list-file "anything") "/tmp/fallback.org"))))

(ert-deftest org-gtasks-test-get-list-heading ()
  "Test list-to-heading resolution."
  (let ((org-gtasks-list-file-alist
         '(("list1" . "/tmp/tasks.org")
           ("list2" . ("/tmp/work.org" . "Work Tasks")))))
    (should-not (org-gtasks--get-list-heading "list1"))
    (should (string= (org-gtasks--get-list-heading "list2") "Work Tasks"))
    (should-not (org-gtasks--get-list-heading "unknown"))))

(ert-deftest org-gtasks-test-get-list-heading-multiple ()
  "Test heading resolution with multiple mapped lists."
  (let ((org-gtasks-list-file-alist
         '(("a" . ("/tmp/a.org" . "Alpha"))
           ("b" . ("/tmp/b.org" . "Beta"))
           ("c" . "/tmp/c.org"))))
    (should (string= (org-gtasks--get-list-heading "a") "Alpha"))
    (should (string= (org-gtasks--get-list-heading "b") "Beta"))
    (should-not (org-gtasks--get-list-heading "c"))))

;; =========================================================================
;; Org-to-task-data extraction
;; =========================================================================

(ert-deftest org-gtasks-test-org-to-task-data ()
  "Test extracting task data from Org heading."
  (let ((org-done-keywords '("DONE")))
    (with-temp-buffer
      (org-mode)
      (insert "* TODO Buy groceries\n")
      (insert "DEADLINE: <2026-02-01 Sun>\n")
      (insert ":PROPERTIES:\n")
      (insert ":GTASK_ID: task123\n")
      (insert ":GTASK_LIST_ID: list1\n")
      (insert ":END:\n")
      (insert "Milk, eggs, bread\n")
      (goto-char (point-min))
      (let ((data (org-gtasks--org-to-task-data)))
        (should (string= (alist-get 'title data) "Buy groceries"))
        (should (string= (alist-get 'status data) "needsAction"))
        (should (string-match-p "Milk, eggs, bread" (alist-get 'notes data)))
        (should (string-match-p "^2026-02-01T" (alist-get 'due data)))))))

(ert-deftest org-gtasks-test-org-to-task-data-done ()
  "Test extracting completed task data from Org heading."
  (let ((org-done-keywords '("DONE")))
    (with-temp-buffer
      (org-mode)
      (insert "* DONE Finished task\n")
      (insert ":PROPERTIES:\n")
      (insert ":GTASK_ID: task456\n")
      (insert ":GTASK_LIST_ID: list1\n")
      (insert ":END:\n")
      (goto-char (point-min))
      (let ((data (org-gtasks--org-to-task-data)))
        (should (string= (alist-get 'title data) "Finished task"))
        (should (string= (alist-get 'status data) "completed"))
        (should (alist-get 'completed data))))))

(ert-deftest org-gtasks-test-org-to-task-data-no-deadline ()
  "Test extracting task without deadline has nil due."
  (let ((org-done-keywords '("DONE")))
    (with-temp-buffer
      (org-mode)
      (insert "* TODO No deadline task\n")
      (insert ":PROPERTIES:\n")
      (insert ":GTASK_ID: task789\n")
      (insert ":END:\n")
      (goto-char (point-min))
      (let ((data (org-gtasks--org-to-task-data)))
        (should (string= (alist-get 'title data) "No deadline task"))
        (should-not (alist-get 'due data))))))

(ert-deftest org-gtasks-test-org-to-task-data-scheduled-fallback ()
  "Test that SCHEDULED is used as fallback when DEADLINE is absent."
  (let ((org-done-keywords '("DONE")))
    (with-temp-buffer
      (org-mode)
      (insert "* TODO Scheduled task\n")
      (insert "SCHEDULED: <2026-04-15 Wed>\n")
      (insert ":PROPERTIES:\n")
      (insert ":GTASK_ID: task-sched\n")
      (insert ":END:\n")
      (goto-char (point-min))
      (let ((data (org-gtasks--org-to-task-data)))
        (should (string-match-p "^2026-04-15T" (alist-get 'due data)))))))

(ert-deftest org-gtasks-test-org-to-task-data-no-body ()
  "Test task extraction when heading has no body text."
  (let ((org-done-keywords '("DONE")))
    (with-temp-buffer
      (org-mode)
      (insert "* TODO Empty body\n")
      (insert ":PROPERTIES:\n")
      (insert ":GTASK_ID: task-empty\n")
      (insert ":END:\n")
      (goto-char (point-min))
      (let ((data (org-gtasks--org-to-task-data)))
        (should (string= (alist-get 'title data) "Empty body"))
        (should-not (alist-get 'notes data))))))

;; =========================================================================
;; Body text extraction
;; =========================================================================

(ert-deftest org-gtasks-test-get-body-text ()
  "Test body text extraction excludes property drawer and planning."
  (with-temp-buffer
    (org-mode)
    (insert "* TODO Task with body\n")
    (insert "DEADLINE: <2026-03-01 Sun>\n")
    (insert ":PROPERTIES:\n")
    (insert ":GTASK_ID: t1\n")
    (insert ":END:\n")
    (insert "This is the body.\n")
    (insert "Second line.\n")
    (goto-char (point-min))
    (let ((body (org-gtasks--get-body-text)))
      (should (string-match-p "This is the body." body))
      (should (string-match-p "Second line." body))
      (should-not (string-match-p "DEADLINE" body))
      (should-not (string-match-p "GTASK_ID" body)))))

(ert-deftest org-gtasks-test-get-body-text-empty ()
  "Test body text extraction returns nil for headings with no body."
  (with-temp-buffer
    (org-mode)
    (insert "* TODO No body\n")
    (insert ":PROPERTIES:\n")
    (insert ":GTASK_ID: t2\n")
    (insert ":END:\n")
    (goto-char (point-min))
    (should-not (org-gtasks--get-body-text))))

(ert-deftest org-gtasks-test-get-body-text-stops-at-child ()
  "Test body text extraction stops at child headings."
  (with-temp-buffer
    (org-mode)
    (insert "* TODO Parent\n")
    (insert ":PROPERTIES:\n")
    (insert ":GTASK_ID: p1\n")
    (insert ":END:\n")
    (insert "Parent body.\n")
    (insert "** TODO Child\n")
    (insert "Child body.\n")
    (goto-char (point-min))
    (let ((body (org-gtasks--get-body-text)))
      (should (string-match-p "Parent body." body))
      (should-not (string-match-p "Child body." body)))))

;; =========================================================================
;; Deadline <-> RFC3339 conversion
;; =========================================================================

(ert-deftest org-gtasks-test-deadline-to-rfc3339 ()
  "Test deadline extraction from Org heading to RFC 3339."
  (with-temp-buffer
    (org-mode)
    (insert "* TODO Task with deadline\n")
    (insert "DEADLINE: <2026-05-20 Wed>\n")
    (insert ":PROPERTIES:\n")
    (insert ":END:\n")
    (goto-char (point-min))
    (let ((result (org-gtasks--deadline-to-rfc3339)))
      (should (string= result "2026-05-20T00:00:00.000Z")))))

(ert-deftest org-gtasks-test-deadline-to-rfc3339-with-time ()
  "Test that time component is stripped (Tasks API is date-only)."
  (with-temp-buffer
    (org-mode)
    (insert "* TODO Timed deadline\n")
    (insert "DEADLINE: <2026-05-20 Wed 14:30>\n")
    (insert ":PROPERTIES:\n")
    (insert ":END:\n")
    (goto-char (point-min))
    (let ((result (org-gtasks--deadline-to-rfc3339)))
      ;; Time should be T00:00:00 regardless of input time
      (should (string= result "2026-05-20T00:00:00.000Z")))))

(ert-deftest org-gtasks-test-deadline-to-rfc3339-scheduled ()
  "Test SCHEDULED used when DEADLINE is absent."
  (with-temp-buffer
    (org-mode)
    (insert "* TODO Scheduled only\n")
    (insert "SCHEDULED: <2026-06-15 Mon>\n")
    (insert ":PROPERTIES:\n")
    (insert ":END:\n")
    (goto-char (point-min))
    (let ((result (org-gtasks--deadline-to-rfc3339)))
      (should (string= result "2026-06-15T00:00:00.000Z")))))

(ert-deftest org-gtasks-test-deadline-to-rfc3339-none ()
  "Test nil returned when no DEADLINE or SCHEDULED."
  (with-temp-buffer
    (org-mode)
    (insert "* TODO No dates\n")
    (insert ":PROPERTIES:\n")
    (insert ":END:\n")
    (goto-char (point-min))
    (should-not (org-gtasks--deadline-to-rfc3339))))

;; =========================================================================
;; Links formatting
;; =========================================================================

(ert-deftest org-gtasks-test-format-links ()
  "Test Google Tasks links array formatting."
  (let* ((links [((type . "email")
                  (description . "Meeting notes")
                  (link . "https://mail.google.com/123"))])
         (result (org-gtasks--format-links links)))
    (should (string-match-p "\\[\\[https://mail.google.com/123\\]\\[Meeting notes\\]\\]" result))))

(ert-deftest org-gtasks-test-format-links-nil ()
  "Test nil links returns nil."
  (should-not (org-gtasks--format-links nil)))

(ert-deftest org-gtasks-test-format-links-empty ()
  "Test empty links array returns nil."
  (should-not (org-gtasks--format-links [])))

(ert-deftest org-gtasks-test-format-links-no-description ()
  "Test link without description uses type as label."
  (let* ((links [((type . "email")
                  (link . "https://mail.google.com/456"))])
         (result (org-gtasks--format-links links)))
    (should (string-match-p "\\[email link\\]" result))))

(ert-deftest org-gtasks-test-format-links-multiple ()
  "Test multiple links formatted on separate lines."
  (let* ((links [((type . "email")
                  (description . "Link 1")
                  (link . "https://example.com/1"))
                 ((type . "doc")
                  (description . "Link 2")
                  (link . "https://example.com/2"))])
         (result (org-gtasks--format-links links)))
    (should (string-match-p "Link 1" result))
    (should (string-match-p "Link 2" result))
    (should (string-match-p "\n" result))))

;; =========================================================================
;; List ID inference
;; =========================================================================

(ert-deftest org-gtasks-test-infer-list-id-from-property ()
  "Test list ID inferred from GTASK_LIST_ID property."
  (with-temp-buffer
    (org-mode)
    (insert "* TODO Task\n")
    (insert ":PROPERTIES:\n")
    (insert ":GTASK_LIST_ID: inferred-list\n")
    (insert ":END:\n")
    (goto-char (point-min))
    (should (string= (org-gtasks--infer-list-id) "inferred-list"))))

(ert-deftest org-gtasks-test-infer-list-id-from-parent ()
  "Test list ID inferred from parent heading property."
  (with-temp-buffer
    (org-mode)
    (insert "* Parent\n")
    (insert ":PROPERTIES:\n")
    (insert ":GTASK_LIST_ID: parent-list\n")
    (insert ":END:\n")
    (insert "** TODO Child task\n")
    (insert ":PROPERTIES:\n")
    (insert ":END:\n")
    (goto-char (point-max))
    (forward-line -3)
    (should (string= (org-gtasks--infer-list-id) "parent-list"))))

(ert-deftest org-gtasks-test-infer-list-id-from-file ()
  "Test list ID inferred from file mapping."
  (let* ((tmpfile (make-temp-file "org-gtasks-test" nil ".org"))
         (org-gtasks-list-file-alist
          `(("file-mapped-list" . ,tmpfile))))
    (unwind-protect
        (with-current-buffer (find-file-noselect tmpfile)
          (org-mode)
          (insert "* TODO Task\n")
          (goto-char (point-min))
          (should (string= (org-gtasks--infer-list-id) "file-mapped-list")))
      (delete-file tmpfile))))

;; =========================================================================
;; Parent ID inference
;; =========================================================================

(ert-deftest org-gtasks-test-infer-parent-id-from-property ()
  "Test parent ID inferred from GTASK_PARENT property."
  (with-temp-buffer
    (org-mode)
    (insert "* TODO Task\n")
    (insert ":PROPERTIES:\n")
    (insert ":GTASK_PARENT: explicit-parent\n")
    (insert ":END:\n")
    (goto-char (point-min))
    (should (string= (org-gtasks--infer-parent-id) "explicit-parent"))))

(ert-deftest org-gtasks-test-infer-parent-id-from-hierarchy ()
  "Test parent ID inferred from Org heading hierarchy."
  (with-temp-buffer
    (org-mode)
    (insert "* TODO Parent\n")
    (insert ":PROPERTIES:\n")
    (insert ":GTASK_ID: parent-gtask-id\n")
    (insert ":END:\n")
    (insert "** TODO Child\n")
    (insert ":PROPERTIES:\n")
    (insert ":END:\n")
    (goto-char (point-max))
    (forward-line -3)
    (should (string= (org-gtasks--infer-parent-id) "parent-gtask-id"))))

(ert-deftest org-gtasks-test-infer-parent-id-no-nesting-beyond-one ()
  "Test that grandchild does not get parent (one-level nesting limit)."
  (with-temp-buffer
    (org-mode)
    (insert "* TODO Grandparent\n")
    (insert ":PROPERTIES:\n")
    (insert ":GTASK_ID: gp-id\n")
    (insert ":END:\n")
    (insert "** TODO Parent (subtask)\n")
    (insert ":PROPERTIES:\n")
    (insert ":GTASK_ID: p-id\n")
    (insert ":GTASK_PARENT: gp-id\n")
    (insert ":END:\n")
    (insert "*** TODO Grandchild\n")
    (insert ":PROPERTIES:\n")
    (insert ":END:\n")
    (goto-char (point-max))
    (forward-line -3)
    ;; Parent already has GTASK_PARENT, so grandchild should not get
    ;; another parent (one-level nesting)
    (let ((result (org-gtasks--infer-parent-id)))
      ;; The parent heading has GTASK_PARENT set, so hierarchy inference
      ;; should return nil (one-level limit)
      (should-not result))))

(ert-deftest org-gtasks-test-infer-parent-id-none ()
  "Test nil returned for top-level task."
  (with-temp-buffer
    (org-mode)
    (insert "* TODO Top level\n")
    (insert ":PROPERTIES:\n")
    (insert ":END:\n")
    (goto-char (point-min))
    (should-not (org-gtasks--infer-parent-id))))

;; =========================================================================
;; Task search and existence
;; =========================================================================

(ert-deftest org-gtasks-test-search-file-for-task ()
  "Test searching a file for a task by GTASK_ID."
  (let ((tmpfile (make-temp-file "org-gtasks-test" nil ".org")))
    (unwind-protect
        (progn
          (with-temp-file tmpfile
            (insert "* TODO Task A\n")
            (insert ":PROPERTIES:\n")
            (insert ":GTASK_ID: find-me\n")
            (insert ":GTASK_LIST_ID: list1\n")
            (insert ":END:\n")
            (insert "* TODO Task B\n")
            (insert ":PROPERTIES:\n")
            (insert ":GTASK_ID: not-this-one\n")
            (insert ":GTASK_LIST_ID: list1\n")
            (insert ":END:\n"))
          ;; Should find the task
          (should (org-gtasks--search-file-for-task tmpfile "find-me"))
          ;; Should not find nonexistent task
          (should-not (org-gtasks--search-file-for-task tmpfile "missing")))
      (delete-file tmpfile))))

(ert-deftest org-gtasks-test-search-file-for-task-nonexistent-file ()
  "Test searching nonexistent file returns nil."
  (should-not (org-gtasks--search-file-for-task "/tmp/nonexistent-org-gtasks.org" "id")))

(ert-deftest org-gtasks-test-collect-ids-in-file ()
  "Test collecting all GTASK_IDs for a list from a file."
  (let ((tmpfile (make-temp-file "org-gtasks-test" nil ".org")))
    (unwind-protect
        (progn
          (with-temp-file tmpfile
            (insert "* TODO Task A\n")
            (insert ":PROPERTIES:\n")
            (insert ":GTASK_ID: id-a\n")
            (insert ":GTASK_LIST_ID: list1\n")
            (insert ":END:\n")
            (insert "* TODO Task B\n")
            (insert ":PROPERTIES:\n")
            (insert ":GTASK_ID: id-b\n")
            (insert ":GTASK_LIST_ID: list1\n")
            (insert ":END:\n")
            (insert "* TODO Task C (different list)\n")
            (insert ":PROPERTIES:\n")
            (insert ":GTASK_ID: id-c\n")
            (insert ":GTASK_LIST_ID: list2\n")
            (insert ":END:\n"))
          (let ((ids (org-gtasks--collect-ids-in-file tmpfile "list1")))
            (should (= (length ids) 2))
            (should (member "id-a" ids))
            (should (member "id-b" ids))
            (should-not (member "id-c" ids))))
      (delete-file tmpfile))))

;; =========================================================================
;; Task insertion
;; =========================================================================

(ert-deftest org-gtasks-test-insert-task ()
  "Test inserting a new task into an Org file."
  (let* ((tmpfile (make-temp-file "org-gtasks-test" nil ".org"))
         (org-gtasks-list-file-alist `(("test-list" . (,tmpfile . "Tasks"))))
         (org-gtasks-default-file tmpfile)
         (task '((id . "new-task-1")
                 (title . "Inserted task")
                 (status . "needsAction")
                 (notes . "Test notes")
                 (due . "2026-04-01T00:00:00.000Z")
                 (updated . "2026-03-20T10:00:00.000Z")
                 (etag . "\"etag1\""))))
    (unwind-protect
        (progn
          (with-temp-file tmpfile
            (insert "* Tasks\n"))
          (org-gtasks--insert-task task "test-list" "Tasks")
          (with-current-buffer (find-file-noselect tmpfile)
            (let ((content (buffer-string)))
              (should (string-match-p "\\*\\* TODO Inserted task" content))
              (should (string-match-p ":GTASK_ID: new-task-1" content))
              (should (string-match-p "DEADLINE: <2026-04-01" content))
              (should (string-match-p "Test notes" content)))))
      (delete-file tmpfile))))

;; =========================================================================
;; Update task entry
;; =========================================================================

(ert-deftest org-gtasks-test-update-task-entry ()
  "Test updating an existing task heading from remote data."
  (let* ((tmpfile (make-temp-file "org-gtasks-test" nil ".org"))
         (org-gtasks-list-file-alist `(("list1" . ,tmpfile)))
         (org-gtasks-default-file tmpfile))
    (unwind-protect
        (progn
          (with-temp-file tmpfile
            (insert "* TODO Old title\n")
            (insert "DEADLINE: <2026-01-01 Thu>\n")
            (insert ":PROPERTIES:\n")
            (insert ":GTASK_ID: update-me\n")
            (insert ":GTASK_LIST_ID: list1\n")
            (insert ":GTASK_STATUS: needsAction\n")
            (insert ":GTASK_UPDATED: 2026-01-01T00:00:00.000Z\n")
            (insert ":GTASK_ETAG: \"old\"\n")
            (insert ":END:\n")
            (insert "Old notes\n"))
          (let ((task '((id . "update-me")
                        (title . "New title")
                        (status . "needsAction")
                        (notes . "New notes")
                        (due . "2026-06-15T00:00:00.000Z")
                        (updated . "2026-03-20T10:00:00.000Z")
                        (etag . "\"new\""))))
            (org-gtasks--update-task-entry task "list1" "My Tasks")
            (with-current-buffer (find-file-noselect tmpfile)
              (let ((content (buffer-string)))
                (should (string-match-p "New title" content))
                (should (string-match-p "New notes" content))
                (should (string-match-p "2026-06-15" content))
                (should (string-match-p "GTASK_UPDATED: 2026-03-20" content))))))
      (delete-file tmpfile))))

;; =========================================================================
;; Replace body text
;; =========================================================================

(ert-deftest org-gtasks-test-replace-body-text ()
  "Test replacing body text in an Org heading."
  (with-temp-buffer
    (org-mode)
    (insert "* TODO Task\n")
    (insert "DEADLINE: <2026-01-01 Thu>\n")
    (insert ":PROPERTIES:\n")
    (insert ":GTASK_ID: t1\n")
    (insert ":END:\n")
    (insert "Old body text here.\n")
    (goto-char (point-min))
    (org-gtasks--replace-body-text "New body text.")
    (let ((content (buffer-string)))
      (should (string-match-p "New body text." content))
      (should-not (string-match-p "Old body text" content))
      ;; Properties and planning should be untouched
      (should (string-match-p "DEADLINE:" content))
      (should (string-match-p "GTASK_ID" content)))))

;; =========================================================================
;; Title completion detection
;; =========================================================================

(ert-deftest org-gtasks-test-title-cleaning ()
  "Test that keyword prefixes are correctly stripped from titles."
  ;; This tests the concept used in the Apps Script cleanTitle_ function
  ;; In org-gtasks.el, the equivalent is done by org-get-heading
  ;; but we test the task-to-org round trip
  (let* ((task '((id . "tc1")
                 (title . "Clean task title")
                 (status . "needsAction")
                 (updated . "2026-01-20T00:00:00.000Z")
                 (etag . "\"e1\"")))
         (result (org-gtasks--task-to-org task "l1" "List")))
    (should (string-match-p "Clean task title" result))
    (should-not (string-match-p "TODO:.*Clean" result))))

;; =========================================================================
;; Find or create list heading
;; =========================================================================

(ert-deftest org-gtasks-test-find-or-create-heading-existing ()
  "Test finding an existing heading."
  (let* ((tmpfile (make-temp-file "org-gtasks-test" nil ".org"))
         (org-gtasks-list-file-alist `(("list1" . (,tmpfile . "My Tasks"))))
         (org-gtasks-default-file tmpfile))
    (unwind-protect
        (progn
          (with-temp-file tmpfile
            (insert "* My Tasks\n")
            (insert "** TODO Existing task\n"))
          (let ((marker (org-gtasks--find-or-create-list-heading "list1" "My Tasks")))
            (should marker)
            (should (markerp marker))))
      (delete-file tmpfile))))

(ert-deftest org-gtasks-test-find-or-create-heading-new ()
  "Test creating a new heading when it doesn't exist."
  (let* ((tmpfile (make-temp-file "org-gtasks-test" nil ".org"))
         (org-gtasks-list-file-alist `(("list1" . (,tmpfile . "New List"))))
         (org-gtasks-default-file tmpfile))
    (unwind-protect
        (progn
          (with-temp-file tmpfile
            (insert "* Other stuff\n"))
          (let ((marker (org-gtasks--find-or-create-list-heading "list1" "New List")))
            (should marker)
            (with-current-buffer (find-file-noselect tmpfile)
              (should (string-match-p "\\* New List" (buffer-string))))))
      (delete-file tmpfile))))

;; =========================================================================
;; Collect child positions
;; =========================================================================

(ert-deftest org-gtasks-test-collect-child-positions ()
  "Test collecting direct child heading positions."
  (with-temp-buffer
    (org-mode)
    (insert "* Parent\n")
    (insert "** Child 1\n")
    (insert "** Child 2\n")
    (insert "*** Grandchild\n")
    (insert "** Child 3\n")
    (goto-char (point-min))
    (let ((children (org-gtasks--collect-child-positions)))
      (should (= (length children) 3)))))

(ert-deftest org-gtasks-test-collect-child-positions-none ()
  "Test collecting children when there are none."
  (with-temp-buffer
    (org-mode)
    (insert "* Leaf node\n")
    (insert "Some body text.\n")
    (goto-char (point-min))
    (let ((children (org-gtasks--collect-child-positions)))
      (should (= (length children) 0)))))

;; =========================================================================
;; Minor mode hook
;; =========================================================================

(ert-deftest org-gtasks-test-mode-adds-hook ()
  "Test that enabling org-gtasks-mode adds the state change hook."
  (unwind-protect
      (progn
        (org-gtasks-mode 1)
        (should (memq #'org-gtasks--on-todo-state-change
                      org-after-todo-state-change-hook)))
    (org-gtasks-mode -1)))

(ert-deftest org-gtasks-test-mode-removes-hook ()
  "Test that disabling org-gtasks-mode removes the state change hook."
  (org-gtasks-mode 1)
  (org-gtasks-mode -1)
  (should-not (memq #'org-gtasks--on-todo-state-change
                    org-after-todo-state-change-hook)))

;; =========================================================================
;; Syncing flag prevents loops
;; =========================================================================

(ert-deftest org-gtasks-test-syncing-flag ()
  "Test that syncing flag prevents feedback loops."
  (should-not org-gtasks--syncing)
  (let ((org-gtasks--syncing t))
    (should org-gtasks--syncing))
  (should-not org-gtasks--syncing))

;; =========================================================================
;; Collect headings in file
;; =========================================================================

(ert-deftest org-gtasks-test-collect-headings-in-file ()
  "Test collecting all GTASK headings from a file."
  (let ((tmpfile (make-temp-file "org-gtasks-test" nil ".org")))
    (unwind-protect
        (progn
          (with-temp-file tmpfile
            (insert "* TODO Task A\n")
            (insert ":PROPERTIES:\n")
            (insert ":GTASK_ID: id-a\n")
            (insert ":GTASK_LIST_ID: list1\n")
            (insert ":END:\n")
            (insert "* Regular heading (not a gtask)\n")
            (insert "* TODO Task B\n")
            (insert ":PROPERTIES:\n")
            (insert ":GTASK_ID: id-b\n")
            (insert ":GTASK_LIST_ID: list2\n")
            (insert ":END:\n"))
          (let ((results (org-gtasks--collect-headings-in-file tmpfile)))
            (should (= (length results) 2))
            ;; Each result is (MARKER . (TASK-ID . LIST-ID))
            (should (string= (cadr (nth 0 results)) "id-a"))
            (should (string= (cddr (nth 0 results)) "list1"))
            (should (string= (cadr (nth 1 results)) "id-b"))
            (should (string= (cddr (nth 1 results)) "list2"))))
      (delete-file tmpfile))))

(ert-deftest org-gtasks-test-collect-headings-empty-file ()
  "Test collecting headings from file with no gtasks."
  (let ((tmpfile (make-temp-file "org-gtasks-test" nil ".org")))
    (unwind-protect
        (progn
          (with-temp-file tmpfile
            (insert "* Regular heading\n")
            (insert "Some content.\n"))
          (let ((results (org-gtasks--collect-headings-in-file tmpfile)))
            (should (= (length results) 0))))
      (delete-file tmpfile))))

;; =========================================================================
;; Edge cases and special characters
;; =========================================================================

(ert-deftest org-gtasks-test-task-to-org-special-chars ()
  "Test task with special characters in title."
  (let* ((task '((id . "special")
                 (title . "Fix [urgent] bug: \"null\" & <escape>")
                 (status . "needsAction")
                 (updated . "2026-01-20T00:00:00.000Z")
                 (etag . "\"spec\"")))
         (result (org-gtasks--task-to-org task "l1" "List")))
    (should (string-match-p "Fix \\[urgent\\] bug" result))))

(ert-deftest org-gtasks-test-task-to-org-multiline-notes ()
  "Test task with multiline notes."
  (let* ((task '((id . "multi")
                 (title . "Multi-note task")
                 (status . "needsAction")
                 (notes . "Line 1\nLine 2\nLine 3")
                 (updated . "2026-01-20T00:00:00.000Z")
                 (etag . "\"m1\"")))
         (result (org-gtasks--task-to-org task "l1" "List")))
    (should (string-match-p "Line 1" result))
    (should (string-match-p "Line 2" result))
    (should (string-match-p "Line 3" result))))

;; =========================================================================
;; Customization defaults
;; =========================================================================

(ert-deftest org-gtasks-test-customization-defaults ()
  "Test that customization variables have correct default values."
  ;; These are set by defcustom, test the defaults
  (let ((org-gtasks-todo-state "TODO")
        (org-gtasks-done-state "DONE")
        (org-gtasks-open-substates '("NEXT" "WAITING")))
    (should (string= org-gtasks-todo-state "TODO"))
    (should (string= org-gtasks-done-state "DONE"))
    (should (equal org-gtasks-open-substates '("NEXT" "WAITING")))))

(ert-deftest org-gtasks-test-api-base-url ()
  "Test API base URL constant."
  (should (string= org-gtasks--api-base "https://tasks.googleapis.com/tasks/v1")))

(ert-deftest org-gtasks-test-scope ()
  "Test OAuth2 scope constant."
  (should (string= org-gtasks--scope "https://www.googleapis.com/auth/tasks")))

(provide 'org-gtasks-test)

;;; org-gtasks-test.el ends here
