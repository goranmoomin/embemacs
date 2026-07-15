/* embemacs_host.m --- RECOMMENDED host that owns the run loop and embeds
   Emacs in fiber mode.

   Role: this is the recommended fiber host.  The HOST keeps ownership of
   NSApplication, its delegate, and the top-level [NSApp run] loop.  Emacs
   is started with embemacs_start(), which RETURNS: Emacs runs on an
   internal fiber on the main thread and is driven by the host's run loop
   (appdefined events posted by the ns port resume the fiber from a
   local NSEvent monitor).  Contrast embemacs_driver.m, the legacy
   blocking host where Emacs owns the run loop.

   Steps:
     1. Instantiate a plain shared NSApplication.
     2. Install the HOST's own AppDelegate; call [NSApp run] as the LAST
        line of main() -- the host's own top-level loop.
     3. In applicationDidFinishLaunching: create the host window (a host
        label + an emacsHost view Emacs renders into), start a host NSTimer
        that proves the host loop stays live, set the embed parent view,
        then call embemacs_start() which returns at Emacs's first idle.

   Tests may append one --eval form by setting EMBEMACS_EXTRA_EVAL, and
   may exercise the post-start async-eval API by setting
   EMBEMACS_ASYNC_EVAL and/or EMBEMACS_RESULT_EVAL (queued 2s after
   start; the result-callback variant logs its outcome).  */

#import <AppKit/AppKit.h>
#include <assert.h>
#include <stdlib.h>
#include "embemacs.h"

/* Result callback for the EMBEMACS_RESULT_EVAL test hook.  Logs in a
   greppable form; runs on the main thread, on the Emacs fiber stack.  */
static void
host_eval_result (bool success, const char *result, void *context)
{
  (void)context;
  NSLog (@"embemacs eval result: success=%d value=%s", (int) success, result);
}

@interface FiberHostWindowDelegate : NSObject <NSWindowDelegate>
@end

/* Host-owned app delegate.  Proves Emacs does not take the delegate in
   fiber mode (Emacs must not steal it, since the host owns [NSApp run]).  */
@interface FiberHostAppDelegate : NSObject <NSApplicationDelegate>
@property (nonatomic, strong) NSWindow *window;
@property (nonatomic, strong) NSView *emacsHost;
@property (nonatomic, strong) NSTextField *label;
@property (nonatomic, assign) NSInteger ticks;
@property (nonatomic, strong) NSTimer *tickTimer;
@property (nonatomic, strong) FiberHostWindowDelegate *hostWindowDelegate;
@property (nonatomic, assign) NSRect lastHostBounds;
@property (nonatomic, assign) BOOL emacsRunning;
@property (nonatomic, assign) BOOL emacsExited;
@end

/* Notification callbacks.  All run on the main thread, on the Emacs
   fiber stack: log (greppable by tests), and return promptly.  */

static void
host_emacs_ready (void *context)
{
  (void)context;
  NSLog (@"embemacs ready");
}

static void
host_emacs_title (const char *title, void *context)
{
  FiberHostAppDelegate *self = (__bridge FiberHostAppDelegate *) context;
  NSString *str = [NSString stringWithUTF8String:title];

  NSLog (@"embemacs title: %s", title);
  if (str != nil)
    [self.window setTitle:str];
}

static void
host_emacs_exit (int exit_code, void *context)
{
  FiberHostAppDelegate *self = (__bridge FiberHostAppDelegate *) context;

  NSLog (@"embemacs exited: code=%d", exit_code);
  self.emacsExited = YES;
  /* Emacs is gone; defer app termination to the host run loop (this
     callback is Emacs's final act on the fiber stack).  */
  dispatch_async (dispatch_get_main_queue (), ^{
      if (exit_code == 0)
        [NSApp terminate:nil];
      else
        exit (exit_code);
    });
}

/* True while Emacs should decide quit policy (graceful-quit gate for
   window close and Cmd-Q / app termination).  */
static BOOL
host_emacs_owns_quit (void)
{
  FiberHostAppDelegate *app = (FiberHostAppDelegate *)[NSApp delegate];

  return [app isKindOfClass:[FiberHostAppDelegate class]]
    && app.emacsRunning && !app.emacsExited;
}

@implementation FiberHostWindowDelegate

- (BOOL)windowShouldClose:(NSWindow *)sender
{
  (void)sender;
  if (!host_emacs_owns_quit ())
    return YES;
  NSLog (@"host: window close routed to save-buffers-kill-emacs");
  embemacs_eval_async ("(save-buffers-kill-emacs)");
  return NO;
}

@end

@implementation FiberHostAppDelegate

- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)sender
{
  (void)sender;
  if (!host_emacs_owns_quit ())
    return NSTerminateNow;
  NSLog (@"host: termination routed to save-buffers-kill-emacs");
  embemacs_eval_async ("(save-buffers-kill-emacs)");
  return NSTerminateCancel;
}

- (void)layoutHostViews
{
  NSView *content = [self.window contentView];
  NSRect bounds = [content bounds];
  CGFloat labelHeight = 24;

  [self.label setFrame:NSMakeRect (0, NSHeight (bounds) - labelHeight,
                                    NSWidth (bounds), labelHeight)];
  [self.emacsHost setFrame:NSMakeRect (0, 0, NSWidth (bounds),
                                        NSHeight (bounds) - labelHeight)];
}

- (void)applicationDidFinishLaunching:(NSNotification *)note
{
  (void)note;

  NSUInteger style = (NSWindowStyleMaskTitled
                      | NSWindowStyleMaskResizable
                      | NSWindowStyleMaskMiniaturizable
                      | NSWindowStyleMaskClosable);
  NSWindow *hostWindow = [[NSWindow alloc]
      initWithContentRect:NSMakeRect (120, 120, 900, 640)
                styleMask:style
                  backing:NSBackingStoreBuffered
                    defer:NO];
  [hostWindow setTitle:@"embemacs fiber host"];
  self.hostWindowDelegate = [[FiberHostWindowDelegate alloc] init];
  [hostWindow setDelegate:self.hostWindowDelegate];
  self.window = hostWindow;

  NSView *content = [hostWindow contentView];
  [content setWantsLayer:YES];

  NSView *emacsHost = [[NSView alloc] initWithFrame:NSZeroRect];
  [emacsHost setAutoresizingMask:(NSViewWidthSizable
                                   | NSViewHeightSizable)];
  [emacsHost setWantsLayer:YES];
  [content addSubview:emacsHost];
  self.emacsHost = emacsHost;

  NSTextField *label = [[NSTextField alloc] initWithFrame:NSZeroRect];
  [label setBezeled:NO];
  [label setDrawsBackground:NO];
  [label setEditable:NO];
  [label setSelectable:NO];
  [label setAlignment:NSTextAlignmentCenter];
  [label setStringValue:@"host run loop alive: 0 ticks"];
  [label setAutoresizingMask:NSViewWidthSizable | NSViewMinYMargin];
  [content addSubview:label positioned:NSWindowAbove relativeTo:emacsHost];
  self.label = label;
  [self layoutHostViews];

  [hostWindow makeKeyAndOrderFront:nil];
  [NSApp activateIgnoringOtherApps:YES];

  /* Host run-loop liveness probe: a repeating 1s timer that updates the
     host-owned label.  Uses a weak reference so the timer->block->self
     retain cycle is broken (and we invalidate it on termination too).
     Only the label changes every tick; layoutHostViews runs when the
     content-view bounds actually change.  */
  self.ticks = 0;
  self.lastHostBounds = [content bounds];
  __weak FiberHostAppDelegate *weakSelf = self;
  self.tickTimer = [NSTimer scheduledTimerWithTimeInterval:1.0
                                                    repeats:YES
                                                      block:^(NSTimer *t) {
      (void)t;
      FiberHostAppDelegate *s = weakSelf;
      if (s == nil)
        return;
      s.ticks += 1;
      NSRect bounds = [[s.window contentView] bounds];
      if (!NSEqualRects (bounds, s.lastHostBounds))
        {
          s.lastHostBounds = bounds;
          [s layoutHostViews];
        }
      [s.label setStringValue:
          [NSString stringWithFormat:@"host run loop alive: %ld ticks",
                                       (long)s.ticks]];
    }];

  /* Tell the ns port to create its EmacsView inside our host view.  */
  embemacs_set_embed_parent_view (emacsHost);

  /* Register notification callbacks before starting Emacs, so even an
     exit during startup is reported.  With the exit callback set,
     kill-emacs terminates the fiber and notifies us instead of calling
     exit(); the ready and title callbacks feed the host UI.  */
  embemacs_set_ready_callback (host_emacs_ready, (__bridge void *) self);
  embemacs_set_title_callback (host_emacs_title, (__bridge void *) self);
  embemacs_set_exit_callback (host_emacs_exit, (__bridge void *) self);

  /* Build argv for Emacs: executable path first (for pdump/discovery),
     then quiet-startup flags.  */
  NSString *exePath = [[NSBundle mainBundle] executablePath];
  if (!exePath)
    exePath = [[[NSProcessInfo processInfo] arguments] firstObject];

  const char *extra_eval = getenv ("EMBEMACS_EXTRA_EVAL");
  const char *argv_emacs[16];
  size_t argc = 0;
#define PUSH(arg) do { \
    assert (argc + 1 < sizeof (argv_emacs) / sizeof (argv_emacs[0])); \
    argv_emacs[argc++] = (arg); \
  } while (0)

  PUSH ([exePath fileSystemRepresentation]);
  PUSH ("-Q");
  PUSH ("--no-splash");
  PUSH ("--no-x-resources");
  if (extra_eval != NULL && extra_eval[0] != '\0')
    {
      PUSH ("--eval");
      PUSH (extra_eval);
    }
  argv_emacs[argc] = NULL;
#undef PUSH

  /* Start Emacs on its fiber; returns at Emacs's first idle yield, or a
     negative EMBEMACS_ERR_* code (see embemacs.h) on a logged
     precondition/platform/resource failure.  A nonzero return means Emacs
     is NOT running; do not pretend it is embedded.  */
  int rc = embemacs_start (argc, (char **) argv_emacs);
  NSLog (@"embemacs_start returned %d", rc);
  self.emacsRunning = (rc == EMBEMACS_OK);
  if (rc != EMBEMACS_OK)
    {
      [self.label setTextColor:[NSColor systemRedColor]];
      [self.label setStringValue:
          [NSString stringWithFormat:
               @"embemacs_start FAILED (code %d): Emacs not embedded", rc]];
      return;
    }

  /* The host owns focus policy, so it chooses when the embedded EmacsView
     should become first responder.  */
  Class emacsViewClass = NSClassFromString (@"EmacsView");
  for (NSView *subview in [emacsHost subviews])
    if (emacsViewClass != Nil && [subview isKindOfClass:emacsViewClass])
      {
        [hostWindow makeFirstResponder:subview];
        break;
      }

  /* Async-eval test hooks: queue the forms well after startup so they
     exercise the steady-state wake path, not startup argv.  */
  const char *async_eval = getenv ("EMBEMACS_ASYNC_EVAL");
  const char *result_eval = getenv ("EMBEMACS_RESULT_EVAL");
  if ((async_eval != NULL && async_eval[0] != '\0')
      || (result_eval != NULL && result_eval[0] != '\0'))
    [NSTimer scheduledTimerWithTimeInterval:2.0
                                    repeats:NO
                                      block:^(NSTimer *t) {
        (void)t;
        if (async_eval != NULL && async_eval[0] != '\0')
          NSLog (@"embemacs_eval_async returned %d",
                 embemacs_eval_async (async_eval));
        if (result_eval != NULL && result_eval[0] != '\0')
          NSLog (@"embemacs_eval_async_with_result returned %d",
                 embemacs_eval_async_with_result (result_eval,
                                                  host_eval_result, NULL));
      }];

  NSLog (@"NSApp class is %@", NSStringFromClass ([NSApp class]));
  NSLog (@"host window delegate still host-owned: %@",
         ([self.window delegate] == self.hostWindowDelegate) ? @"YES" : @"NO");
  NSLog (@"host window delegate class is %@",
         NSStringFromClass ([[self.window delegate] class]));
  NSLog (@"embemacs_start returned; host still owns the loop");
}

- (void)applicationWillTerminate:(NSNotification *)note
{
  (void)note;
  [self.tickTimer invalidate];
  self.tickTimer = nil;
}

@end

int
main (int argc, const char *argv[])
{
  (void)argc; (void)argv;

  /* 1. Use a plain NSApplication.  Fiber-mode appdefined handling is
        installed by libemacs as a local event monitor.  */
  NSApplication *app = [NSApplication sharedApplication];

  /* 2. Host owns the activation policy, the app delegate, and the run
        loop.  [NSApp run] is the LAST line of main().  */
  [app setActivationPolicy:NSApplicationActivationPolicyRegular];
  [app setDelegate:[[FiberHostAppDelegate alloc] init]];

  [NSApp run];
  return 0;
}
