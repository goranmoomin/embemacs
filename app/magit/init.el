;;; init.el --- Init for the embedded Magit app -*- lexical-binding: t; -*-

;; Loaded via --load by the Magit host (magit_host.m).  Adds the bundled
;; package store to `load-path', opens magit-status for MAGIT_DIR, and
;; binds `q' in status buffers to quit Emacs, which reaches the host
;; through its exit callback and terminates the app.  Unlike the
;; standalone magit-launch script this init never touches frame
;; geometry, visibility, or app activation: the host owns the window.

(setq inhibit-startup-screen t
      initial-scratch-message nil
      make-backup-files nil
      create-lockfiles nil
      auto-save-default nil
      auto-save-list-file-prefix nil
      ring-bell-function 'ignore
      use-dialog-box nil)

;; Let the host window title track the current buffer (the embedded
;; frame reports title changes to the host instead of retitling).
(setq frame-title-format '("%b"))

;; --- Load-path from the bundled package store ---------------------------

(let ((elpa (getenv "MAGIT_ELPA_DIR")))
  (when (and elpa (file-directory-p elpa))
    (dolist (dir (directory-files elpa t "\\`[^.]"))
      (when (file-directory-p dir)
        (add-to-list 'load-path dir)))))

(require 'magit)

;; with-editor (magit commit/rebase flows) must run the bundled
;; emacsclient, not whatever PATH finds.
(let ((client (getenv "MAGIT_EMACSCLIENT")))
  (when (and client (file-executable-p client))
    (setq with-editor-emacsclient-executable client)))

;; --- `q' in status buffers quits the app --------------------------------

(defun magit-app-quit (&rest _)
  "Kill Emacs (bound as a status buffer's bury function)."
  (save-buffers-kill-emacs))

;; --- Open files read-only; allow editing in magit's own buffers ---------

;; Every file opens in view-mode (read-only, `q' buries).  Magit buffers
;; that need editing (commit messages, rebase todo) are handled by
;; `with-editor-mode', which runs after our find-file-hook -- so we
;; disable view-mode there.
(defun magit-app--view-only-files ()
  "Turn on view-mode for the just-visited file."
  (when buffer-file-name
    (view-mode 1)))

;; Rebind `q' in view-mode to `quit-window' (bury) instead of `View-quit'
;; (which would disable view-mode, leaving the buffer writable on revisit).
(with-eval-after-load 'view
  (keymap-set view-mode-map "q" #'quit-window))

(defun magit-app--allow-editing-with-editor-buffers ()
  "Disable view-mode in buffers controlled by `with-editor'."
  (when (bound-and-true-p with-editor-mode)
    (view-mode -1)))

(add-hook 'find-file-hook #'magit-app--view-only-files)
(add-hook 'with-editor-mode-hook #'magit-app--allow-editing-with-editor-buffers)

;; --- Opening repositories ------------------------------------------------

(defun magit-app-open (dir)
  "Open a magit-status buffer for DIR.
Also called by the host when a folder is dropped on the app."
  (let ((default-directory (file-name-as-directory (expand-file-name dir))))
    ;; Bind `q' to quit only in status buffers; other magit buffers keep
    ;; the normal `q' (navigate back) behavior.
    (with-current-buffer (magit-status-setup-buffer default-directory)
      (setq-local magit-bury-buffer-function #'magit-app-quit))
    (delete-other-windows)))

(magit-app-open (or (getenv "MAGIT_DIR") default-directory))

;;; init.el ends here
