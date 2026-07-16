# Linux PGTK/Wayland fiber embedding

embemacs supports a returning Linux embedding API with the same shape as the
macOS implementation: a GTK host creates its UI, supplies a same-process
`GtkContainer`, calls `embemacs_start`, and then owns the top-level GLib main
loop.  Emacs runs on a separate stackful fiber on the same main thread.

```c
#include <gtk/gtk.h>
#include "embemacs.h"

GtkWidget *slot = gtk_box_new (GTK_ORIENTATION_VERTICAL, 0);
/* Add SLOT to the visible host-owned GtkWindow hierarchy. */

embemacs_set_embed_parent_widget (slot);
embemacs_set_ready_callback (ready, context);
embemacs_set_title_callback (title_changed, context);
embemacs_set_exit_callback (emacs_exited, context);

int rc = embemacs_start (emacs_argc, emacs_argv);
if (rc != EMBEMACS_OK)
  return rc;

g_main_loop_run (host_loop);       /* Host-owned, top-level loop. */
```

`embemacs_start` performs Emacs startup on the fiber and returns when Emacs
reaches its first PGTK wait.  The host can then use
`embemacs_eval_async` / `embemacs_eval_async_with_result` and the same
ready/title/exit callbacks as the AppKit implementation.

## Why the PGTK gate lives in `xg_select`

PGTK GTK callbacks often build Lisp objects directly: keyboard, scroll,
touch, IME, theme, menu, and other paths do not have a raw-C event queue.
Letting the host's `GMainLoop` dispatch those sources directly on the host
stack would violate embemacs's GC invariant.

The Linux implementation therefore reuses the existing PGTK integration
point rather than rewriting every callback:

1. PGTK's normal `xg_select` already merges Emacs descriptors with the
   descriptors and timeout returned by `g_main_context_query`.
2. In fiber mode, `thread_select` calls `pgtk_embfiber_select` instead of
   `pselect`.
3. `pgtk_embfiber_select` arms a Linux `epoll` instance with that complete
   descriptor union, a `timerfd` for the requested timeout, and a
   signal-safe wake pipe, then parks the Emacs fiber.
4. A persistent high-priority custom `GSource` in the host's default
   `GMainContext` watches only the stable epoll descriptor.  It remains
   visible during recursive context queries so GLib's poll set does not
   churn, while an explicit active flag prevents recursive gate dispatch.
   Its priority is above normal GTK/GDK sources.
5. When a descriptor, GLib timeout, async-eval wake, or deferred signal is
   ready, the host loop dispatches only the gate.  The gate resumes Emacs.
6. Back on the fiber, `xg_select` performs the normal
   `g_main_context_pending` / `g_main_context_dispatch` work.  GTK callbacks
   therefore run on the Emacs fiber stack, under the normal Lisp lock.
7. At the next wait, Emacs re-arms epoll and parks.  Control returns through
   the gate callback to the host's top-level loop.

The persistent epoll source is important: repeatedly adding/removing all GTK
poll descriptors directly from `GMainContext` wakes GLib's internal eventfd
and can create a busy loop.

## Widget embedding

`embemacs_set_embed_parent_widget` consumes the parent for the first
non-tooltip PGTK frame.  PGTK first builds its ordinary
`GtkWindow -> vbox -> hbox -> EmacsFixed` hierarchy so existing frame setup
runs unchanged.  Near the end of frame creation, `pgtkembed_attach_frame`
moves the complete vbox hierarchy into the host container and destroys the
temporary `GtkWindow`.

This is same-process GTK widget embedding.  It works on Wayland without
XEmbed, `parent-id`, or foreign native-window handles.  Later `make-frame`
calls create ordinary Emacs-owned PGTK windows.

The host owns the top-level window and its geometry.  Post-attach
`set-frame-position` and `set-frame-size` do not reposition or resize the
host; the existing PGTK `size-allocate` path synchronizes Emacs with host
allocation changes.  Embedded title changes are delivered through the title
callback.

## Other reused embemacs machinery

- `embfiber.[ch]` is enabled for PGTK as well as NS.  Fiber/host state used by
  allocation tripwires is thread-local so Lisp worker threads do not inherit
  the main thread's parked state.  In embedded mode worker-thread waits bypass
  the host-owned default `GMainContext` and use plain `pselect`.
- `embemacs.c` shares startup, async eval, ready/title/exit callbacks, argument
  copying, and exit-unwind behavior between Cocoa and PGTK.
- SIGTERM, SIGHUP, and SIGINT received on the host stack are deferred and
  wake the fiber through the nonblocking pipe before Lisp cleanup runs.  The
  pipe remains open for process lifetime so source teardown cannot race a
  signal-handler write.
- The x86_64 Linux embfiber object and sample host are compiled with
  `-fcf-protection=none`; the hand-written stack switch does not switch Intel
  CET shadow-stack state.  `embemacs_start` also queries the runtime SHSTK
  status and returns `EMBEMACS_ERR_UNSUPPORTED` if a containing host already
  enabled it.
- `libemacs.so` is built from the normal PGTK Emacs objects.  The host pdump
  must match that exact library fingerprint.

## Build on Ubuntu 24.04

```sh
sudo apt-get update
sudo apt-get install -y \
  build-essential git gawk autoconf texinfo pkg-config \
  libgtk-3-dev libgnutls28-dev libtree-sitter-dev libsqlite3-dev \
  libxml2-dev libharfbuzz-dev libpng-dev libjpeg-dev libtiff-dev \
  libgif-dev libwebp-dev librsvg2-dev libxpm-dev libncurses-dev \
  libacl1-dev libselinux1-dev libsystemd-dev \
  weston wayland-utils sway wayvnc novnc websockify grim
```

Configure an out-of-tree PGTK build.  Shared-library inputs must be
position-independent:

```sh
cd emacs
./autogen.sh
mkdir -p build-pgtk
cd build-pgtk
CFLAGS='-O2 -g -fPIC' ../configure \
  --with-pgtk \
  --with-tree-sitter \
  --with-native-compilation=no \
  --with-harfbuzz \
  --with-sqlite3 \
  --with-rsvg \
  --with-webp \
  --without-xwidgets
make -j"$(nproc)" -C src libemacs.so emacs

cd ../../app/pgtk
make all
```

## Automated Wayland check

The smoke test starts a software-rendered headless Sway compositor, forces
`GDK_BACKEND=wayland`, launches the returning fiber host, and verifies:

- `embemacs_start` returns before the host enters `g_main_loop_run`;
- the first PGTK frame is attached to the host container;
- ready, title, async-result, async-error, and exit paths run;
- a host GLib timer remains live under the host-owned top-level loop;
- async eval queued from the host stack reaches the fiber;
- `sleep-for`, an asynchronous subprocess with `accept-process-output`, a
  Lisp worker thread that waits and allocates, and blocking `call-process`
  all survive fiber park/resume;
- a host layout resize produces a different, nonzero Emacs frame allocation;
- post-attach size/position requests, toolbar toggles, host-owned window
  parameters (`icon-type`, `sticky`, `undecorated`, `z-group`), and a second
  normal frame do not break the embedded frame;
- SIGTERM runs Emacs cleanup on the fiber and reaches the exit callback;
- no Lisp/GC host-stack tripwire or recursive-main-context warning appears.

It writes logs and, when the compositor's screencopy path is available, a
best-effort `app/pgtk/build/embemacs-pgtk-smoke.png`.

```sh
dbus-run-session -- ./smoke_test.sh
```

## Interactive GUI on this VM

`run_wayland_novnc.sh` starts headless Sway with the pixman renderer, the
fiber host, loopback-only `wayvnc`, and noVNC on port 6080.  It is installed
as a persistent service:

```sh
sudo systemctl status embemacs-pgtk-gui
sudo systemctl restart embemacs-pgtk-gui
sudo systemctl stop embemacs-pgtk-gui
```

Use `vnc.html` on port 6080 with `autoconnect=1`, `resize=scale`, and
WebSocket path `websockify`.

## Current limitations

- One fiber and one embedded initial frame; in-process restart is unsupported.
- The host owns the top-level loop, but the gate deliberately delegates the
  default context's ordinary callbacks to the Emacs fiber.  Host callbacks
  must not block waiting for Lisp worker threads and should use
  `embemacs_eval_async` instead of entering Lisp directly.
- A host source at a priority equal to or higher than the gate, or a
  synchronous GTK signal emitted directly from host-stack code, can bypass
  the gate.  Hosts should not manipulate the embedded Emacs subtree from the
  host stack.
- PGTK modal menus/dialogs run nested GTK loops on the fiber.  Basic frames,
  resize, process I/O, async eval, and termination are covered; IME,
  drag-and-drop, clipboard, and all modal paths still need deeper interactive
  coverage.  Tooltip frames parented to the embedded frame have no Emacs-owned
  `GtkWindow` transient parent, so a Wayland compositor controls their
  placement.
- PGTK and `fd_set` retain the existing `FD_SETSIZE` constraint for queried
  GLib descriptors; oversized descriptors are rejected with `EINVAL` rather
  than passed to `FD_SET`.
- The native Linux fiber switch is built only on x86_64 and AArch64.  This
  path is currently tested on x86_64 Ubuntu 24.04 with GTK 3 and Wayland.
