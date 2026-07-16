/* embemacs_pgtk_host.c --- host-owned GLib loop PGTK/Wayland sample.

   The host constructs an ordinary GTK window, starts Emacs on a main-thread
   fiber with embemacs_start, and then owns the top-level GMainLoop.  The
   PGTK xg_select gate resumes Emacs before GTK sources dispatch, so callbacks
   that touch Lisp still execute on the Emacs fiber stack.  */

#include <gtk/gtk.h>

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "embemacs.h"

static GtkWidget *host_window;
static GtkWidget *status_label;
static GMainLoop *host_loop;
static unsigned int host_ticks;
static int emacs_exit_code;

static void
write_sentinel (const char *environment, const char *contents)
{
  const char *path = getenv (environment);
  if (path != NULL)
    {
      FILE *file = fopen (path, "w");
      if (file != NULL)
        {
          fputs (contents, file);
          fclose (file);
        }
    }
}

static gboolean
host_tick (gpointer data)
{
  char text[128];
  char sentinel[64];

  (void) data;
  host_ticks++;
  snprintf (text, sizeof text, "Host GLib timer: %u", host_ticks);
  gtk_label_set_text (GTK_LABEL (status_label), text);
  snprintf (sentinel, sizeof sentinel, "host-ticks=%u\n", host_ticks);
  write_sentinel ("EMBEMACS_PGTK_HOST_SENTINEL", sentinel);
  return G_SOURCE_CONTINUE;
}

static void
ready_callback (void *context)
{
  (void) context;
  gtk_label_set_text (GTK_LABEL (status_label),
                      "Emacs ready; host owns the top-level GMainLoop");
  fputs ("embemacs-pgtk: ready callback\n", stderr);
}

static void
title_callback (const char *title, void *context)
{
  (void) context;
  char *host_title = g_strdup_printf ("embemacs - %s", title);
  gtk_window_set_title (GTK_WINDOW (host_window), host_title);
  fprintf (stderr, "embemacs-pgtk: title callback: %s\n", title);
  g_free (host_title);
}

static gboolean
quit_host_loop (gpointer data)
{
  (void) data;
  g_main_loop_quit (host_loop);
  return G_SOURCE_REMOVE;
}

static void
exit_callback (int exit_code, void *context)
{
  (void) context;
  emacs_exit_code = exit_code;
  fputs ("embemacs-pgtk: exit callback\n", stderr);
  if (getenv ("EMBEMACS_PGTK_KEEP_HOST_AFTER_EXIT") == NULL)
    g_main_loop_quit (host_loop);
}

static void
host_eval_result (bool success, const char *result, void *context)
{
  char text[256];
  char sentinel[320];

  (void) context;
  snprintf (text, sizeof text, "Host async eval: %s (%s)",
            success ? "ok" : "error", result);
  gtk_label_set_text (GTK_LABEL (status_label), text);
  snprintf (sentinel, sizeof sentinel, "success=%d\nresult=%s\n",
            success ? 1 : 0, result);
  write_sentinel ("EMBEMACS_PGTK_CALLBACK_SENTINEL", sentinel);
}

static void
host_error_result (bool success, const char *result, void *context)
{
  char sentinel[320];

  (void) context;
  snprintf (sentinel, sizeof sentinel, "success=%d\nresult=%s\n",
            success ? 1 : 0, result);
  write_sentinel ("EMBEMACS_PGTK_ERROR_SENTINEL", sentinel);
}

static void
queue_autotest_error (void)
{
  int rc = embemacs_eval_async_with_result (
    "(error \"expected PGTK async error\")", host_error_result, NULL);
  if (rc != EMBEMACS_OK)
    fprintf (stderr, "embemacs-pgtk: error eval queue failed: %d\n", rc);
}

static void
request_emacs_exit (void)
{
  int rc = embemacs_eval_async ("(save-buffers-kill-emacs)");
  if (rc != EMBEMACS_OK)
    {
      fprintf (stderr, "embemacs-pgtk: exit eval failed: %d\n", rc);
      emacs_exit_code = 1;
      g_idle_add (quit_host_loop, NULL);
    }
}

static void
quit_clicked (GtkButton *button, gpointer data)
{
  (void) button;
  (void) data;
  request_emacs_exit ();
}

static gboolean
window_delete (GtkWidget *widget, GdkEvent *event, gpointer data)
{
  (void) widget;
  (void) event;
  (void) data;
  request_emacs_exit ();
  return TRUE;
}

static void
host_button_clicked (GtkButton *button, gpointer data)
{
  int rc;

  (void) button;
  (void) data;
  rc = embemacs_eval_async_with_result (
    "(progn "
      "(set-frame-name \"Host async eval reached Emacs\") "
      "(sleep-for 0.2) "
      "(let ((buffer (generate-new-buffer \" *embemacs-process*\")) "
             "(worker "
              "(make-thread "
               "(lambda () "
                 "(sleep-for 0.1) "
                 "(dotimes (i 10000) (list i)) "
                 "'worker-ok) "
               "\"embemacs-worker\"))) "
        "(unwind-protect "
            "(let ((process "
                   "(make-process "
                    ":name \"embemacs-process\" "
                    ":buffer buffer "
                    ":command '(\"sh\" \"-c\" \"printf process-ok\") "
                    ":noquery t))) "
              "(while (process-live-p process) "
                "(accept-process-output process 0.1)) "
              "(accept-process-output process 0.1) "
              "(list :window-system window-system "
                    ":process (with-current-buffer buffer (buffer-string)) "
                    ":worker (thread-join worker) "
                    ":call-process "
                    "(call-process \"sh\" nil nil nil \"-c\" \"exit 0\"))) "
          "(kill-buffer buffer))))",
    host_eval_result, NULL);
  if (rc != EMBEMACS_OK)
    {
      char text[96];
      snprintf (text, sizeof text, "embemacs_eval_async failed: %d", rc);
      gtk_label_set_text (GTK_LABEL (status_label), text);
    }
}

static gboolean
autotest_eval (gpointer data)
{
  host_button_clicked (GTK_BUTTON (data), NULL);
  return G_SOURCE_REMOVE;
}

static int autotest_initial_width;
static int autotest_initial_height;

static int
queue_frame_probe (embemacs_eval_callback callback, void *context)
{
  return embemacs_eval_async_with_result (
    "(list window-system (frame-pixel-width) (frame-pixel-height))",
    callback, context);
}

static bool
parse_frame_probe (const char *result, int *width, int *height)
{
  char system[32];
  return sscanf (result, "(%31s %d %d)", system, width, height) == 3
         && strcmp (system, "pgtk") == 0;
}

static void
autotest_resized_frame (bool success, const char *result, void *context)
{
  char sentinel[160];
  int width;
  int height;

  (void) context;
  if (!success || !parse_frame_probe (result, &width, &height))
    {
      fprintf (stderr, "embemacs-pgtk: resized frame probe failed: %s\n",
               result);
      return;
    }

  fprintf (stderr, "embemacs-pgtk: resized frame probe: %dx%d\n",
           width, height);
  snprintf (sentinel, sizeof sentinel,
            "window-system=pgtk\n"
            "initial-frame-pixels=%dx%d\n"
            "resized-frame-pixels=%dx%d\n",
            autotest_initial_width, autotest_initial_height, width, height);
  write_sentinel ("EMBEMACS_PGTK_EMACS_SENTINEL", sentinel);
}

static gboolean
autotest_resize (gpointer data)
{
  int rc;

  /* A tiling Wayland compositor may ignore gtk_window_resize.  Changing the
     host sidebar width deterministically reallocates the embedded slot while
     leaving top-level geometry under compositor control.  sleep-for yields
     through xg_select so GTK can deliver the resulting size allocation before
     the second probe reads it.  */
  gtk_widget_set_size_request (GTK_WIDGET (data), 380, -1);
  fputs ("embemacs-pgtk: host layout resize requested\n", stderr);
  rc = embemacs_eval_async_with_result (
    "(progn (sleep-for 0.3) "
      "(list window-system (frame-pixel-width) (frame-pixel-height)))",
    autotest_resized_frame, NULL);
  if (rc != EMBEMACS_OK)
    fprintf (stderr, "embemacs-pgtk: resized frame probe queue failed: %d\n",
             rc);
  return G_SOURCE_REMOVE;
}

static void
autotest_initial_frame (bool success, const char *result, void *context)
{
  if (!success
      || !parse_frame_probe (result, &autotest_initial_width,
                             &autotest_initial_height))
    {
      fprintf (stderr, "embemacs-pgtk: initial frame probe failed: %s\n",
               result);
      return;
    }

  fprintf (stderr, "embemacs-pgtk: initial frame probe: %dx%d\n",
           autotest_initial_width, autotest_initial_height);
  g_timeout_add (300, autotest_resize, context);
}

int
main (int argc, char **argv)
{
  GtkWidget *root;
  GtkWidget *sidebar;
  GtkWidget *embed_parent;
  GtkWidget *title;
  GtkWidget *description;
  GtkWidget *host_button;
  GtkWidget *quit_button;
  int gtk_argc = argc;
  char **gtk_argv = argv;
  int rc;
  const char *emacs_argv[] = {
    argv[0],
    "-Q",
    "--no-splash",
    "--no-x-resources",
    "--eval",
    "(progn "
      "(menu-bar-mode -1) "
      "(tool-bar-mode -1) "
      "(set-frame-name \"Embedded Emacs - PGTK/Wayland fiber\") "
      "(switch-to-buffer (get-buffer-create \"*embemacs PGTK demo*\")) "
      "(erase-buffer) "
      "(insert "
        "\"embemacs on Linux\\n\\n\" "
        "\"This PGTK frame is embedded in a GTK host whose top-level "
        "GMainLoop is host-owned.\\n\\n\" "
        "\"Emacs runs on a main-thread fiber. A high-priority GLib select "
        "gate resumes the fiber before GTK callbacks dispatch.\\n\") "
      "(goto-char (point-min)) "
      "(when (getenv \"EMBEMACS_PGTK_STRESS\") "
        "(set-frame-size nil 90 30) "
        "(set-frame-position nil 25 25) "
        "(tool-bar-mode 1) "
        "(tool-bar-mode -1) "
        "(set-frame-parameter nil 'icon-type t) "
        "(set-frame-parameter nil 'sticky t) "
        "(set-frame-parameter nil 'sticky nil) "
        "(set-frame-parameter nil 'undecorated t) "
        "(set-frame-parameter nil 'undecorated nil) "
        "(set-frame-parameter nil 'z-group 'above) "
        "(set-frame-parameter nil 'z-group nil) "
        "(let ((other (make-frame "
                       "'((name . \"embemacs secondary frame\") "
                         "(visibility . nil))))) "
          "(delete-frame other))) "
      "(message \"embemacs PGTK fiber sample is ready\"))",
    NULL
  };
  int emacs_argc = (int) (sizeof emacs_argv / sizeof emacs_argv[0]) - 1;

  gtk_disable_setlocale ();
  gtk_init (&gtk_argc, &gtk_argv);

  host_loop = g_main_loop_new (NULL, FALSE);
  host_window = gtk_window_new (GTK_WINDOW_TOPLEVEL);
  gtk_window_set_title (GTK_WINDOW (host_window),
                        "embemacs - Linux PGTK/Wayland fiber host");
  gtk_window_set_default_size (GTK_WINDOW (host_window), 1200, 760);
  g_signal_connect (host_window, "delete-event",
                    G_CALLBACK (window_delete), NULL);

  root = gtk_box_new (GTK_ORIENTATION_HORIZONTAL, 0);
  gtk_container_add (GTK_CONTAINER (host_window), root);

  sidebar = gtk_box_new (GTK_ORIENTATION_VERTICAL, 14);
  gtk_widget_set_size_request (sidebar, 280, -1);
  gtk_container_set_border_width (GTK_CONTAINER (sidebar), 20);
  gtk_box_pack_start (GTK_BOX (root), sidebar, FALSE, FALSE, 0);

  title = gtk_label_new (NULL);
  gtk_label_set_markup (GTK_LABEL (title),
                        "<span size='x-large' weight='bold'>embemacs</span>");
  gtk_label_set_xalign (GTK_LABEL (title), 0.0f);
  gtk_box_pack_start (GTK_BOX (sidebar), title, FALSE, FALSE, 0);

  description = gtk_label_new (
    "Linux sample\nPGTK backend\nWayland compositor\nHost-owned GMainLoop\n"
    "Main-thread Emacs fiber");
  gtk_label_set_xalign (GTK_LABEL (description), 0.0f);
  gtk_label_set_yalign (GTK_LABEL (description), 0.0f);
  gtk_box_pack_start (GTK_BOX (sidebar), description, FALSE, FALSE, 0);

  status_label = gtk_label_new ("Starting Emacs fiber...");
  gtk_label_set_xalign (GTK_LABEL (status_label), 0.0f);
  gtk_label_set_line_wrap (GTK_LABEL (status_label), TRUE);
  gtk_box_pack_start (GTK_BOX (sidebar), status_label, FALSE, FALSE, 0);

  host_button = gtk_button_new_with_label ("Async eval on Emacs fiber");
  g_signal_connect (host_button, "clicked",
                    G_CALLBACK (host_button_clicked), NULL);
  gtk_box_pack_start (GTK_BOX (sidebar), host_button, FALSE, FALSE, 0);

  quit_button = gtk_button_new_with_label ("Quit embedded Emacs");
  g_signal_connect (quit_button, "clicked", G_CALLBACK (quit_clicked), NULL);
  gtk_box_pack_end (GTK_BOX (sidebar), quit_button, FALSE, FALSE, 0);

  embed_parent = gtk_box_new (GTK_ORIENTATION_VERTICAL, 0);
  gtk_widget_set_hexpand (embed_parent, TRUE);
  gtk_widget_set_vexpand (embed_parent, TRUE);
  gtk_box_pack_start (GTK_BOX (root), embed_parent, TRUE, TRUE, 0);

  gtk_widget_show_all (host_window);
  g_timeout_add (250, host_tick, NULL);

  embemacs_set_embed_parent_widget (embed_parent);
  rc = embemacs_set_ready_callback (ready_callback, NULL);
  if (rc == EMBEMACS_OK)
    rc = embemacs_set_title_callback (title_callback, NULL);
  if (rc == EMBEMACS_OK)
    rc = embemacs_set_exit_callback (exit_callback, NULL);
  if (rc != EMBEMACS_OK)
    {
      fprintf (stderr, "embemacs-pgtk: callback setup failed: %d\n", rc);
      return 1;
    }

  rc = embemacs_start (emacs_argc, (char **) emacs_argv);
  if (rc != EMBEMACS_OK)
    {
      fprintf (stderr, "embemacs-pgtk: embemacs_start failed: %d\n", rc);
      return 1;
    }

  if (getenv ("EMBEMACS_PGTK_AUTOTEST") != NULL)
    {
      /* Queue one request from the host stack before the top-level loop, then
         queue the success probe from a host GLib callback after it starts.  */
      queue_autotest_error ();
      rc = queue_frame_probe (autotest_initial_frame, sidebar);
      if (rc != EMBEMACS_OK)
        {
          fprintf (stderr, "embemacs-pgtk: initial frame probe queue failed: %d\n",
                   rc);
          return 1;
        }
      g_timeout_add (100, autotest_eval, host_button);
    }

  fputs ("embemacs-pgtk: embemacs_start returned; host entering GMainLoop\n",
         stderr);
  g_main_loop_run (host_loop);
  fputs ("embemacs-pgtk: host GMainLoop returned\n", stderr);
  g_main_loop_unref (host_loop);
  return emacs_exit_code;
}
