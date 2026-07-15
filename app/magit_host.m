/* magit_host.m --- Magit as a native app: a fiber host whose whole UI is
   an embedded Emacs frame running magit-status.

   The host owns NSApplication, its window, and the [NSApp run] loop
   (fiber mode; see embemacs_host.m for the reference host and
   API-DESIGN.md for the model).  It resolves a git repository directory
   (MAGIT_DIR, the first command-line argument, a folder opened via
   Finder/dock drop, or an NSOpenPanel), starts Emacs with the bundled
   magit init file, and wires the notification callbacks: the window
   title tracks the Emacs frame title, and quitting (q in the status
   buffer, window close, Cmd-Q) flows through kill-emacs and the exit
   callback.

   Resource layout: in the Magit.app bundle, Resources/ holds
   magit-init.el, elpa/ (the vendored packages), lisp/ and etc/, with
   emacsclient next to the binary in MacOS/.  Run bare from app/build,
   the same pieces are found in the development tree.  */

#import <AppKit/AppKit.h>
#include <stdlib.h>
#include "embemacs.h"

/* Backslash-escape STR for splicing into an elisp string literal.  */
static NSString *
elisp_quote (NSString *str)
{
  NSString *s = [str stringByReplacingOccurrencesOfString:@"\\"
                                               withString:@"\\\\"];
  return [s stringByReplacingOccurrencesOfString:@"\""
                                      withString:@"\\\""];
}

@interface MagitWindowDelegate : NSObject <NSWindowDelegate>
@end

@interface MagitAppDelegate : NSObject <NSApplicationDelegate>
@property (nonatomic, strong) NSWindow *window;
@property (nonatomic, strong) NSView *emacsHost;
@property (nonatomic, strong) MagitWindowDelegate *windowDelegate;
@property (nonatomic, assign) BOOL emacsRunning;
@property (nonatomic, assign) BOOL emacsExited;
@property (nonatomic, copy) NSString *pendingOpenDir;
@end

static void
magit_emacs_ready (void *context)
{
  (void)context;
  NSLog (@"magit host: emacs ready");
}

static void
magit_emacs_title (const char *title, void *context)
{
  MagitAppDelegate *self = (__bridge MagitAppDelegate *) context;
  NSString *str = [NSString stringWithUTF8String:title];

  NSLog (@"embemacs title: %s", title);
  if (str != nil)
    [self.window setTitle:str];
}

static void
magit_emacs_exit (int exit_code, void *context)
{
  MagitAppDelegate *self = (__bridge MagitAppDelegate *) context;

  NSLog (@"embemacs exited: code=%d", exit_code);
  self.emacsExited = YES;
  dispatch_async (dispatch_get_main_queue (), ^{
      if (exit_code == 0)
        [NSApp terminate:nil];
      else
        exit (exit_code);
    });
}

static BOOL
magit_emacs_owns_quit (void)
{
  MagitAppDelegate *app = (MagitAppDelegate *)[NSApp delegate];

  return [app isKindOfClass:[MagitAppDelegate class]]
    && app.emacsRunning && !app.emacsExited;
}

@implementation MagitWindowDelegate

- (BOOL)windowShouldClose:(NSWindow *)sender
{
  (void)sender;
  if (!magit_emacs_owns_quit ())
    return YES;
  embemacs_eval_async ("(save-buffers-kill-emacs)");
  return NO;
}

@end

@implementation MagitAppDelegate

- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)sender
{
  (void)sender;
  if (!magit_emacs_owns_quit ())
    return NSTerminateNow;
  embemacs_eval_async ("(save-buffers-kill-emacs)");
  return NSTerminateCancel;
}

/* Finder "Open With" / dock drop.  Before Emacs starts this records the
   folder as the repository to open; afterwards it opens another
   magit-status buffer in the running Emacs.  */
- (BOOL)application:(NSApplication *)sender openFile:(NSString *)filename
{
  (void)sender;
  BOOL isDir = NO;

  if (![[NSFileManager defaultManager] fileExistsAtPath:filename
                                            isDirectory:&isDir] || !isDir)
    return NO;
  if (!self.emacsRunning)
    {
      self.pendingOpenDir = filename;
      return YES;
    }
  if (self.emacsExited)
    return NO;

  NSString *form = [NSString stringWithFormat:@"(magit-app-open \"%@\")",
                             elisp_quote (filename)];
  return embemacs_eval_async ([form UTF8String]) == EMBEMACS_OK;
}

/* Resolve the repository directory: MAGIT_DIR, then the first
   command-line argument, then a Finder-opened folder, then an open
   panel.  Returns nil if the user cancels.  */
- (NSString *)resolveRepoDir
{
  const char *env = getenv ("MAGIT_DIR");
  if (env != NULL && env[0] != '\0')
    return @(env);

  NSArray<NSString *> *args = [[NSProcessInfo processInfo] arguments];
  if ([args count] > 1 && ![args[1] hasPrefix:@"-"])
    {
      BOOL isDir = NO;
      if ([[NSFileManager defaultManager] fileExistsAtPath:args[1]
                                               isDirectory:&isDir] && isDir)
        return args[1];
    }

  if (self.pendingOpenDir != nil)
    return self.pendingOpenDir;

  NSOpenPanel *panel = [NSOpenPanel openPanel];
  [panel setCanChooseFiles:NO];
  [panel setCanChooseDirectories:YES];
  [panel setAllowsMultipleSelection:NO];
  [panel setMessage:@"Choose a git repository"];
  [panel setPrompt:@"Open"];
  if ([panel runModal] != NSModalResponseOK)
    return nil;
  return [[panel URL] path];
}

/* Locate a resource in the bundle layout, else in the development tree
   relative to the executable (app/build).  */
- (NSString *)findResource:(NSString *)bundleRelative
                       dev:(NSString *)devRelative
{
  NSFileManager *fm = [NSFileManager defaultManager];
  NSString *exeDir = [[[NSBundle mainBundle] executablePath]
                       stringByDeletingLastPathComponent];
  NSString *bundlePath = [[exeDir stringByAppendingPathComponent:
                             [@"../Resources" stringByAppendingPathComponent:
                                bundleRelative]]
                           stringByStandardizingPath];
  if ([fm fileExistsAtPath:bundlePath])
    return bundlePath;

  NSString *devPath = [[exeDir stringByAppendingPathComponent:devRelative]
                        stringByStandardizingPath];
  if ([fm fileExistsAtPath:devPath])
    return devPath;
  return nil;
}

- (void)applicationDidFinishLaunching:(NSNotification *)note
{
  (void)note;

  NSUInteger style = (NSWindowStyleMaskTitled
                      | NSWindowStyleMaskResizable
                      | NSWindowStyleMaskMiniaturizable
                      | NSWindowStyleMaskClosable);
  NSWindow *window = [[NSWindow alloc]
      initWithContentRect:NSMakeRect (120, 120, 980, 720)
                styleMask:style
                  backing:NSBackingStoreBuffered
                    defer:NO];
  [window setTitle:@"Magit"];
  [window center];
  self.windowDelegate = [[MagitWindowDelegate alloc] init];
  [window setDelegate:self.windowDelegate];
  self.window = window;

  NSView *emacsHost = [[NSView alloc] initWithFrame:
                          [[window contentView] bounds]];
  [emacsHost setAutoresizingMask:(NSViewWidthSizable | NSViewHeightSizable)];
  [emacsHost setWantsLayer:YES];
  [[window contentView] addSubview:emacsHost];
  self.emacsHost = emacsHost;

  [window makeKeyAndOrderFront:nil];
  [NSApp activateIgnoringOtherApps:YES];

  NSString *repo = [self resolveRepoDir];
  if (repo == nil)
    {
      [NSApp terminate:nil];
      return;
    }

  NSString *init = [self findResource:@"magit-init.el"
                                  dev:@"../magit/init.el"];
  NSString *elpa = [self findResource:@"elpa" dev:@"../vendor/elpa"];
  NSString *client = [self findResource:@"../MacOS/emacsclient"
                                    dev:@"../../emacs/lib-src/emacsclient"];
  if (init == nil || elpa == nil)
    {
      NSLog (@"magit host: missing bundled init or elpa directory");
      exit (1);
    }

  /* The bundled init reads these.  */
  setenv ("MAGIT_DIR", [repo fileSystemRepresentation], 1);
  setenv ("MAGIT_ELPA_DIR", [elpa fileSystemRepresentation], 1);
  if (client != nil)
    setenv ("MAGIT_EMACSCLIENT", [client fileSystemRepresentation], 1);

  embemacs_set_embed_parent_view (emacsHost);
  embemacs_set_ready_callback (magit_emacs_ready, (__bridge void *) self);
  embemacs_set_title_callback (magit_emacs_title, (__bridge void *) self);
  embemacs_set_exit_callback (magit_emacs_exit, (__bridge void *) self);

  NSString *exePath = [[NSBundle mainBundle] executablePath];
  const char *argv_emacs[] = {
    [exePath fileSystemRepresentation],
    "-Q", "--no-splash", "--no-x-resources",
    "--load", [init fileSystemRepresentation],
    NULL,
  };

  int rc = embemacs_start (6, (char **) argv_emacs);
  self.emacsRunning = (rc == EMBEMACS_OK);
  if (rc != EMBEMACS_OK)
    {
      NSLog (@"embemacs_start FAILED (code %d)", rc);
      exit (1);
    }

  Class emacsViewClass = NSClassFromString (@"EmacsView");
  for (NSView *subview in [emacsHost subviews])
    if (emacsViewClass != Nil && [subview isKindOfClass:emacsViewClass])
      {
        [window makeFirstResponder:subview];
        break;
      }
}

@end

int
main (int argc, const char *argv[])
{
  (void)argc; (void)argv;

  NSApplication *app = [NSApplication sharedApplication];
  [app setActivationPolicy:NSApplicationActivationPolicyRegular];
  [app setDelegate:[[MagitAppDelegate alloc] init]];
  [NSApp run];
  return 0;
}
