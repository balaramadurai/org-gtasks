;;; org-gtasks-test.el --- Tests for org-gtasks -*- lexical-binding: t; -*-

;;; Commentary:

;; ERT tests for org-gtasks pure/deterministic functions.

;;; Code:

(require 'ert)
(require 'org-gtasks)

;;; Status ↔ TODO conversion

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

(ert-deftest org-gtasks-test-todo-to-status ()
  "Test Org TODO keyword to Google Tasks status conversion."
  (let ((org-done-keywords '("DONE")))
    (should (string= (org-gtasks--todo-to-status "TODO") "needsAction"))
    (should (string= (org-gtasks--todo-to-status "DONE") "completed"))
    (should (string= (org-gtasks--todo-to-status "NEXT") "needsAction"))
    (should (string= (org-gtasks--todo-to-status "WAITING") "needsAction"))))

;;; RFC 3339 timestamp parsing

(ert-deftest org-gtasks-test-parse-rfc3339 ()
  "Test RFC 3339 timestamp parsing."
  (should (org-gtasks--parse-rfc3339 "2026-01-15T10:30:00.000Z"))
  (should-not (org-gtasks--parse-rfc3339 nil))
  (should-not (org-gtasks--parse-rfc3339 "")))

(ert-deftest org-gtasks-test-format-deadline ()
  "Test due date to Org DEADLINE formatting."
  (let ((result (org-gtasks--format-deadline "2026-01-15T00:00:00.000Z")))
    (should (string-match-p "^<2026-01-15" result))
    (should (string-match-p ">$" result)))
  (should-not (org-gtasks--format-deadline nil))
  (should-not (org-gtasks--format-deadline "")))

;;; Task-to-Org conversion

(ert-deftest org-gtasks-test-task-to-org ()
  "Test Google task to Org heading conversion."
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
    (should (string-match-p "^\\*\\* DONE Done task" result))))

(ert-deftest org-gtasks-test-task-to-org-no-due ()
  "Test task without due date."
  (let* ((task '((id . "task789")
                 (title . "Simple task")
                 (status . "needsAction")
                 (updated . "2026-01-20T14:22:00.000Z")
                 (etag . "\"ghi789\"")))
         (result (org-gtasks--task-to-org task "list1" "My Tasks")))
    (should (string-match-p "^\\*\\* TODO Simple task" result))
    (should-not (string-match-p "DEADLINE:" result))))

(ert-deftest org-gtasks-test-task-to-org-subtask ()
  "Test subtask conversion with parent."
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

;;; File/heading resolution

(ert-deftest org-gtasks-test-get-list-file ()
  "Test list-to-file resolution."
  (let ((org-gtasks-list-file-alist
         '(("list1" . "/tmp/tasks.org")
           ("list2" . ("/tmp/work.org" . "Work Tasks"))))
        (org-gtasks-default-file "/tmp/default.org"))
    (should (string= (org-gtasks--get-list-file "list1") "/tmp/tasks.org"))
    (should (string= (org-gtasks--get-list-file "list2") "/tmp/work.org"))
    (should (string= (org-gtasks--get-list-file "unknown") "/tmp/default.org"))))

(ert-deftest org-gtasks-test-get-list-heading ()
  "Test list-to-heading resolution."
  (let ((org-gtasks-list-file-alist
         '(("list1" . "/tmp/tasks.org")
           ("list2" . ("/tmp/work.org" . "Work Tasks")))))
    (should-not (org-gtasks--get-list-heading "list1"))
    (should (string= (org-gtasks--get-list-heading "list2") "Work Tasks"))
    (should-not (org-gtasks--get-list-heading "unknown"))))

;;; Org-to-task-data extraction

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
        (should (string= (alist-get 'status data) "needsAction"))))))

(provide 'org-gtasks-test)

;;; org-gtasks-test.el ends here
