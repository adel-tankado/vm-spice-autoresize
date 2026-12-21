#!/bin/bash
# Tests for vm-spice-autoresize and install.sh. Everything runs from a copy in a
# temporary directory against fake xrandr, udevadm, logger, pgrep, pkill,
# systemd-run and id, so nothing on the system changes and no real process is
# touched. Run as a normal user:
#
#   tests/run-tests.sh
set -u

if [ "$(id -u)" -eq 0 ]; then
    echo "Run the tests as a normal user, not root." >&2
    exit 1
fi

HERE=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(CDPATH='' cd -- "$HERE/.." && pwd)
T=$(mktemp -d)
S=$T/s
SRC=$T/src
SCRIPT=$SRC/vm-spice-autoresize
HPID=
pass=0
fail=0

# Every process the tests start has $T in its command line.
our_pids() {
    local d cl
    for d in /proc/[0-9]*; do
        cl=$( { tr '\0' ' ' < "$d/cmdline"; } 2>/dev/null ) || continue
        case $cl in *"$T"*) echo "${d#/proc/}" ;; esac
    done
}
cleanup() {
    local p
    for p in $(our_pids); do kill "$p" 2>/dev/null; done
    sleep 0.3
    for p in $(our_pids); do kill -9 "$p" 2>/dev/null; done
    rm -rf "$T"
}
trap cleanup EXIT

ok()  { pass=$((pass + 1)); echo "ok   $*"; }

# Alive and not a zombie. In containers without an init process, killed orphans
# stay zombies, and `kill -0` would still find them.
proc_alive() {
    local st
    st=$(awk '/^State:/ { print $2 }' "/proc/$1/status" 2>/dev/null)
    [ -n "$st" ] && [ "$st" != Z ]
}
bad() { fail=$((fail + 1)); echo "FAIL $*"; }
check() { local d=$1; shift; if "$@"; then ok "$d"; else bad "$d"; fi; }

# wait_for SECONDS COMMAND...: true as soon as COMMAND succeeds.
wait_for() {
    local end=$((SECONDS + $1)); shift
    while (( SECONDS <= end )); do
        "$@" && return 0
        sleep 0.1
    done
    return 1
}

mkdir -p "$T/bin" "$T/ibin" "$S" "$SRC" "$T/run" "$T/irun" "$T/config" "$T/home" "$T/xsock" \
    "$T/sys/bus/virtio/drivers/virtio_gpu/virtio0"
cp "$ROOT/vm-spice-autoresize" "$ROOT/vm-spice-autoresize.desktop" "$ROOT/install.sh" "$SRC/"
chmod +x "$SRC/vm-spice-autoresize" "$SRC/install.sh"   # in case the checkout lost the bits
mkfifo "$S/events"
exec 5<>"$S/events"        # keeps the FIFO open, so writes never block

# --- fakes -------------------------------------------------------------------
# xrandr: behaves like the modesetting driver. The output's mode list is the
# EDID preferred mode, QEMU's standard modes and user-added modes; a running
# mode that is none of these (an earlier EDID mode) is not listed, so no line
# carries "*" and only the header geometry shows the current size.
cat > "$T/bin/xrandr" <<'EOF'
#!/bin/bash
S=${FAKE_STATE:?}
echo "xrandr $*" >> "$S/calls"
if [ -e "$S/xdead" ]; then echo "Can't open display" >&2; exit 1; fi
if [ -e "$S/xslow" ] && [ "$*" = "--current" ]; then sleep 3; fi
CUR= PREF= NAME=Virtual-1 ROT=normal USERMODES=
. "$S/state"
if [ "$*" = "--output $NAME --auto" ]; then
    echo try >> "$S/attempts"
    if [ -e "$S/failalways" ]; then echo "xrandr: Configure crtc 0 failed" >&2; exit 1; fi
    if [ -e "$S/failonce" ]; then rm -f "$S/failonce"; echo "xrandr: Configure crtc 0 failed" >&2; exit 1; fi
    printf 'CUR=%s\nPREF=%s\nNAME=%s\nROT=%s\nUSERMODES="%s"\n' "$PREF" "$PREF" "$NAME" "$ROT" "$USERMODES" > "$S/state.new"
    mv "$S/state.new" "$S/state"
    echo auto >> "$S/applied"
    exit 0
fi
case "$*" in
    ""|"--current") ;;
    *) echo "unexpected arguments: $*" >&2; exit 3 ;;
esac
echo "Screen 0: minimum 320 x 200, current ${CUR/x/ x }, maximum 8192 x 8192"
if [ "$CUR" = off ]; then
    echo "$NAME connected (normal left inverted right x axis y axis)"
elif [ "$ROT" = left ]; then
    echo "$NAME connected primary ${CUR#*x}x${CUR%x*}+0+0 left (normal left inverted right x axis y axis) 0mm x 0mm"
else
    echo "$NAME connected primary ${CUR}+0+0 (normal left inverted right x axis y axis) 0mm x 0mm"
fi
seen=" " starred=
for m in $PREF 1920x1080 1280x800 1024x768 $USERMODES; do
    case $seen in *" $m "*) continue ;; esac
    seen="$seen$m "
    s=
    if [ -z "$starred" ] && [ "$m" = "$CUR" ]; then s="*"; starred=1; fi
    if [ "$m" = "$PREF" ]; then s="$s+"; fi
    printf '   %-13s 60.00%s\n' "$m" "$s"
done
echo "Virtual-2 disconnected (normal left inverted right x axis y axis)"
EOF

cat > "$T/bin/udevadm" <<'EOF'
#!/bin/bash
S=${FAKE_STATE:?}
[ "${1:-}" = monitor ] || exit 1
echo "$$" >> "$S/udevadm.pids"
echo "monitor will print the received events for:"
echo "UDEV - the event which udev sends out after rule processing"
echo
exec 4<>"$S/events"
while IFS= read -r l <&4; do
    [ "$l" = EOF ] && exit 0
    printf '%s\n' "$l"
done
EOF

printf '#!/bin/sh\nexit 0\n' > "$T/bin/spice-vdagent"

cat > "$T/bin/logger" <<'EOF'
#!/bin/bash
shift 3                     # -t TAG --
echo "$*" >> "${FAKE_STATE:?}/log"
EOF

# pgrep/pkill for install.sh: see only processes whose command line has $FAKE_SCOPE.
cat > "$T/ibin/pgrep" <<'EOF'
#!/bin/bash
sig=TERM full=0 pat=
while [ $# -gt 0 ]; do
    case $1 in
        -f) full=1 ;;
        -x) ;;
        -u) shift ;;
        -[A-Z]*) sig=${1#-} ;;
        *) pat=$1 ;;
    esac
    shift
done
rc=1
for d in /proc/[0-9]*; do
    p=${d#/proc/}
    [ "$p" = "$$" ] && continue
    cl=$( { tr '\0' ' ' < "$d/cmdline"; } 2>/dev/null ) || continue
    cl=${cl% }
    case $cl in *"${FAKE_SCOPE:?}"*) ;; *) continue ;; esac
    if [ "$full" = 1 ]; then
        [[ $cl =~ ^($pat)$ ]] || continue
    else
        [ "$(cat "$d/comm" 2>/dev/null)" = "$pat" ] || continue
    fi
    rc=0
    if [ "${0##*/}" = pkill ]; then kill -s "$sig" "$p" 2>/dev/null; else echo "$p"; fi
done
exit $rc
EOF
cp "$T/ibin/pgrep" "$T/ibin/pkill"

cat > "$T/ibin/systemd-run" <<'EOF'
#!/bin/bash
while [ $# -gt 0 ] && [ "$1" != -- ]; do shift; done
[ $# -gt 0 ] && shift
[ $# -gt 0 ] || exit 0
exec "$@"
EOF

cat > "$T/ibin/id" <<'EOF'
#!/bin/bash
if [ -n "${FAKE_ROOT:-}" ] && [ "${1:-}" = -u ]; then echo 0; exit 0; fi
exec /usr/bin/id "$@"
EOF
chmod +x "$T"/bin/* "$T"/ibin/*

set_state() {   # CUR PREF [USERMODES] [ROT]
    printf 'CUR=%s\nPREF=%s\nNAME=Virtual-1\nROT=%s\nUSERMODES="%s"\n' "$1" "$2" "${4:-normal}" "${3:-}" > "$S/state"
}
set_pref() { . "$S/state"; set_state "$CUR" "$1" "$USERMODES" "$ROT"; }
set_cur()  { . "$S/state"; set_state "$1" "$PREF" "$USERMODES" "$ROT"; }
cur_is()   { . "$S/state"; [ "$CUR" = "$1" ]; }
applied()  { if [ -f "$S/applied" ]; then wc -l < "$S/applied"; else echo 0; fi; }
applied_is() { [ "$(applied)" -eq "$1" ]; }
log_has()  { grep -q -- "$1" "$S/log" 2>/dev/null; }
event()    { echo "UDEV  [100.0] $1   /devices/pci0000:00/0000:00:01.0/drm/card1 (drm)" >&5; }

reset() {
    rm -f "$S/applied" "$S/log" "$S/calls" "$S/xdead" "$S/xslow" "$S/failonce" "$S/failalways" \
        "$S/attempts" "$S/udevadm.pids" "$T/config/vm-spice-autoresize.disable"
    while IFS= read -r -t 0.05 -u 5 _; do :; done     # drain the FIFO
}

HENV=(env -i HOME="$T/home" PATH="$T/bin:/usr/bin:/bin" DISPLAY=:99 XDG_SESSION_TYPE=x11
      XDG_RUNTIME_DIR="$T/run" XDG_CONFIG_HOME="$T/config" FAKE_STATE="$S"
      VM_SPICE_AUTORESIZE_SYSFS="$T/sys" VM_SPICE_AUTORESIZE_CHECK=1 VM_SPICE_AUTORESIZE_QUIET=0.3
      VM_SPICE_AUTORESIZE_LOCK_WAIT=1 VM_SPICE_AUTORESIZE_XR_TIMEOUT=1 VM_SPICE_AUTORESIZE_XSOCKDIR="$T/xsock")
henv() { "${HENV[@]}" "$@"; }

# A plain command (not a function) after &, so $! is the helper itself.
start_helper() { "${HENV[@]}" "$@" "$SCRIPT" & HPID=$!; }
alive() { kill -0 "$HPID" 2>/dev/null; }
dead()  { ! alive; }
stop_helper() {
    if [ -n "$HPID" ]; then
        kill "$HPID" 2>/dev/null
        wait "$HPID" 2>/dev/null
        HPID=
    fi
}
udevadm_gone() {
    local p
    [ -f "$S/udevadm.pids" ] || return 0
    while read -r p; do proc_alive "$p" && return 1; done < "$S/udevadm.pids"
    return 0
}

# --- 1. syntax -----------------------------------------------------------------
check "bash -n vm-spice-autoresize" bash -n "$SCRIPT"
check "bash -n install.sh" bash -n "$SRC/install.sh"

# --- 2. parser -------------------------------------------------------------------
parse_of() { ( source "$SCRIPT" || true; parse ); }
expect_parse() {   # description, expected output, xrandr text
    local got
    got=$(printf '%s\n' "$3" | parse_of)
    if [ "$got" = "$2" ]; then ok "parse: $1"; else bad "parse: $1 (got '$got', want '$2')"; fi
}
expect_parse "size differs" "Virtual-1 2516x1498 1251x1498" \
"Screen 0: minimum 320 x 200, current 2516 x 1498, maximum 8192 x 8192
Virtual-1 connected primary 2516x1498+0+0 (normal left inverted right x axis y axis) 334mm x 205mm
   1251x1498     74.93 +
   3840x2160     60.00    50.00    59.94
   2516x1498_60.00  75.16*"
expect_parse "running mode no longer listed: size from the header" "Virtual-1 2516x1498 1251x1498" \
"Virtual-1 connected primary 2516x1498+0+0 (normal left inverted right x axis y axis) 334mm x 205mm
   1251x1498     74.93 +
   1920x1080     60.00"
expect_parse "custom mode of the same size: nothing to do" "" \
"Virtual-1 connected primary 2516x1498+0+0 (normal left inverted right x axis y axis) 334mm x 205mm
   2516x1498     75.00 +
   2516x1498_60.00  75.16*"
expect_parse "both marks on one line" "" \
"Virtual-1 connected 1920x1080+0+0 (normal left inverted right x axis y axis) 0mm x 0mm
   1920x1080     60.00*+  50.00
   1280x800      74.99"
expect_parse "rotated left: header W/H swapped" "" \
"Virtual-1 connected 1498x2516+0+0 left (normal left inverted right x axis y axis) 0mm x 0mm
   2516x1498     75.00 +"
expect_parse "rotated left, new size" "Virtual-1 2516x1498 1251x1498" \
"Virtual-1 connected 1498x2516+0+0 left (normal left inverted right x axis y axis) 0mm x 0mm
   1251x1498     75.00 +"
expect_parse "negative position" "Virtual-1 1024x768 1280x800" \
"Virtual-1 connected 1024x768+-100+0 (normal left inverted right x axis y axis) 0mm x 0mm
   1280x800      74.99 +"
expect_parse "QXL DDX names the output Virtual-0" "Virtual-0 1024x768 1600x900" \
"Virtual-0 connected primary 1024x768+0+0 0mm x 0mm
   1600x900      59.95 +
   1024x768      60.00*"
expect_parse "disabled output is left alone" "" \
"Virtual-1 connected (normal left inverted right x axis y axis)
   1280x800      74.99 +
   1024x768      60.00"
expect_parse "non-virtual output ignored" "" \
"eDP-1 connected primary 1920x1080+0+0 0mm x 0mm
   2560x1600     60.00 +
   1920x1080     60.00*"
expect_parse "disconnected output ignored" "" \
"Virtual-2 disconnected (normal left inverted right x axis y axis)
   1280x800      74.99 +
   1024x768      60.00*"
expect_parse "odd output name ignored" "" \
"Virtual-1;reboot connected 1024x768+0+0 0mm x 0mm
   1280x800      74.99 +
   1024x768      60.00*"
expect_parse "two virtual outputs" "Virtual-1 1024x768 1280x800
Virtual-2 800x600 1920x1080" \
"Screen 0: minimum 320 x 200, current 3200 x 1080, maximum 8192 x 8192
Virtual-1 connected primary 1024x768+0+0 0mm x 0mm
   1280x800      74.99 +
   1024x768      60.00*
Virtual-2 connected 800x600+1024+0 0mm x 0mm
   1920x1080     60.00 +
   800x600       60.32*"

# --- 3. one-shot modes -----------------------------------------------------------
reset; set_state 1920x1080 2516x1498
out=$(henv "$SCRIPT" --dry-run)
check "--dry-run reports the change" grep -q "Virtual-1: 1920x1080 -> 2516x1498" <<<"$out"
check "--dry-run changes nothing" applied_is 0
set_state 2516x1498 2516x1498
out=$(henv "$SCRIPT" --dry-run)
check "--dry-run with nothing to do" grep -q "nothing to change" <<<"$out"
set_state 2516x1498 1251x1498
out=$(henv "$SCRIPT" --status)
check "--status: running mode no longer listed" grep -q "current 2516x1498 (mode no longer listed), requested by the host 1251x1498" <<<"$out"
reset; set_state 1920x1080 2516x1498; touch "$T/config/vm-spice-autoresize.disable"
henv "$SCRIPT" --once
check "--once applies even when paused" cur_is 2516x1498
out=$(henv "$SCRIPT" --status)
check "--status: verdict" grep -q "verdict *can run here" <<<"$out"
check "--status: sizes" grep -q "Virtual-1 *current 2516x1498, requested by the host 2516x1498" <<<"$out"
check "--status: paused" grep -q "paused *yes" <<<"$out"
check "--help prints usage" bash -c "'$SCRIPT' --help | grep -q -- --dry-run"
henv "$SCRIPT" --bogus >/dev/null 2>&1
check "unknown option exits 2" test $? -eq 2

# --- 4. guards -----------------------------------------------------------------
reset; set_state 1920x1080 2516x1498
env -i HOME="$T/home" PATH="$T/bin:/usr/bin:/bin" DISPLAY=:99 WAYLAND_DISPLAY=wayland-0 \
    XDG_RUNTIME_DIR="$T/run" FAKE_STATE="$S" VM_SPICE_AUTORESIZE_SYSFS="$T/sys" timeout 5 "$SCRIPT"
check "Wayland: exits 0 at once" test $? -eq 0
check "Wayland: logs why" log_has "not starting: Wayland"
check "Wayland: changes nothing" applied_is 0
reset
env -i HOME="$T/home" PATH="$T/bin:/usr/bin:/bin" DISPLAY=:99 XDG_SESSION_TYPE=x11 \
    XDG_RUNTIME_DIR="$T/run" FAKE_STATE="$S" VM_SPICE_AUTORESIZE_SYSFS="$T/nosys" timeout 5 "$SCRIPT"
check "no virtio/QXL: exits 0" test $? -eq 0
check "no virtio/QXL: logs why" log_has "no virtio-gpu or QXL"
reset
env -i HOME="$T/home" PATH="$T/bin:/usr/bin:/bin" XDG_SESSION_TYPE=tty \
    XDG_RUNTIME_DIR="$T/run" FAKE_STATE="$S" VM_SPICE_AUTORESIZE_SYSFS="$T/sys" timeout 5 "$SCRIPT"
check "no DISPLAY: exits 0" test $? -eq 0
reset; set_state 1920x1080 2516x1498
henv VM_SPICE_AUTORESIZE_VDAGENT=no-such-agent timeout 5 "$SCRIPT"
check "no spice-vdagent: exits 0" test $? -eq 0
check "no spice-vdagent: logs why" log_has "spice-vdagent is not installed"
check "no spice-vdagent: changes nothing" applied_is 0
reset; set_state 1920x1080 2516x1498
env -i HOME="$T/home" PATH="$T/bin:/usr/bin:/bin" DISPLAY=:99 XDG_SESSION_TYPE=tty \
    XDG_RUNTIME_DIR="$T/run" FAKE_STATE="$S" VM_SPICE_AUTORESIZE_SYSFS="$T/sys" "$SCRIPT" --dry-run >/dev/null
check "startx-style session (XDG_SESSION_TYPE=tty) is accepted" test $? -eq 0

reset; set_state 1024x768 1024x768
start_helper VM_SPICE_AUTORESIZE_CHECK=0 VM_SPICE_AUTORESIZE_QUIET=abc
sleep 1.5
check "invalid timing values: falls back to defaults and keeps running" alive
stop_helper
start_helper VM_SPICE_AUTORESIZE_CHECK=08
sleep 1.5
check "CHECK=08 (leading zero) is accepted" alive
stop_helper

# --- 5. background helper --------------------------------------------------------
reset; set_state 1920x1080 2516x1498
start_helper
check "start: applies a size that arrived before it listened" wait_for 4 cur_is 2516x1498
check "start: exactly one modeset" applied_is 1
check "start: logged" log_has "Virtual-1: 1920x1080 -> 2516x1498"
check "start: working directory is /" test "$(readlink "/proc/$HPID/cwd")" = /

# Now the running mode is the EDID mode itself; the next request removes it from
# the output's list (the bug found in review).
set_pref 1251x1498
event change
check "EDID mode replaced: follows the window" wait_for 3 cur_is 1251x1498
set_pref 1600x900
event change
check "EDID mode replaced again: follows the window" wait_for 3 cur_is 1600x900
check "two requests: two modesets" applied_is 3

set_pref 2516x1498
event change; sleep 0.1; event change; sleep 0.1; event change
check "burst of 3 uevents: follows the window" wait_for 3 cur_is 2516x1498
sleep 1
check "burst of 3 uevents: one modeset" applied_is 4

event change; sleep 1
check "uevent without a size change: no modeset" applied_is 4

set_pref 1920x1080
event add; echo "garbage line" >&5; sleep 0.5
check "'add' events and other lines are ignored" applied_is 4
event change
check "next change applies the pending size" wait_for 3 cur_is 1920x1080

touch "$T/config/vm-spice-autoresize.disable"
set_pref 1280x800; event change; sleep 1
check "pause file: nothing applied" cur_is 1920x1080
rm "$T/config/vm-spice-autoresize.disable"
check "pause removed: the pending size is applied without a new event" wait_for 4 cur_is 1280x800

set_pref 1024x768
check "missed uevent (e.g. inactive VT): the idle check applies it" wait_for 4 cur_is 1024x768

set_cur 1920x1080; n=$(applied); sleep 2.5
check "resolution chosen by hand is kept" cur_is 1920x1080
check "resolution chosen by hand: no modeset" applied_is "$n"

henv timeout 5 "$SCRIPT"
check "second instance waits briefly, then exits 0" test $? -eq 0
check "second instance logs why" log_has "another instance runs"
check "first instance still running" alive

echo EOF >&5
check "udevadm exit: restarts it" wait_for 5 log_has "udevadm monitor exited, restarting"
set_pref 1280x800
sleep 2.5; event change
check "after restart: still follows the window" wait_for 4 cur_is 1280x800

touch "$S/xdead"
check "X gone: exits within the check interval" wait_for 5 dead
check "X gone: logged" log_has "is gone, exiting"
check "X gone: no udevadm left behind" wait_for 2 udevadm_gone
wait "$HPID" 2>/dev/null; HPID=

reset; set_state 1024x768 1024x768
start_helper
sleep 1.5
kill -TERM "$HPID"
check "SIGTERM: exits" wait_for 3 dead
check "SIGTERM: logged" log_has "stopped by signal"
check "SIGTERM: no udevadm left behind" wait_for 2 udevadm_gone
wait "$HPID" 2>/dev/null; HPID=
rm -f "$S/log"
start_helper
check "SIGTERM: lock released, a new instance starts at once" wait_for 3 log_has "started (version .*, pid $HPID,"
check "SIGTERM: the new instance did not have to wait" bash -c "! grep -q 'another instance' '$S/log'"

# A newer instance waits for the older one and takes over when it exits
# (a quick re-login while the previous session's helper is still around).
OLD=$HPID
start_helper VM_SPICE_AUTORESIZE_LOCK_WAIT=15
NEWPID=$HPID
check "takeover: the newer instance waits" wait_for 3 log_has "another instance runs"
kill "$OLD"
check "takeover: starts when the older one exits" wait_for 5 log_has "started (version .*, pid $NEWPID,"
set_pref 1920x1080; event change
check "takeover: the newer instance follows the window" wait_for 4 cur_is 1920x1080
stop_helper

# --- 5b. hand-chosen sizes, retries, slow or replaced X server --------------------
reset; set_state 2516x1498 2516x1498
start_helper VM_SPICE_AUTORESIZE_MAX_RESTARTS=2
wait_for 3 log_has "started"
set_cur 1920x1080; event change; sleep 1.5
check "uevent without a new request keeps a resolution chosen by hand" cur_is 1920x1080
echo EOF >&5
check "udevadm restart: restarted" wait_for 5 log_has "restarting (1/2)"
sleep 2.5
check "udevadm restart keeps a resolution chosen by hand" cur_is 1920x1080
echo EOF >&5; sleep 4.5; echo EOF >&5; sleep 4.5; echo EOF >&5; sleep 4.5   # slack for slow CI runners
check "udevadm exits spread over time: the counter resets, still running" alive
touch "$S/failonce"; set_pref 1280x800; event change
check "failed switch: logged" wait_for 3 log_has "failed (1920x1080 -> 1280x800, attempt 1 of 3)"
check "failed switch: retried by the idle check" wait_for 4 cur_is 1280x800
touch "$S/failalways"; rm -f "$S/attempts"; set_pref 1024x768; event change
sleep 6
check "switch that keeps failing: gives up after 3 attempts" test "$(wc -l < "$S/attempts")" -eq 3
rm -f "$S/failalways"
touch "$S/xslow"
check "slow X server: logs and waits" wait_for 6 log_has "does not answer, will retry"
check "slow X server: does not exit" alive
rm -f "$S/xslow"
set_pref 1920x1080; event change
check "slow X server recovered: follows the window" wait_for 4 cur_is 1920x1080
printf 'EOF\nEOF\nEOF\n' >&5
check "udevadm exits in quick succession: gives up" wait_for 12 dead
check "udevadm exits in quick succession: logged" log_has "keeps exiting, giving up"
wait "$HPID" 2>/dev/null; HPID=

reset; set_state 2516x1498 2516x1498
touch "$T/config/vm-spice-autoresize.disable"
start_helper
wait_for 3 log_has "started"
set_cur 1920x1080
rm "$T/config/vm-spice-autoresize.disable"
sleep 2.5
check "paused at start, then resumed: the resolution chosen by hand is kept" cur_is 1920x1080
set_pref 1600x900; event change
check "paused at start, then resumed: a new request applies" wait_for 3 cur_is 1600x900
stop_helper

reset; set_state 1024x768 1024x768
touch "$T/xsock/X99"
start_helper
wait_for 3 log_has "started"
touch "$T/xsock/X99.new"; mv "$T/xsock/X99.new" "$T/xsock/X99"
check "new X server on the same display: the old helper exits" wait_for 4 dead
check "new X server: logged" log_has "a new X server runs"
wait "$HPID" 2>/dev/null; HPID=
rm -f "$T/xsock/X99"

# --- 6. installer ----------------------------------------------------------------
IH=$T/ihome
mkdir -p "$IH"
IENV=(env -i HOME="$IH" PATH="$T/ibin:$T/bin:/usr/bin:/bin" FAKE_SCOPE="$T" FAKE_STATE="$S"
      VM_SPICE_AUTORESIZE_SYSFS="$T/sys" VM_SPICE_AUTORESIZE_CHECK=1 VM_SPICE_AUTORESIZE_QUIET=0.3
      VM_SPICE_AUTORESIZE_LOCK_WAIT=1 XDG_RUNTIME_DIR="$T/irun")
XENV=(DISPLAY=:98 XDG_SESSION_TYPE=x11 XDG_CURRENT_DESKTOP=XFCE)
helper_pid() {      # helper started from the user-scope install in $IH
    local d cl
    for d in /proc/[0-9]*; do
        cl=$( { tr '\0' ' ' < "$d/cmdline"; } 2>/dev/null ) || continue
        [ "${cl% }" = "/bin/bash $IH/.local/bin/vm-spice-autoresize" ] && echo "${d#/proc/}"
    done
}
no_helper()  { [ -z "$(helper_pid)" ]; }
has_helper() { [ -n "$(helper_pid)" ]; }
reset; set_state 1024x768 1024x768

"${IENV[@]}" "$SRC/install.sh" --no-start >"$T/out" 2>&1
check "install: exit 0" test $? -eq 0
check "install: script installed and executable" test -x "$IH/.local/bin/vm-spice-autoresize"
check "install: Exec points to the installed script" \
    grep -qx "Exec=\"$IH/.local/bin/vm-spice-autoresize\"" "$IH/.config/autostart/vm-spice-autoresize.desktop"
if command -v desktop-file-validate >/dev/null 2>&1; then
    check "install: desktop-file-validate" desktop-file-validate "$IH/.config/autostart/vm-spice-autoresize.desktop"
fi
check "install: no temp files left" bash -c "! ls -A '$IH/.config/autostart' | grep -q '^\.'"
check "install: hint when ~/.local/bin is not in PATH" grep -q "is not in PATH yet" "$T/out"
check "install --no-start: nothing started" no_helper

"${IENV[@]}" "${XENV[@]}" "$SRC/install.sh" >"$T/out" 2>&1
check "install in XFCE: starts the helper" grep -q "Started\." "$T/out"
check "install in XFCE: notes that spice-vdagent is not running" grep -q "installed but not running" "$T/out"
check "install in XFCE: shows how to enable spice-vdagent" grep -qF "sudo systemctl enable --now spice-vdagentd" "$T/out"
P1=$(helper_pid)
check "install in XFCE: helper running" test -n "$P1"
check "install in XFCE: helper cwd is /" test "$(readlink "/proc/$P1/cwd")" = /

"${IENV[@]}" "${XENV[@]}" "$SRC/install.sh" >"$T/out" 2>&1
P2=$(helper_pid)
replaced() { [ -n "$P2" ] && [ "$P2" != "$P1" ] && ! proc_alive "$P1"; }
check "re-install: old copy replaced by a new one" wait_for 3 replaced

"${IENV[@]}" "$SRC/install.sh" --no-start >"$T/out" 2>&1
check "re-install --no-start: running copy left alone" test "$(helper_pid)" = "$P2"
check "re-install --no-start: says so" grep -q "keeps running until then" "$T/out"

"${IENV[@]}" "$SRC/install.sh" --uninstall >"$T/out" 2>&1
check "uninstall: exit 0" test $? -eq 0
check "uninstall: helper stopped" wait_for 3 no_helper
check "uninstall: files removed" bash -c "[ ! -e '$IH/.local/bin/vm-spice-autoresize' ] && [ ! -e '$IH/.config/autostart/vm-spice-autoresize.desktop' ]"
"${IENV[@]}" "$SRC/install.sh" --uninstall >"$T/out" 2>&1
check "uninstall twice: exit 0, nothing to remove" bash -c "[ $? -eq 0 ] && grep -q 'Nothing to remove' '$T/out'"

"${IENV[@]}" DISPLAY=:98 XDG_SESSION_TYPE=x11 XDG_CURRENT_DESKTOP=ubuntu:GNOME "$SRC/install.sh" >"$T/out" 2>&1
check "install in GNOME: not started (GNOME resizes by itself)" bash -c "grep -q 'resizes the screen by itself' '$T/out'"
check "install in GNOME: no helper" no_helper
"${IENV[@]}" DISPLAY=:98 XDG_SESSION_TYPE=x11 XDG_CURRENT_DESKTOP=KDE "$SRC/install.sh" >"$T/out" 2>&1
check "install in KDE: not started (the autostart entry's NotShowIn)" grep -q "resizes the screen by itself" "$T/out"
"${IENV[@]}" DISPLAY=:98 XDG_SESSION_TYPE=x11 "$SRC/install.sh" >"$T/out" 2>&1
check "install with a bare window manager: started" wait_for 3 has_helper
check "install with a bare window manager: says how to start it at login" grep -q "outside a desktop session" "$T/out"
"${IENV[@]}" "$SRC/install.sh" --uninstall >/dev/null 2>&1

SP="$T/home with space"
mkdir -p "$SP"
env -i HOME="$SP" PATH="$T/ibin:/usr/bin:/bin" FAKE_SCOPE="$T" "$SRC/install.sh" --no-start >/dev/null 2>&1
check "HOME with a space: installed" test -x "$SP/.local/bin/vm-spice-autoresize"
if command -v desktop-file-validate >/dev/null 2>&1; then
    check "HOME with a space: desktop-file-validate" desktop-file-validate "$SP/.config/autostart/vm-spice-autoresize.desktop"
fi
PC="$T/pct%uhome"
mkdir -p "$PC"
env -i HOME="$PC" PATH="$T/ibin:/usr/bin:/bin" FAKE_SCOPE="$T" "$SRC/install.sh" --no-start >/dev/null 2>&1
check "HOME with %: refused" test $? -eq 1
check "HOME with %: nothing installed" test ! -e "$PC/.local/bin/vm-spice-autoresize"

"${IENV[@]}" "$SRC/install.sh" --system >/dev/null 2>&1
check "install --system without root: refused" test $? -eq 1
"${IENV[@]}" FAKE_ROOT=1 "$SRC/install.sh" >/dev/null 2>&1
check "install as root without --system: refused" test $? -eq 1

# system scope, staged in DESTDIR with a fake root id
SR=$T/sysroot
"${IENV[@]}" FAKE_ROOT=1 DESTDIR="$SR" "$SRC/install.sh" --system >"$T/out" 2>&1
check "install --system: exit 0" test $? -eq 0
check "install --system: script" test -x "$SR/usr/local/bin/vm-spice-autoresize"
check "install --system: Exec is the run-time path" \
    grep -qx 'Exec="/usr/local/bin/vm-spice-autoresize"' "$SR/etc/xdg/autostart/vm-spice-autoresize.desktop"
"${IENV[@]}" "${XENV[@]}" "$SRC/install.sh" >/dev/null 2>&1        # plus a per-user copy, running
P3=$(helper_pid)
"${IENV[@]}" FAKE_ROOT=1 DESTDIR="$SR" "$SRC/install.sh" --system --uninstall >"$T/out" 2>&1
check "uninstall --system: files removed" bash -c "[ ! -e '$SR/usr/local/bin/vm-spice-autoresize' ] && [ ! -e '$SR/etc/xdg/autostart/vm-spice-autoresize.desktop' ]"
check "uninstall --system: per-user helper left running" proc_alive "$P3"
"${IENV[@]}" FAKE_ROOT=1 DESTDIR="$SR" "$SRC/install.sh" --system >/dev/null 2>&1
"${IENV[@]}" XDG_CONFIG_DIRS="$SR/etc/xdg" "$SRC/install.sh" --uninstall >"$T/out" 2>&1
check "user uninstall: points out the remaining system-wide install" grep -q "A system-wide installation remains" "$T/out"
check "user uninstall: the hint has a runnable command" grep -qF "sudo bash $SRC/install.sh --system --uninstall" "$T/out"
check "user uninstall: helper stopped" wait_for 3 no_helper

SR2=$T/stage
"${IENV[@]}" DESTDIR="$SR2" "$SRC/install.sh" --system >/dev/null 2>&1
check "DESTDIR staging works without root" test -x "$SR2/usr/local/bin/vm-spice-autoresize"
"${IENV[@]}" DESTDIR="$SR2" "$SRC/install.sh" >/dev/null 2>&1
check "DESTDIR without --system: refused" test $? -eq 2

"${IENV[@]}" "${XENV[@]}" "$SRC/install.sh" >/dev/null 2>&1
P4=$(helper_pid)
"${IENV[@]}" DISPLAY=localhost:10.0 XDG_SESSION_TYPE=x11 XDG_CURRENT_DESKTOP=XFCE \
    VM_SPICE_AUTORESIZE_SYSFS="$T/nosys" "$SRC/install.sh" >"$T/out" 2>&1
check "session where it cannot work (ssh -X): running copy left alone" proc_alive "$P4"
check "session where it cannot work: says why" grep -q "cannot work in this session" "$T/out"
"${IENV[@]}" "$SRC/install.sh" --uninstall >/dev/null 2>&1

"${IENV[@]}" DISPLAY=:98 XDG_SESSION_TYPE=x11 XDG_CURRENT_DESKTOP=i3 "$SRC/install.sh" >"$T/out" 2>&1
check "i3: started" wait_for 3 has_helper
check "i3 without dex: says how to start it at login" grep -q "only through dex" "$T/out"
mkdir -p "$T/dexbin"; printf '#!/bin/sh\nexit 0\n' > "$T/dexbin/dex"; chmod +x "$T/dexbin/dex"
"${IENV[@]}" DISPLAY=:98 XDG_SESSION_TYPE=x11 XDG_CURRENT_DESKTOP=i3 PATH="$T/dexbin:$T/ibin:$T/bin:/usr/bin:/bin" \
    "$SRC/install.sh" >"$T/out" 2>&1
check "i3 with dex: autostart covers it, no extra note" bash -c "! grep -q 'only through dex' '$T/out'"
"${IENV[@]}" "$SRC/install.sh" --uninstall >/dev/null 2>&1

(cd "$T" && env -i HOME="$IH" PATH="$T/ibin:/usr/bin:/bin" FAKE_SCOPE="$T" CDPATH="$T" \
    bash src/install.sh --no-start >/dev/null 2>&1)
check "exported CDPATH: install still works" test $? -eq 0
"${IENV[@]}" "$SRC/install.sh" --uninstall >/dev/null 2>&1

NV=$T/novdagent
mkdir -p "$NV"
env -i HOME="$NV" PATH="$T/ibin:$T/bin:/usr/bin:/bin" FAKE_SCOPE="$T" VM_SPICE_AUTORESIZE_VDAGENT=no-such-agent \
    "$SRC/install.sh" --no-start >"$T/out" 2>&1
check "install without spice-vdagent: refused" test $? -eq 1
check "install without spice-vdagent: says how to install it" grep -q "sudo apt install spice-vdagent" "$T/out"
check "install without spice-vdagent: says how to enable it" grep -qF "sudo systemctl enable --now spice-vdagentd" "$T/out"
check "install without spice-vdagent: nothing installed" test ! -e "$NV/.local/bin/vm-spice-autoresize"

out=$("$SRC/install.sh" --help)
check "install --help: no stray code line" bash -c "! grep -q 'set -eu' <<<'$out'"
check "sh install.sh --help works (re-runs itself with bash)" bash -c "sh '$SRC/install.sh' --help | grep -q -- --no-start"
"$SRC/install.sh" --frobnicate >/dev/null 2>&1
check "install: unknown option exits 2" test $? -eq 2
mkdir -p "$T/lonely"; cp "$SRC/install.sh" "$T/lonely/"
"${IENV[@]}" "$T/lonely/install.sh" --no-start >"$T/out" 2>&1
check "install without the other files: refused" bash -c "[ $? -eq 1 ] && grep -q 'Missing' '$T/out'"

echo
echo "passed: $pass, failed: $fail"
[ "$fail" -eq 0 ]
