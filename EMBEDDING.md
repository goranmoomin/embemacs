# embemacs

embemacs is an experimental macOS/AppKit embedding of GNU Emacs
31.0.90. The patched Emacs tree lives in `emacs/`; the small host drivers
and workflow helpers live in `app/`.

The embedding model is **fiber mode**: a normal AppKit host owns its
`NSApplication`, window/delegate objects, and the top-level `[NSApp run]`
loop. It sets an embed parent `NSView` and calls `embemacs_start` on the
main thread after launch. Emacs runs on a main-thread fiber and returns
to the host at the first idle wait; later AppKit events resume the fiber
through the ns port's application-defined event path.

The design, the GC-safety invariant and host-stack tripwires, the
embedded-frame ownership policy, the portability posture, and the known
v1 limitations are documented in **`API-DESIGN.md`**. That document is
the canonical design reference; this file is only a quick-start pointer.

## Key files

- `emacs/src/embemacs.h` — the public C API (`embemacs_start`,
  `embemacs_set_embed_parent_view`, `embemacs_eval_async` /
  `embemacs_eval_async_with_result`, the ready/title/exit notification
  callback setters, and the legacy/blocking `emacs_main`).
- `app/embemacs_host.m` — the recommended fiber host (owns the run loop).
- `app/embemacs_driver.m` — the legacy blocking driver (also the dump
  driver for `make pdmp`).
- `app/smoke_test.sh` — the end-to-end check.
- `API-DESIGN.md` — the design document.

## Building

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
