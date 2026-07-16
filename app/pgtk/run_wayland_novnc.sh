#!/usr/bin/env bash
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
BUILD="$HERE/build"
BASE_RUNTIME=${XDG_RUNTIME_DIR:-/run/user/$(id -u)}
SESSION_RUNTIME="$BASE_RUNTIME/embemacs-wayland"
VNC_PORT=${EMBEMACS_VNC_PORT:-5901}
NOVNC_PORT=${EMBEMACS_NOVNC_PORT:-6080}

if [[ -z ${DBUS_SESSION_BUS_ADDRESS:-} ]]; then
  exec dbus-run-session -- "$0" "$@"
fi

[[ -x "$BUILD/embemacs_pgtk_host" ]] || {
  echo "Build the sample first with: make -C $HERE all" >&2
  exit 1
}

rm -rf "$SESSION_RUNTIME"
mkdir -p "$SESSION_RUNTIME"
chmod 700 "$SESSION_RUNTIME"
cat >"$BUILD/live-sway.conf" <<'EOF'
output HEADLESS-1 mode 1200x760
bar mode invisible
default_border none
focus_follows_mouse no
xwayland disable
EOF

cleanup() {
  for pid in ${host_pid:-} ${wayvnc_pid:-} ${websockify_pid:-} ${sway_pid:-}; do
    [[ -n "$pid" ]] && kill "$pid" 2>/dev/null || true
  done
  wait 2>/dev/null || true
  rm -rf "$SESSION_RUNTIME"
}
trap cleanup EXIT INT TERM

XDG_RUNTIME_DIR="$SESSION_RUNTIME" \
WLR_BACKENDS=headless WLR_RENDERER=pixman WLR_LIBINPUT_NO_DEVICES=1 \
  sway --unsupported-gpu -c "$BUILD/live-sway.conf" \
  >"$BUILD/live-sway.log" 2>&1 &
sway_pid=$!

wayland_socket=
for _ in $(seq 1 100); do
  wayland_socket=$(find "$SESSION_RUNTIME" -maxdepth 1 -type s \
                   -name 'wayland-*' -printf '%f\n' -quit)
  [[ -n "$wayland_socket" ]] && break
  if ! kill -0 "$sway_pid" 2>/dev/null; then
    cat "$BUILD/live-sway.log" >&2
    exit 1
  fi
  sleep 0.1
done
[[ -n "$wayland_socket" ]] || {
  cat "$BUILD/live-sway.log" >&2
  exit 1
}

XDG_RUNTIME_DIR="$SESSION_RUNTIME" WAYLAND_DISPLAY="$wayland_socket" \
GDK_BACKEND=wayland \
  "$BUILD/embemacs_pgtk_host" >"$BUILD/live-host.log" 2>&1 &
host_pid=$!

XDG_RUNTIME_DIR="$SESSION_RUNTIME" WAYLAND_DISPLAY="$wayland_socket" \
  wayvnc 127.0.0.1 "$VNC_PORT" >"$BUILD/live-wayvnc.log" 2>&1 &
wayvnc_pid=$!

# Serve an interactive browser client.  Binding wayvnc to loopback keeps raw
# VNC private; the browser-facing port is protected by the exe.dev HTTPS proxy.
websockify --web=/usr/share/novnc \
  "127.0.0.1:$NOVNC_PORT" "127.0.0.1:$VNC_PORT" \
  >"$BUILD/live-websockify.log" 2>&1 &
websockify_pid=$!

echo "embemacs noVNC listening on port $NOVNC_PORT"
wait -n "$sway_pid" "$host_pid" "$wayvnc_pid" "$websockify_pid"
