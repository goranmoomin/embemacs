# embemacs

embemacs is an experimental macOS/AppKit and Linux/PGTK embedding of GNU
Emacs 31.0.90.  The patched Emacs tree lives in `emacs/`; host drivers and
workflow helpers live in `app/`.

The macOS embedding model is **fiber mode**: a normal AppKit host owns its
`NSApplication`, window/delegate objects, and the top-level `[NSApp run]`
loop. It sets an embed parent `NSView` and calls `embemacs_start` on the
main thread after launch. Emacs runs on a main-thread fiber and returns
to the host at the first idle wait; later AppKit events resume the fiber
through the ns port's application-defined event path.

The Linux model uses the same **returning main-thread fiber** shape: the host
creates an ordinary GTK window and a dedicated `GtkContainer`, calls
`embemacs_set_embed_parent_widget`, and calls `embemacs_start`.  The first
PGTK frame is reparented into that container on Wayland.  A high-priority
GLib/epoll select gate resumes Emacs before normal GTK sources dispatch, so
GTK callbacks that touch Lisp remain on the fiber while the host owns the
top-level `GMainLoop`.  See `LINUX-PGTK.md` for design, build, GUI, and
limitations.

The design, the GC-safety invariant and host-stack tripwires, the
embedded-frame ownership policy, the portability posture, and the known
v1 limitations are documented in **`API-DESIGN.md`**. That document is
the canonical design reference; this file is only a quick-start pointer.

## Key files

- `emacs/src/embemacs.h` — the public C API (shared fiber startup,
  async eval and callbacks, backend parent setters, and blocking
  `emacs_main` for drivers/dumping).
- `app/embemacs_host.m` — the recommended fiber host (owns the run loop).
- `app/embemacs_driver.m` — the legacy blocking driver (also the dump
  driver for `make pdmp`).
- `app/magit_host.m` — Magit as a native app: a fiber host whose whole
  UI is the embedded frame running magit-status.
- `app/magit/init.el` — the bundled init for the Magit app.
- `app/smoke_test.sh` — the macOS end-to-end check.
- `app/pgtk/embemacs_pgtk_host.c` — Linux PGTK/Wayland sample host.
- `app/pgtk/smoke_test.sh` — Linux headless Wayland end-to-end check.
- `LINUX-PGTK.md` — Linux architecture, build, GUI, and limitations.
- `API-DESIGN.md` — the design document.

## Linux PGTK/Wayland

The Linux build is out-of-tree and uses position-independent objects for
`libemacs.so`.  After configuring `emacs/build-pgtk` as documented in
`LINUX-PGTK.md`:

```
make -C emacs/build-pgtk/src libemacs.so emacs
make -C app/pgtk all
dbus-run-session -- app/pgtk/smoke_test.sh
```

`make -C app/pgtk all` builds a minimal dump driver and the GTK sample,
copies `libemacs.so` beside them, and creates pdumps whose fingerprints match
the shared library.  The live GUI service uses a software-rendered headless
Sway compositor, wayvnc, and noVNC on port 6080.

## macOS building

The library build follows the same idea as Emacs's Android `libemacs.so`:
link the Emacs objects into a shared library (`libemacs.dylib`) and load a
pdump image at startup. The pdump fingerprint must match the library that
loads it, so the app-side workflow re-dumps a matching image.

```
make -C emacs/src libemacs.dylib emacs
make -C app pdmp
```

`make -C app pdmp` builds the two drivers into `app/build/`, copies
`libemacs.dylib` there, runs the dump from that directory (the driver is
copied to `build/emacs` for loadup's `add-name-to-file` step), and
produces `embemacs_driver.pdmp` and `embemacs_host.pdmp` — the image each
binary discovers via its `argv[0]`-basename.

The dump runs from `app/build/` and opens `../etc/DOC`, so it needs an
`app/etc` symlink into the `emacs/` submodule. The bare host binary is
also run from `app/build/`, and Emacs's `installation-directory` detection
(see `Vinstallation_directory` in `emacs/src/emacs.c`) treats `app/` as an
uninstalled build tree only when `app/lib-src`, `app/etc`, and `app/lisp`
are all present — these are how the bare binary locates Lisp and etc at
runtime (the build is configured `NS_SELF_CONTAINED`, so the compiled-in
load path is bundle-relative and would otherwise not resolve). All three
are gitignored and created as relative symlinks by `make -C app links`
(an order-only prerequisite of `pdmp`):

```
app/etc      -> ../emacs/etc
app/lisp     -> ../emacs/lisp
app/lib-src  -> ../emacs/lib-src
```

So a fresh clone needs no manual setup beyond the two `make` invocations
above.

A bundle of the blocking driver is built with `make -C app bundle`; it
places the binary, `libemacs.dylib`, and `embemacs_driver.pdmp` in
`Contents/MacOS/` and the `lisp/` and `etc/` resource trees in
`Contents/Resources/`.

## Magit.app

```
make -C emacs/src libemacs.dylib emacs
make -C app vendor
make -C app magit_bundle
```

`make -C app vendor` installs magit and its dependencies
(magit-section, with-editor, llama, cond-let; transient and seq are
core) into `app/vendor/elpa` with the standalone emacs and
package.el, from GNU ELPA and NonGNU ELPA; packages are byte-compiled
at install time, network access is needed on first run, and deleting
`app/vendor` re-vendors from scratch. `make -C app magit_bundle`
builds `Magit.app`: `Contents/MacOS/` gets `magit_host`,
`libemacs.dylib`, `magit_host.pdmp`, and `emacsclient`;
`Contents/Resources/` gets the `lisp`, `etc`, and `elpa` trees plus
`magit-init.el`; and the `Info.plist` declares a `public.folder`
document type so repositories can be dropped on the app icon.

The app resolves a repository directory from `MAGIT_DIR`, the first
CLI argument, a Finder-opened or dock-dropped folder, or an
NSOpenPanel, then runs `magit-status` on it; dropping a folder on the
running app opens another `magit-status` via `embemacs_eval_async`.
The window title tracks the Emacs frame title through the title
callback. Pressing `q` in the status buffer, closing the window, and
Cmd-Q all route through `(save-buffers-kill-emacs)`, and app
termination happens from the exit callback. Commit and other
with-editor flows use the bundled `emacsclient` as `EDITOR`, connecting
back into the embedded Emacs's server. `make -C app magit` builds just
the bare binary plus pdmp, runnable from `app/build` for development.

## Verifying

```
make -C emacs/src check-embfiber   # fiber switch + service-call unit test
app/smoke_test.sh                  # end-to-end host launch + probes
```

`check-embfiber` covers the low-level fiber switch and service-call
mechanics. The smoke test builds the fiber host and its pdmp, launches it
from `app/build`, waits for a timer-driven sentinel eval, posts a real
keystroke and checks it lands, probes window resize and frame visibility,
exercises the subprocess and server paths (an async `make-process` with
filter and sentinel, a blocking `call-process`, `server-start` on a unix
socket, a shell-side `emacsclient --eval` round trip, and a
subprocess-of-Emacs `emacsclient` round trip in the shape of magit's
with-editor commit flow), exercises the host async-eval API via the
EMBEMACS_ASYNC_EVAL / EMBEMACS_RESULT_EVAL hooks (a queued eval, error
logging, and a result-callback round trip), checks the notification
callbacks (the ready callback firing after startup and the title
callback reporting a rename), sends SIGTERM and confirms it exits
through the host exit callback, and scans the host log for the
host-stack tripwire abort strings. See `API-DESIGN.md` for what the
smoke test does and does not cover.
