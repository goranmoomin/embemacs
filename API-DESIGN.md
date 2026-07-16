# embemacs API design — host-owned main loop via a fiber

Goal: a native AppKit or GTK host keeps its normal entry point and owns the
platform top-level GUI loop; Emacs runs as a guest component that renders into
an `NSView` or same-process `GtkContainer`, can be started after host GUI
initialization, and never parks host frames on its own C stack.

## Why not a pump, and why not a thread

### No pump: Emacs's state lives on the C stack

There is no separate Emacs event loop to pump. The blocking chain:

```
Frecursive_edit                    emacs.c:2648
  → command_loop / command_loop_1  keyboard.c:1113/1318
    → read_char → kbd_buffer_get_event
      → wait_reading_process_output          ← the idle block
        → ns_select                nsterm.m:5335
          → [NSApp run]            nsterm.m:5290  ← parks here
```

Emacs is a stackful program: a half-typed key sequence is live locals in
`read_key_sequence`; a minibuffer prompt is a nested `command_loop` on the
stack; arbitrary Lisp blocks for input at arbitrary depth (`read-event`,
`sit-for`, `accept-process-output`, `y-or-n-p`). Returning control to a
host loop while suspended mid-command requires a continuation. Rewriting
`read_char`/`read_key_sequence`/every blocking Lisp primitive as resumable
state machines is the async function-coloring problem applied to all of
Emacs — not a patch.

### No thread: AppKit is affine to the one true main thread

Emacs↔AppKit traffic flows both ways with no seam:

- Emacs→AppKit: redisplay calls the terminal hooks synchronously,
  mid-Lisp, per glyph run (`ns_draw_glyph_string` nsterm.m:4772,
  `ns_update_begin`:1075, font metrics during layout). AppKit checks
  `pthread_main_np()`; there is no "elect another UI thread" on macOS.
  The port itself degrades off-main: `ns_select` falls back to plain
  `pselect` when `![NSThread isMainThread]` (nsterm.m:5211).
- AppKit→Emacs: main-thread-only callbacks need synchronous Lisp/buffer
  answers: IME (`firstRectForCharacterRange:` :7632,
  `attributedSubstringFromRange:` :7750), menu construction
  (`ns_update_menubar` nsmenu.m:111 runs keymap Lisp),
  `windowShouldClose:` :8176.

Two threads therefore need bidirectional synchronous marshaling with a
Lisp GIL → ABBA deadlocks (Emacs thread holds Lisp lock, dispatch_syncs
drawing to main; main sits in menuNeedsUpdate waiting for Lisp). Fixing
that requires a baton ("only one side runs at a time") — zero parallelism,
and Emacs's AppKit calls still run on the wrong thread. Emacs's one real
two-thread port (w32: `w32_msg_worker`, w32fns.c:3930) works only because
Win32 message queues are per-thread by design; AppKit has no equivalent.

A fiber is exactly the baton model with the thread-identity bug deleted:
strict host/Emacs alternation, both literally on the main thread.

## The fiber model

Emacs runs on its own stack (a fiber) on the main thread. The single
choke point where all Emacs blocking converges — `ns_select`'s
`[NSApp run]` — becomes a stack switch back to the host. Everything
around it is already asynchronous:

- fds: watched by the existing `fd_handler` pthread (pselect off-main,
  results signaled back via `ns_send_appdefined`)
- timeouts: already an `NSTimer` on the main run loop (nsterm.m:5271)
- input: view callbacks already queue into `hold_event_q` and post an
  appdefined `NSEvent`

Control flow:

```
host main(): plain NSApplication; host finishes launching; builds UI
  embemacs_start(argc, argv)            creates fiber, switches to it
    fiber: emacs_main -> startup -> frame created in host view
    fiber: first ns_select -> embfiber_park()   <- switch back
  embemacs_start returns
  [NSApp run]                            HOST owns the loop, innermost

steady state, all on the main thread:
  key press -> host run loop -> EmacsView keyDown -> queue + post appdefined
  appdefined -> local NSEvent monitor -> embfiber_resume()
    fiber: ns_select returns -> read_char -> execute command -> redisplay
    fiber: next ns_select -> embfiber_park()
  monitor returns -> host loop continues
```

Reentrancy hazards are identical to stock Emacs: today AppKit callbacks
run while Emacs is parked inside `ns_select`'s nested `[NSApp run]`; in
the fiber model they run while Emacs is parked at the yield in
`ns_select` — the same program point. The existing discipline (queue
events, defer Lisp) transfers unchanged.

Composability wins over the trampoline:
- `embemacs_start()` returns; the host's stack stays clean
- host can refuse to resume (suspend Emacs), and with an exit callback
  `kill-emacs` terminates the fiber and notifies the host instead of exiting
  the process
- debugger stacks and app-termination flow stay sane

## GC-safety invariant

The embedding rule is: no Lisp runs, allocates, or garbage-collects on the
host stack. `emacs_main` records `stack_bottom` on the fiber stack, so the
GC must only ever see active Lisp frames on that stack. Host AppKit
callbacks that need Lisp data use a service call: `embfiber_call_on`
records a C callback and resumes the parked fiber; `embfiber_park` runs
pending service callbacks on the fiber stack, then parks again. Service
callbacks must convert results to non-Lisp C data before returning. They
must not block: a service body that parks the fiber again leaves the fiber
inside that body, so `embfiber_call_on` returns `NULL` to the host and
logs `embemacs: service call blocked on the fiber; result unavailable`, and
a later resume finishes the body. After Emacs has exited and the fiber
has finished, host-stack service calls likewise return `NULL` (logged
once as `embemacs: service call after fiber exit; result unavailable`),
since AppKit keeps delivering redraws and notifications to the defunct
embedded view until the host tears it down. In short, service bodies
must not block, and value-returning trampolines get `NULL` results if
they do.

There are tripwires at the entry points that would make this unsafe:
allocation entries (`make_clear_multibyte_string`, `make_float`, `Fcons`,
`allocate_vectorlike`), eval entries (`eval_sub`, `funcall_general`), and
GC entry all check the current stack. In fiber mode, if any of these are
reached from the host stack, Emacs aborts with messages shaped like:

```
embemacs: Lisp allocation on host stack: Fcons
embemacs: Lisp entry on host stack: eval_sub
embemacs: GC on host stack
```

The AppKit callbacks currently routed through the service-call path are
those known to need Lisp, Lisp allocation, or redisplay state while AppKit
may be calling from the host loop: IME and `NSTextInputClient` paths
(`insertText:`, marked-text updates, selected range, first-rect lookup),
drawing and layer layout (`drawRect:`, `layoutSublayersOfLayer:`), mouse
motion/help-echo, scroll and gesture paths, and the embedded view resize
path. Drag-and-drop and IME composition paths are trampolined where they
enter these Lisp-sensitive paths, but still need end-to-end coverage.

## Embedded-frame ownership policy

The embedded frame is a view inside a host-owned window. The host owns
window lifetime, window geometry, z-order, miniaturization, fullscreen
state, and title. Emacs owns the `EmacsView` and its internal frame
geometry. Host-window notifications and superview frame changes resync the
Emacs frame to the host view bounds.

For the embedded frame, operations that would normally control an Emacs
window do not take over the host window:

- `set-frame-position` and window-position hooks leave host window
  placement alone.
- `set-frame-size` and size hooks resync to the host view bounds rather
  than resizing the host window.
- `iconify-frame`, `make-frame-invisible`, and `delete-frame` are no-ops
  at the host-window level; deletion removes Emacs's view and resources
  without closing the host window.
- Title changes remain internal to the Emacs frame; the host window title
  is not retitled by Emacs, though the change is reported to the host
  through the title callback so the host can retitle its own window.

The parent view is consumed by the first frame. Later `make-frame` calls
create normal Emacs-owned AppKit windows.

## Implementation pieces

1. `src/embfiber.h` / `src/embfiber.c` — internal fiber primitive
   (arm64/x86_64 context switch, 64 MB stack), `embfiber_park`,
   `embfiber_resume`, service-call machinery (`embfiber_call_on`), and
   `embemacs_start`. The 64 MB stack matches the stack size assumptions
   made by emacs.c's RLIMIT_STACK/emacs_re_safe_alloca logic.
2. `src/nsterm.m` patches:
   - `ns_select_1`: `[NSApp run]` -> `embfiber_park()` in fiber mode
   - `ns_read_socket_1`: same for its `[NSApp run]`
   - a local NSEvent monitor handles appdefined events: it sets
     `last_appdefined_event_data`, handles script/dialog cases, defers
     during modal windows, and resumes the fiber without relying on
     `EmacsApp`
   - `EmacsRuntimeHelper` owns `nextappdefined` and is the unconditional
     target for `fd_handler:`, `timeout_handler:`, and off-main-thread
     `sendFromMainThread:` posting; `EmacsApp` stays application-level
   - `ns_term_init`: skip the launch-handshake `[NSApp run]` (:6137 —
     would hang: `applicationDidFinishLaunching` already fired), skip
     `[NSApp setDelegate: NSApp]`, skip menu/activation takeover; call
     the shared `RLIMIT_NOFILE < FD_SETSIZE` clamp helper the delegate uses
   - embedded-frame window operations enforce the ownership policy above
3. `src/nsembed.m` / `src/nsembed.h`: `initFrameFromEmacs:` hosts the
   `EmacsView` inside `embemacs_embed_parent_view`, no `EmacsWindow` for
   the initial embedded frame. In embed mode the host window delegate is
   left alone; Emacs observes host-window notifications and its view
   geometry instead.
4. Host driver proving composability: `app/embemacs_host.m` uses a
   plain NSApplication, host-owned app/window delegates, a host-owned run
   loop, a live host-updated control next to the Emacs view, and the
   `EMBEMACS_EXTRA_EVAL` test hook.

Portability posture: embfiber flags and checks are always defined, so
non-NS links can include the headers safely.  The native stack-switch body is
compiled for `HAVE_NS`, `HAVE_PGTK`, or `EMBFIBER_TEST` only on x86_64 and
AArch64; the Linux returning API is unsupported on other architectures.
Backend implementations remain self-guarded.

## Linux PGTK/Wayland implementation

The Linux port extends the same returning main-thread fiber model to PGTK.
A GTK host supplies a same-process `GtkContainer` through
`embemacs_set_embed_parent_widget`, calls `embemacs_start`, and then owns the
top-level `GMainLoop`.  PGTK builds the first frame normally and reparents
its complete GTK content hierarchy into the host container.

The PGTK wait choke point is `xg_select`.  It already combines Emacs
process/input descriptors with GLib's descriptors and timeout.  In fiber
mode, a Linux epoll-backed, high-priority custom `GSource` watches that
union plus a signal-safe wake pipe and a `timerfd` for deadlines.  The host
loop dispatches the gate before ordinary GTK sources; the gate resumes Emacs,
and `xg_select` performs the normal GLib dispatch on the fiber stack.  This
reuses PGTK's callback code without allowing key, scroll, touch, IME, theme,
or menu callbacks that allocate Lisp to run on the host stack.

The default context's ordinary callbacks are therefore delegated to the
fiber even though the host owns the top-level loop.  Host code should enter
Lisp only through `embemacs_eval_async*` and must not install a source above
the gate priority that manipulates Emacs state.  Full implementation,
build, testing, and limitations are in `LINUX-PGTK.md`.

## C API (`emacs/src/embemacs.h`)

```c
/* Set the NSView that hosts the initial ns frame.  Before embemacs_start. */
extern void embemacs_set_embed_parent_view (NSView *parent_view); /* ObjC */
extern void embemacs_set_embed_parent_view (void *parent_view);   /* C */

/* Set the GtkContainer that hosts the initial PGTK frame.  Before
   embemacs_start. */
extern void embemacs_set_embed_parent_widget (GtkWidget *parent_widget);

/* Start embedded Emacs on a main-thread fiber.  Call after the host GUI
   has initialized and after setting the backend parent widget/view.
   On AppKit, the host's [NSApp run] resumes through appdefined events.
   On PGTK, the host's GMainLoop resumes through the high-priority select
   gate described above.
   Performs Emacs startup on the fiber and returns to the caller at
   Emacs's first idle yield.  The platform host loop then drives Emacs via
   the backend wake gate described above.

   Returns an `embemacs_start_result` code (see the enum in
   embemacs.h): EMBEMACS_OK (0) once the fiber is launched, or a
   negative EMBEMACS_ERR_* value for a logged precondition / platform /
   resource failure (EMBEMACS_ERR_WRONG_THREAD,
   EMBEMACS_ERR_ALREADY_STARTED, EMBEMACS_ERR_NO_EMBED_PARENT,
   EMBEMACS_ERR_STACK_ALLOC, EMBEMACS_ERR_UNSUPPORTED,
   EMBEMACS_ERR_INVALID_ARGUMENT, EMBEMACS_ERR_NO_MEMORY,
   EMBEMACS_ERR_BACKEND).  A nonzero return means Emacs is NOT running; the
   reference host logs the code, surfaces it in its host label, and does not
   pretend Emacs is embedded.  */
extern int embemacs_start (int argc, char **argv);

/* Result callback for embemacs_eval_async_with_result.  Runs on the
   main thread, on the Emacs fiber stack, once the queued expression
   has been evaluated.  SUCCESS is false on error; RESULT is the
   prin1-printed value (or error description), UTF-8, valid only for
   the duration of the call.  Must return promptly, must not block or
   call Lisp, but may queue further embemacs_eval_async* requests.  */
typedef void (*embemacs_eval_callback) (bool success, const char *result,
                                        void *context);

/* Queue LISP, one Lisp expression in UTF-8 string form (wrap several
   forms in progn), for evaluation on the Emacs fiber at the command
   loop's next timer check: timer-function semantics, promptly when
   Emacs is idle, after the current command or blocking call
   otherwise.  Errors are caught and, with no callback, logged to
   stderr.  Main thread only; requires a started, still-running
   embedded Emacs.  Returns EMBEMACS_OK when queued, else a negative
   EMBEMACS_ERR_* code such as EMBEMACS_ERR_NOT_RUNNING.  */
extern int embemacs_eval_async (const char *lisp);

/* As embemacs_eval_async, but deliver the printed result or error
   description to CALLBACK with CONTEXT instead of logging it.  */
extern int embemacs_eval_async_with_result (const char *lisp,
                                            embemacs_eval_callback callback,
                                            void *context);

/* Host notification callbacks: main thread, synchronously on the Emacs
   fiber stack; must return promptly, not block, not call Lisp.  Queued evals
   run at a later timer check.  Setters are main-thread-only and NULL clears.
   Callback/context storage is borrowed until cleared or exit.  Register the
   one-shot ready callback before embemacs_start; late registration is not
   retroactive.  */

/* Fires once, at the first command-loop timer check after startup
   completes (after-init-time is set).  */
typedef void (*embemacs_ready_callback) (void *context);
extern int embemacs_set_ready_callback (embemacs_ready_callback callback,
                                        void *context);

/* Fires when the embedded frame's title/name changes.  TITLE is the
   UTF-8 title the host may apply to its own window.  */
typedef void (*embemacs_title_callback) (const char *title, void *context);
extern int embemacs_set_title_callback (embemacs_title_callback callback,
                                        void *context);

/* Fires as Emacs's final act in kill-emacs, after kill-emacs-hook,
   auto-save, and subprocess shutdown.  With this set, kill-emacs does
   NOT exit(); after the callback returns the fiber terminates
   permanently and control returns to the host run loop.  */
typedef void (*embemacs_exit_callback) (int exit_code, void *context);
extern int embemacs_set_exit_callback (embemacs_exit_callback callback,
                                       void *context);

/* Blocking legacy entry (standalone driver / batch / dumping).  */
extern int emacs_main (int argc, char **argv);
```

Future: `embemacs_is_ready()`, suspend/resume, and a multi-frame parent-view
frame parameter.

## State flags and instrumentation

`embfiber_active` means the fiber machinery has been launched.
`embemacs_host_owns_app` is the policy flag used by ns code to avoid
stealing the host's app delegate, menu, activation, and launch handshake.
They are intentionally distinct: future non-host-owned fiber experiments
would still be fiber-active, while legacy blocking/batch paths are neither.

`EmacsRuntimeHelper` is the unconditional target for ns runtime posts such
as appdefined wakeups, fd notifications, timers, and `sendFromMainThread:`.
Host-stack callbacks that need Lisp or Lisp allocation use service calls via
`embfiber_call_on`, so Lisp entry and GC happen on the fiber stack. The
reference smoke test exercises this path by injecting an extra `--eval`
form and checking for abort patterns in the host log.

## Swift API sketch (unchanged shape, now honest)

```swift
@main
struct MyApp: App {
    var body: some Scene {
        WindowGroup { EmacsView() }  // NSViewRepresentable over EmacsHostView
    }
}
```

`EmacsRuntime.start(in:)` = set parent view + `embemacs_start()` on the
main thread. No trampoline, no dispatch_async, returns immediately-ish
(after Emacs init runs on the fiber).

## Testing

`make -C emacs/src check-embfiber` covers the low-level fiber switch and
service-call mechanics, including direct service calls, round-trip
(park/resume) service calls, the blocked-service-call case (a service
body that re-parks returns `NULL` and is finished by a later resume),
and the after-exit case (service calls after the fiber finishes return
`NULL`). `app/smoke_test.sh` builds the host and pdump,
starts the fiber host from `app/build`, verifies startup and host-loop
liveness by waiting for a timer-driven sentinel eval, exercises subprocess
and server-socket plumbing (async process filters/sentinels, blocking
`call-process` on the fiber, `server-start` plus `emacsclient` round trips
from the shell and from a subprocess of Emacs), probes the host async-eval
API (a queued expression running on the fiber, eval-error catching and
logging, and a result-callback round trip), checks the ready/title/exit
notification callbacks (the ready callback firing after startup, the
title callback reporting a set-frame-name rename, and SIGTERM exiting
through the host exit callback with Emacs's real exit code), and scans
the host log for host-stack/GC/Lisp-entry tripwire abort patterns. It
does not cover rendering correctness, IME composition end-to-end, or
drag-and-drop end-to-end.

## Known v1 limitations

- `kill-emacs` calls `exit()` only when no host exit callback is
  registered; with one registered it notifies the host and terminates
  the fiber instead, and restarting Emacs in the same process is not
  supported.
- One fiber and one embedded initial frame. Later `make-frame` creates
  normal Emacs-owned windows, not additional embedded frames.
- Graceful-termination signals such as SIGTERM/SIGINT are deferred to the
  fiber before running Lisp cleanup.
- IME composition and drag-and-drop paths are trampolined where they enter
  Lisp-sensitive code, but are not exercised end-to-end.
- Popup menus / modal panels invoked from Lisp run AppKit modal loops on
  the fiber stack; expected to work (run loops are thread-bound, not
  stack-bound) but needs testing.
- Startup (~pdump + normal-top-level) runs synchronously inside
  `embemacs_start`; brief UI stall on start.
