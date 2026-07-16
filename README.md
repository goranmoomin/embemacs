# embemacs

embemacs is an experimental embedding of GNU Emacs 31.0.90:

- macOS/AppKit: a normal host owns `NSApplication` and `[NSApp run]`;
  Emacs runs as a guest component rendering into an `NSView` on a
  main-thread fiber.
- Linux/PGTK/Wayland: a GTK host owns its top-level `GMainLoop`; Emacs runs
  on the same main-thread fiber model and embeds its first PGTK frame in a
  same-process `GtkContainer`.

- `API-DESIGN.md` — the canonical shared fiber design document (main-loop
  ownership, GC-safety invariant and tripwires, embedded-frame ownership,
  portability, limitations, and C API).
- `LINUX-PGTK.md` — Linux PGTK/Wayland architecture, build, smoke test, and
  live noVNC GUI instructions.
- `EMBEDDING.md` — quick-start: what this repo is, how to build, and how
  to run the checks.
- `emacs/src/embemacs.h` — the public C API (`embemacs_start`, the macOS
  `embemacs_set_embed_parent_view`, the Linux
  `embemacs_set_embed_parent_widget`, and the legacy/blocking `emacs_main`).
- `app/embemacs_host.m` — the recommended fiber host (owns the run loop).
- `app/embemacs_driver.m` — the legacy blocking host (also the dump driver).
- `app/smoke_test.sh` — the macOS end-to-end check.
- `app/pgtk/embemacs_pgtk_host.c` — Linux GTK sample embedding a PGTK frame.
- `app/pgtk/smoke_test.sh` — headless Wayland end-to-end check.

`make -C app pdmp` creates the `app/{etc,lisp,lib-src}` relative symlinks
into the `emacs/` submodule that the dump and the bare host binary need
(see EMBEDDING.md).

macOS quick start:

```
make -C emacs/src libemacs.dylib emacs
make -C app pdmp
app/smoke_test.sh
```

Linux PGTK/Wayland quick start (after the configure step in
`LINUX-PGTK.md`):

```
make -C emacs/build-pgtk/src libemacs.so emacs
make -C app/pgtk all
dbus-run-session -- app/pgtk/smoke_test.sh
```
