#!/usr/bin/env bash
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
BUILD="$HERE/build"
BASE_RUNTIME=${XDG_RUNTIME_DIR:-/run/user/$(id -u)}
TMP=$(mktemp -d)
RUNTIME="$BASE_RUNTIME/embemacs-smoke-$$"
HOST_SENTINEL="$TMP/host-ready"
EMACS_SENTINEL="$TMP/emacs-ready"
CALLBACK_SENTINEL="$TMP/host-callback"
ERROR_SENTINEL="$TMP/host-error"
HOST_LOG="$TMP/host.log"
SWAY_LOG="$TMP/sway.log"
SWAY_CONFIG="$TMP/sway.conf"

cleanup() {
  if [[ -n ${host_pid:-} ]] && kill -0 "$host_pid" 2>/dev/null; then
    kill -KILL "$host_pid" 2>/dev/null || true
  fi
  if [[ -n ${sway_pid:-} ]] && kill -0 "$sway_pid" 2>/dev/null; then
    kill "$sway_pid" 2>/dev/null || true
  fi
  rm -rf "$RUNTIME" "$TMP"
}
trap cleanup EXIT

mkdir -p "$RUNTIME"
chmod 700 "$RUNTIME"
export XDG_RUNTIME_DIR="$RUNTIME"
cat >"$SWAY_CONFIG" <<'EOF'
output HEADLESS-1 mode 1200x760
bar mode invisible
default_border none
focus_follows_mouse no
xwayland disable
EOF

WLR_BACKENDS=headless WLR_RENDERER=pixman WLR_LIBINPUT_NO_DEVICES=1 \
  sway --unsupported-gpu -c "$SWAY_CONFIG" >"$SWAY_LOG" 2>&1 &
sway_pid=$!

SOCKET=
for _ in $(seq 1 100); do
  SOCKET=$(find "$RUNTIME" -maxdepth 1 -type s -name 'wayland-*' \
           -printf '%f\n' -quit)
  [[ -n "$SOCKET" ]] && break
  if ! kill -0 "$sway_pid" 2>/dev/null; then
    cat "$SWAY_LOG"
    exit 1
  fi
  sleep 0.1
done
[[ -n "$SOCKET" ]] || { cat "$SWAY_LOG"; exit 1; }

export WAYLAND_DISPLAY="$SOCKET"
export GDK_BACKEND=wayland
unset DISPLAY
export EMBEMACS_PGTK_HOST_SENTINEL="$HOST_SENTINEL"
export EMBEMACS_PGTK_EMACS_SENTINEL="$EMACS_SENTINEL"
export EMBEMACS_PGTK_CALLBACK_SENTINEL="$CALLBACK_SENTINEL"
export EMBEMACS_PGTK_ERROR_SENTINEL="$ERROR_SENTINEL"
export EMBEMACS_PGTK_AUTOTEST=1
export EMBEMACS_PGTK_STRESS=1

(
  cd "$BUILD"
  exec ./embemacs_pgtk_host
) >"$HOST_LOG" 2>&1 &
host_pid=$!

for _ in $(seq 1 200); do
  if [[ -f "$HOST_SENTINEL" && -f "$EMACS_SENTINEL" \
        && -f "$CALLBACK_SENTINEL" && -f "$ERROR_SENTINEL" ]] \
     && grep -q "resized-frame-pixels=" "$EMACS_SENTINEL" \
     && grep -q "PGTK frame embedded" "$HOST_LOG"; then
    break
  fi
  if ! kill -0 "$host_pid" 2>/dev/null; then
    cat "$HOST_LOG"
    exit 1
  fi
  sleep 0.1
done

[[ -f "$HOST_SENTINEL" ]] || { cat "$HOST_LOG"; exit 1; }
[[ -f "$EMACS_SENTINEL" ]] || { cat "$HOST_LOG"; exit 1; }
[[ -f "$CALLBACK_SENTINEL" ]] || { cat "$HOST_LOG"; exit 1; }
[[ -f "$ERROR_SENTINEL" ]] || { cat "$HOST_LOG"; exit 1; }
cp "$HOST_LOG" "$BUILD/smoke-host.log"
cp "$EMACS_SENTINEL" "$BUILD/smoke-emacs-sentinel.log"
cp "$CALLBACK_SENTINEL" "$BUILD/smoke-callback-sentinel.log"
cp "$ERROR_SENTINEL" "$BUILD/smoke-error-sentinel.log"
grep -q "window-system=pgtk" "$EMACS_SENTINEL"
grep -Eq 'initial-frame-pixels=[1-9][0-9]*x[1-9][0-9]*' "$EMACS_SENTINEL"
grep -Eq 'resized-frame-pixels=[1-9][0-9]*x[1-9][0-9]*' "$EMACS_SENTINEL"
initial_pixels=$(sed -n 's/^initial-frame-pixels=//p' "$EMACS_SENTINEL")
resized_pixels=$(sed -n 's/^resized-frame-pixels=//p' "$EMACS_SENTINEL")
[[ -n "$initial_pixels" && -n "$resized_pixels" \
   && "$initial_pixels" != "$resized_pixels" ]] || {
  echo "host resize did not change Emacs frame allocation" >&2
  cat "$EMACS_SENTINEL" >&2
  exit 1
}
host_ticks=$(sed -n 's/^host-ticks=//p' "$HOST_SENTINEL")
[[ "$host_ticks" =~ ^[0-9]+$ ]] && ((host_ticks >= 3)) || {
  echo "host GLib timer did not remain live" >&2
  cat "$HOST_SENTINEL" >&2
  exit 1
}
grep -q "success=1" "$CALLBACK_SENTINEL"
grep -q ':window-system pgtk' "$CALLBACK_SENTINEL"
grep -q ':process "process-ok' "$CALLBACK_SENTINEL"
grep -q ':worker worker-ok' "$CALLBACK_SENTINEL"
grep -q ':call-process 0' "$CALLBACK_SENTINEL"
grep -q 'success=0' "$ERROR_SENTINEL"
grep -q 'expected PGTK async error' "$ERROR_SENTINEL"
grep -q "PGTK frame embedded in host GtkContainer" "$HOST_LOG"
grep -q "embemacs_start returned; host entering GMainLoop" "$HOST_LOG"
grep -q "ready callback" "$HOST_LOG"
grep -q "title callback: Host async eval reached Emacs" "$HOST_LOG"
if grep -Eq 'embemacs: (Lisp allocation|Lisp entry|GC) on host stack|g_main_context_(prepare|check|query).*recurs|GLib-GObject-CRITICAL|Gtk-CRITICAL' "$HOST_LOG"; then
  cat "$HOST_LOG" >&2
  exit 1
fi

# Best-effort visual artifact through the Wayland screencopy protocol.
grim "$BUILD/embemacs-pgtk-smoke.png" >/dev/null 2>&1 || true

kill -TERM "$host_pid"
for _ in $(seq 1 100); do
  kill -0 "$host_pid" 2>/dev/null || break
  sleep 0.1
done
if kill -0 "$host_pid" 2>/dev/null; then
  echo "host did not exit after SIGTERM" >&2
  cat "$HOST_LOG"
  exit 1
fi
set +e
wait "$host_pid"
host_status=$?
set -e
if ((host_status != 0 && host_status != 15)); then
  echo "host exited with status $host_status after SIGTERM" >&2
  cat "$HOST_LOG" >&2
  exit 1
fi
grep -q "exit callback" "$HOST_LOG"
grep -q "host GMainLoop returned" "$HOST_LOG"
if grep -Eq 'embemacs: (Lisp allocation|Lisp entry|GC) on host stack|g_main_context_(prepare|check|query).*recurs|GLib-GObject-CRITICAL|Gtk-CRITICAL' "$HOST_LOG"; then
  cat "$HOST_LOG" >&2
  exit 1
fi
host_pid=

cp "$HOST_LOG" "$BUILD/smoke-host.log"
cp "$SWAY_LOG" "$BUILD/smoke-sway.log"
echo "PASS: PGTK fiber embedded on Wayland; host-owned GMainLoop stayed live"
