/* embemacs_driver.m --- legacy BLOCKING host that embeds Emacs (ns port)
   inside an NSView.

   Role: this is the legacy blocking driver (Emacs owns the run loop via
   emacs_main on the main thread).  It is also the dump driver used by
   `make pdmp`.  For a host that keeps ownership of [NSApp run], use
   embemacs_host.m (the recommended fiber host) instead.

   Uses the SOURCE-LEVEL embed (see API-DESIGN.md): the ns port
   has been patched so that, when embemacs_embed_parent_view is set before
   emacs_main() is called, Emacs creates its EmacsView directly as a subview
   of that parent view and NEVER creates an EmacsWindow.  So no separate
   top-level window can ever appear, and redisplay targets the host window
   (which we own and make the EmacsView a delegate of, so windowDidExpose:
   drives FRAME_VISIBLE normally).

   Steps:
     1. Instantiate the shared NSApplication as an EmacsApp (mandatory: the
        ns port mediates the run loop via -[EmacsApp sendEvent]).
     2. Create the host NSWindow + content NSView.
     3. embemacs_set_embed_parent_view(hostContentView).
     4. emacs_main() on the main thread.  ns_term_init's [NSApp run] creates
        the frame inside our view; then the command loop pumps the shared
        run loop.  Returns when Emacs exits.  */

#import <AppKit/AppKit.h>
#include <assert.h>
#include "embemacs.h"

int
main (int argc, const char *argv[])
{
  /* Raw pass-through for batch/dump, e.g.
       ./embemacs --temacs=pdump --batch -l loadup
     or ./embemacs --version.  No display is initialised in this path.  */
  if (argc > 1)
    return emacs_main (argc, (char **)argv);

  /* 1. NSApp must be an EmacsApp: the ns port intercepts the run loop in
        -[EmacsApp sendEvent] (nsterm.m); a plain NSApplication would never
        trigger Emacs's ns_select/ns_send_appdefined path.  */
  Class emacsAppClass = NSClassFromString (@"EmacsApp");
  if (!emacsAppClass)
    {
      fprintf (stderr, "embemacs: EmacsApp class not found (libemacs.dylib "
                       "not linked?)\n");
      return 1;
    }
  NSApplication *app = [emacsAppClass sharedApplication];
  [app setActivationPolicy:NSApplicationActivationPolicyRegular];
  /* Do NOT call [app run] ourselves: Emacs owns the run loop (its
     ns_term_init performs the first [NSApp run]).  */

  /* 2. Host window + content view that Emacs will live inside.  */
  NSUInteger style = (NSWindowStyleMaskTitled
                      | NSWindowStyleMaskResizable
                      | NSWindowStyleMaskMiniaturizable
                      | NSWindowStyleMaskClosable);
  NSWindow *hostWindow = [[NSWindow alloc]
      initWithContentRect:NSMakeRect (120, 120, 900, 640)
                styleMask:style
                  backing:NSBackingStoreBuffered
                    defer:NO];
  [hostWindow setTitle:@"embemacs — Emacs inside an NSView"];
  NSView *host = [hostWindow contentView];
  [host setWantsLayer:YES];
  [hostWindow makeKeyAndOrderFront:nil];
  [NSApp activateIgnoringOtherApps:YES];

  /* 3. Tell the ns port to create its EmacsView inside our host view.  */
  embemacs_set_embed_parent_view (host);
  NSLog (@"embemacs: embed parent view set; calling emacs_main");

  /* 4. Hand off to Emacs on this (main) thread.  */
  NSString *exePath = [[NSBundle mainBundle] executablePath];
  if (!exePath)
    exePath = [[[NSProcessInfo processInfo] arguments] firstObject];

  const char *extra = getenv ("EMBED_DEBUG_BG") ? "--eval" : NULL;
  const char *extra2 =
      getenv ("EMBED_DEBUG_BG")
          ? "(run-with-timer"
            "  3 nil"
            "  (lambda ()"
            "    (with-temp-file \"/tmp/embemacs_state.txt\""
            "     (insert (pp-to-string"
            "      (list (cons 'nframes (length (frame-list)))"
            "            (cons 'frame-titles"
            "                  (mapcar (lambda (fr) (frame-parameter fr 'name))"
            "                          (frame-list)))"
            "            (cons 'visible (frame-parameter nil 'visible)))))))"
          : NULL;

  const char *argv_emacs[16];
  size_t emacs_argc = 0;
#define PUSH(arg) do { \
    assert (emacs_argc + 1 < sizeof (argv_emacs) / sizeof (argv_emacs[0])); \
    argv_emacs[emacs_argc++] = (arg); \
  } while (0)

  PUSH ([exePath fileSystemRepresentation]);
  PUSH ("--no-splash");
  PUSH ("-Q");
  PUSH ("--no-x-resources");
  if (extra != NULL && extra2 != NULL)
    {
      PUSH (extra);
      PUSH (extra2);
    }
  argv_emacs[emacs_argc] = NULL;
#undef PUSH

  int rc = emacs_main (emacs_argc, (char **)argv_emacs);
  NSLog (@"embemacs: emacs_main returned %d", rc);
  return rc;
}
