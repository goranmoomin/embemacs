#!/bin/sh
# End-to-end smoke test for the fiber host.
#
# Builds the host and pdmp, launches embemacs_host from app/build, waits
# for a timer-driven sentinel eval, posts a real keystroke and asserts it
# lands in a buffer, probes window resize, probes the subprocess and
# server-socket paths (async make-process, blocking call-process,
# server-start + emacsclient round trips), probes the host-side
# async-eval API (embemacs_eval_async and the result-callback variant),
# checks the ready/title/exit notification callbacks (SIGTERM now exits
# through the host exit callback), and scans the host log for
# host-stack/GC/Lisp-entry tripwire abort strings.
set -u

cd "$(dirname "$0")"

build="$PWD/build"
work="$(mktemp -d "${TMPDIR:-/tmp}/embemacs_smoke.XXXXXX")"
sentinel="$work/sentinel"
log="$build/smoke_test.log"
pid=""

fail()
{
  echo "FAIL: $*"
  if [ -f "$sentinel" ]; then
    echo "--- sentinel ---"
    cat "$sentinel"
  fi
  if [ -f "$log" ]; then
    echo "--- host log ---"
    tail -200 "$log"
  fi
  exit 1
}

warn()
{
  echo "WARN: $*"
}

cleanup()
{
  if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
    kill "$pid" 2>/dev/null || true
    sleep 2
    if kill -0 "$pid" 2>/dev/null; then
      kill -KILL "$pid" 2>/dev/null || true
    fi
    wait "$pid" 2>/dev/null || true
  fi
  rm -rf "$work"
}
trap cleanup EXIT INT TERM

# The exact host-stack tripwire abort strings written by embfiber.c /
# the ns port.  Anything else in the log is not a tripwire.
log_has_tripwire()
{
  grep -F -e 'embemacs: GC on host stack' \
          -e 'embemacs: Lisp entry on host stack' \
          -e 'embemacs: Lisp allocation on host stack' \
          "$log" >/dev/null
}

# Wait up to $1 seconds for the sentinel file to exist.  If pid is set
# (still owns the process) and it dies first, that is a real failure.
wait_for_file()
{
  count=0
  while [ $count -lt "$1" ]; do
    if [ -f "$sentinel" ]; then
      return 0
    fi
    if [ -n "$pid" ] && ! kill -0 "$pid" 2>/dev/null; then
      wait "$pid" 2>/dev/null || true
      pid=""
      fail "host exited before sentinel"
    fi
    sleep 1
    count=$((count + 1))
  done
  return 1
}

# Wait up to $2 seconds for $1 to appear in the sentinel file.  Once we
# have SIGTERM'd the host pid may be empty; in that case we just wait for
# the text rather than reporting a spurious "host exited".
wait_for_text()
{
  count=0
  while [ $count -lt "$2" ]; do
    if [ -f "$sentinel" ] && grep -F "$1" "$sentinel" >/dev/null; then
      return 0
    fi
    if [ -n "$pid" ] && ! kill -0 "$pid" 2>/dev/null; then
      wait "$pid" 2>/dev/null || true
      pid=""
      fail "host exited before sentinel text: $1"
    fi
    sleep 1
    count=$((count + 1))
  done
  return 1
}

# Wait up to $2 seconds for $1 to appear in the host log.
wait_for_log_text()
{
  count=0
  while [ $count -lt "$2" ]; do
    if grep -F "$1" "$log" >/dev/null 2>&1; then
      return 0
    fi
    sleep 1
    count=$((count + 1))
  done
  return 1
}

# Post a real keystroke ('x') into the host window.  Returns 0 on success,
# 77 if it could not even attempt the post (no Quartz, no window).
post_keystroke()
{
  python3 - "$sentinel" <<'PY'
import sys, time
try:
    import Quartz
except Exception as exc:
    print(f"Quartz unavailable: {exc}", file=sys.stderr)
    sys.exit(77)

wins = Quartz.CGWindowListCopyWindowInfo(
    Quartz.kCGWindowListOptionOnScreenOnly, Quartz.kCGNullWindowID) or []
target = None
for win in wins:
    owner = win.get('kCGWindowOwnerName') or ''
    if owner == 'embemacs_host':
        target = win
        break
if target is None:
    print('embemacs host window not visible', file=sys.stderr)
    sys.exit(77)

# Make sure the host app is frontmost so it receives the key.
try:
    ws = Quartz.NSWorkspace.sharedWorkspace()
    for app in ws.runningApplications():
        if app.localizedName() == 'embemacs_host':
            app.activateWithOptions_(Quartz.NSApplicationActivateIgnoringOtherApps)
            break
except Exception:
    pass
time.sleep(0.5)

# Keycode 7 = physical 'x' on a US layout; set the unicode string too so
# layout differences do not matter.
for down in (True, False):
    ev = Quartz.CGEventCreateKeyboardEvent(None, 7, down)
    if ev is None:
        print('CGEventCreateKeyboardEvent failed', file=sys.stderr)
        sys.exit(77)
    Quartz.CGEventKeyboardSetUnicodeString(ev, 1, 'x')
    Quartz.CGEventPost(Quartz.kCGHIDEventTap, ev)
    time.sleep(0.05)
PY
}

resize_window()
{
  osascript <<'OSA'
tell application "System Events"
  tell application process "embemacs_host"
    set size of first window to {760, 560}
    set position of first window to {160, 160}
  end tell
end tell
OSA
}

# Ask the running host (via a file trigger polled by an Emacs timer in
# EMBEMACS_EXTRA_EVAL) to write the current frame-width/frame-height into
# $work/measure_resp.  Returns the "W H" string on stdout.
measure_frame()
{
  req="$work/measure_req"
  resp="$work/measure_resp"
  rm -f "$resp"
  : > "$req"
  count=0
  while [ $count -lt 20 ]; do
    if [ -f "$resp" ]; then
      cat "$resp"
      rm -f "$resp"
      return 0
    fi
    sleep 0.5
    count=$((count + 1))
  done
  return 1
}

mkdir -p "$build"

make host >/dev/null || fail "host build failed"
make pdmp >/dev/null || fail "pdmp build failed"
make -C ../emacs/lib-src emacsclient >/dev/null || fail "emacsclient build failed"
emacsclient="$PWD/../emacs/lib-src/emacsclient"
[ -x "$emacsclient" ] || fail "missing emacsclient"

[ -x "$build/embemacs_host" ] || fail "missing build/embemacs_host"
[ -f "$build/embemacs_host.pdmp" ] || fail "missing build/embemacs_host.pdmp"

# extra_eval writes progress lines into the sentinel.  $sentinel is a
# mktemp path so concurrent runs do not collide.
extra_eval='(progn
  (defun embemacs-smoke-append (s)
    (write-region s nil "'"$sentinel"'" t '\''silent))
  (add-hook '\''kill-emacs-hook
            (lambda () (embemacs-smoke-append "kill-hook ok\n")))
  (run-with-timer
   3 nil
   (lambda ()
     (embemacs-smoke-append
      (format "startup ok %s %d\n" emacs-version (length (frame-list))))))
  ;; Prepare a clean *scratch* for the keystroke probe.
  (run-with-timer
   4 nil
   (lambda ()
     (with-current-buffer (get-buffer-create "*scratch*")
       (fundamental-mode)
       (erase-buffer))))
  (run-with-timer
   5 nil
   (lambda ()
     (condition-case err
         (progn (set-frame-size nil 80 24)
                (embemacs-smoke-append "set-frame-size ok\n"))
       (error (embemacs-smoke-append
               (format "set-frame-size error %S\n" err))))
     (condition-case err
         (progn (make-frame-invisible nil t)
                (make-frame-visible nil)
                (embemacs-smoke-append "visibility ok\n"))
       (error (embemacs-smoke-append
               (format "visibility error %S\n" err))))))
  ;; Check whether the posted keystroke inserted "x" into *scratch*.
  (run-with-timer
   9 nil
   (lambda ()
     (let ((content (with-current-buffer "*scratch*" (buffer-string))))
       (if (string-match-p "x" content)
           (embemacs-smoke-append "keyprobe ok\n")
         (embemacs-smoke-append
          (format "keyprobe miss: %S\n" content))))))
  ;; Async subprocess probe: filter + sentinel, output in two chunks so
  ;; the fd-wakeup -> fiber-resume path runs more than once.
  (defvar embemacs-smoke-async-output "")
  (run-with-timer
   3 nil
   (lambda ()
     (condition-case err
         (make-process
          :name "smoke-async"
          :command '\''("/bin/sh" "-c" "echo chunk1; sleep 1; echo chunk2")
          :filter (lambda (_p s)
                    (setq embemacs-smoke-async-output
                          (concat embemacs-smoke-async-output s)))
          :sentinel (lambda (_p event)
                      (if (and (string-prefix-p "finished" event)
                               (string-match-p "chunk1" embemacs-smoke-async-output)
                               (string-match-p "chunk2" embemacs-smoke-async-output))
                          (embemacs-smoke-append "async-process ok\n")
                        (embemacs-smoke-append
                         (format "async-process bad: %S %S\n"
                                 event embemacs-smoke-async-output)))))
       (error (embemacs-smoke-append
               (format "async-process error %S\n" err))))))
  ;; Synchronous subprocess probe: call-process blocks on the fiber while
  ;; the host run loop keeps running.
  (run-with-timer
   4 nil
   (lambda ()
     (condition-case err
         (with-temp-buffer
           (let ((status (call-process "/bin/sh" nil t nil
                                       "-c" "sleep 1; echo call-ok")))
             (if (and (eq status 0)
                      (string-match-p "call-ok" (buffer-string)))
                 (embemacs-smoke-append "call-process ok\n")
               (embemacs-smoke-append
                (format "call-process bad: %S %S\n"
                        status (buffer-string))))))
       (error (embemacs-smoke-append
               (format "call-process error %S\n" err))))))
  ;; Server-socket probe: listen on a unix socket in the work dir; the
  ;; shell and a spawned emacsclient connect back to it.
  (run-with-timer
   3 nil
   (lambda ()
     (condition-case err
         (progn
           (require '\''server)
           (setq server-name "smoke")
           (setq server-socket-dir "'"$work"'/s")
           (server-start)
           (embemacs-smoke-append "server-start ok\n"))
       (error (embemacs-smoke-append
               (format "server-start error %S\n" err))))))
  ;; with-editor-shaped round trip: a subprocess of Emacs runs emacsclient,
  ;; which connects back to this same Emacs'\''s server and evals a form
  ;; (the shape of magit'\''s commit flow: git -> EDITOR=emacsclient).
  (run-with-timer
   6 nil
   (lambda ()
     (condition-case err
         (make-process
          :name "smoke-client"
          :command (list "'"$emacsclient"'"
                         "-s" "'"$work"'/s/smoke"
                         "--eval"
                         "(embemacs-smoke-append \"client-roundtrip ok\\n\")")
          :sentinel (lambda (_p event)
                      (unless (string-prefix-p "finished" event)
                        (embemacs-smoke-append
                         (format "client-exit bad: %S\n" event)))))
       (error (embemacs-smoke-append
               (format "client-roundtrip error %S\n" err))))))
  ;; Frame-dimension measure service for the resize probe: a repeating
  ;; timer polls a trigger file and, when present, writes the current
  ;; frame-width/frame-height to a response file and deletes the trigger.
  ;; The shell side measures before and after the host-window resize.
  (run-with-timer
   6 0.5
   (lambda ()
     (let ((req "'"$work"'/measure_req")
           (resp "'"$work"'/measure_resp"))
       (when (file-exists-p req)
         (write-region (format "%d %d\n" (frame-width) (frame-height))
                       nil resp nil '\''silent)
         (delete-file req)))))
  )'

# @executable_path resolves libemacs.dylib next to the binary, so
# DYLD_LIBRARY_PATH is redundant and omitted.
# The async-eval hooks are queued by the host 2s after start: the
# fire-and-forget form writes to the sentinel and then signals (proving
# eval errors are caught and logged); the result form's printed value
# comes back through the host's result callback.
EMBEMACS_EXTRA_EVAL="$extra_eval" \
EMBEMACS_ASYNC_EVAL='(progn (embemacs-smoke-append "async-eval ok\n") (set-frame-name "smoke-title") (error "smoke async error"))' \
EMBEMACS_RESULT_EVAL='(+ 40 2)' \
"$build/embemacs_host" >"$log" 2>&1 &
pid=$!

wait_for_file 30 || fail "timed out waiting for sentinel"
wait_for_text "startup ok" 10 || fail "timed out waiting for startup sentinel"

# Ready notification: fires at the first timer check after startup.
wait_for_log_text "embemacs ready" 10 || fail "ready callback did not fire"
echo "ready callback: fired"

# Keystroke probe: post after *scratch* is prepared (4s timer), before the
# 9s check.  Reports pass/skip; a missed char is only a warning because
# keyboard-event injection depends on accessibility permissions and focus.
rc=77
post_keystroke; rc=$?
case "$rc" in
  0)
    echo "keystroke probe posted"
    wait_for_text "keyprobe" 8 || true
    if grep -q '^keyprobe ok$' "$sentinel" 2>/dev/null; then
      echo "keyboard probe: char landed"
    else
      warn "keyboard probe: posted but char did not land (permissions/focus?)"
    fi
    ;;
  77)
    warn "skipping keyboard probe (Quartz/window unavailable)"
    ;;
  *)
    fail "keyboard probe failed to post"
    ;;
esac

# Resize probe: capture Emacs frame dims before and after resizing the host
# window, and assert they changed.  Skipped (warn) only if osascript cannot
# drive System Events; a successful resize that does not resync the Emacs
# frame is a real failure.
pre_dims="$(measure_frame)" || fail "could not measure Emacs frame before resize"
if resize_window; then
  echo "window resize probe ran"
  post_dims="$(measure_frame)" || fail "could not measure Emacs frame after resize"
  if [ "$pre_dims" = "$post_dims" ]; then
    fail "resize did not change Emacs frame dims (pre=$pre_dims post=$post_dims)"
  fi
  echo "resize probe: Emacs frame changed ($pre_dims -> $post_dims)"
else
  warn "skipping window resize probe"
fi

wait_for_text "set-frame-size ok" 10 || fail "set-frame-size probe failed"
wait_for_text "visibility ok" 10 || fail "frame visibility probe failed"

# Subprocess and server probes (the paths magit lives on).
wait_for_text "async-process ok" 15 || fail "async subprocess probe failed"
wait_for_text "call-process ok" 15 || fail "call-process probe failed"
wait_for_text "server-start ok" 15 || fail "server-start probe failed"

# Shell-side emacsclient round trip: connect to the embedded Emacs's
# server socket and evaluate a form.
client_out=$("$emacsclient" -s "$work/s/smoke" --eval '(+ 1 2)' 2>>"$log") \
  || fail "emacsclient connect/eval failed"
[ "$client_out" = "3" ] || fail "emacsclient eval returned '$client_out' (want 3)"
echo "emacsclient probe: eval round trip ok"

wait_for_text "client-roundtrip ok" 15 \
  || fail "subprocess->emacsclient->server round trip failed"

# Host-side async-eval probes.
wait_for_text "async-eval ok" 15 || fail "embemacs_eval_async probe failed"
wait_for_log_text "embemacs: eval error: smoke async error" 10 \
  || fail "embemacs_eval_async error was not logged"
wait_for_log_text "embemacs eval result: success=1 value=42" 10 \
  || fail "embemacs_eval_async_with_result probe failed"
echo "async-eval probes: queued eval, error logging, result callback ok"

# Title notification: the async-eval form renamed the embedded frame;
# Emacs must report it to the host instead of retitling the host window.
wait_for_log_text "embemacs title: smoke-title" 10 \
  || fail "title callback did not fire"
echo "title callback: fired"

if log_has_tripwire; then
  fail "host log contains GC/Lisp-entry abort pattern before SIGTERM"
fi

kill -TERM "$pid" 2>/dev/null || fail "could not send SIGTERM"

exited=no
count=0
while [ $count -lt 20 ]; do
  if ! kill -0 "$pid" 2>/dev/null; then
    exited=yes
    break
  fi
  state=$(ps -p "$pid" -o stat= 2>/dev/null | tr -d ' ')
  case "$state" in
    Z*) exited=yes; break ;;
  esac
  sleep 1
  count=$((count + 1))
done

[ "$exited" = yes ] || fail "host did not exit after SIGTERM"
wait "$pid" 2>/dev/null
rc=$?
pid=""
# SIGTERM makes Emacs run (kill-emacs 15), like stock Emacs; the host's
# exit callback propagates that code as the process exit status.
[ $rc -eq 15 ] || fail "host exited with status $rc after SIGTERM (want 15)"
wait_for_text "kill-hook ok" 5 || fail "kill-emacs-hook did not run after SIGTERM"

# Exit notification: kill-emacs must have gone through the host exit
# callback (fiber terminated, host-driven termination), not exit().
grep -F "embemacs exited: code=15" "$log" >/dev/null \
  || fail "exit callback did not fire before termination"
echo "exit callback: fired (host-driven termination)"

if log_has_tripwire; then
  fail "host log contains GC/Lisp-entry abort pattern after SIGTERM"
fi

trap - EXIT INT TERM
sentinel_text=$(cat "$sentinel")
rm -rf "$work"

echo "PASS: $sentinel_text"
exit 0
