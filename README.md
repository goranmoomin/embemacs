# embemacs

embemacs is an experimental macOS/AppKit embedding of GNU Emacs 31.0.90.
A normal AppKit host owns its `NSApplication` and `[NSApp run]` loop;
Emacs runs as a guest component that renders into an `NSView` via a
main-thread fiber.

- `API-DESIGN.md` — the canonical design document (fiber model, GC-safety
  invariant and tripwires, embedded-frame ownership, portability,
  limitations, C API).
- `EMBEDDING.md` — quick-start: what this repo is, how to build, and how
  to run the checks.
- `emacs/src/embemacs.h` — the public C API (`embemacs_start`, which
  returns an `EMBEMACS_ERR_*` code, `embemacs_set_embed_parent_view`, and
  the legacy blocking `emacs_main`).
- `app/embemacs_host.m` — the recommended fiber host (owns the run loop).
- `app/embemacs_driver.m` — the legacy blocking host (also the dump driver).
- `app/smoke_test.sh` — the end-to-end check.

`make -C app pdmp` creates the `app/{etc,lisp,lib-src}` relative symlinks
into the `emacs/` submodule that the dump and the bare host binary need
(see EMBEDDING.md).

Quick start:

```
make -C emacs/src libemacs.dylib emacs
make -C app pdmp
app/smoke_test.sh
```
