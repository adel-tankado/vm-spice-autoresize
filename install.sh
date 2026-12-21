#!/bin/bash
# Installer for vm-spice-autoresize.
#
#   ./install.sh                     install for the current user and start it
#   ./install.sh --uninstall         remove it for the current user
#   sudo ./install.sh --system       install for all users
#   sudo ./install.sh --system --uninstall
#   --no-start                       do not start it now, only at the next login
[ -n "${BASH_VERSION:-}" ] || exec bash "$0" "$@"   # started as `sh install.sh`
set -eu

NAME=vm-spice-autoresize
SRC=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
SELF=$SRC/install.sh
DESTDIR=${DESTDIR:-}                # staging root for --system (packaging, tests)
VDAGENT=${VM_SPICE_AUTORESIZE_VDAGENT:-spice-vdagent}
scope=user
action=install
start=1
tmp=

usage() { sed -n '4,8p' "$SELF" | sed 's/^# \{0,1\}//'; }

for arg in "$@"; do
    case $arg in
        --system)    scope=system ;;
        --uninstall) action=uninstall ;;
        --no-start)  start=0 ;;
        -h|--help)   usage; exit 0 ;;
        *)           echo "Unknown option: $arg" >&2; usage >&2; exit 2 ;;
    esac
done

if [ -n "$DESTDIR" ] && [ "$scope" != system ]; then
    echo "DESTDIR works only together with --system" >&2
    exit 2
fi

if [ "$scope" = system ]; then
    if [ -z "$DESTDIR" ] && [ "$(id -u)" -ne 0 ]; then
        echo "--system needs root: sudo bash $SELF $*" >&2
        exit 1
    fi
    EXEC=/usr/local/bin/$NAME           # path at run time
    BIN=$DESTDIR$EXEC
    AUTOSTART_DIR=$DESTDIR/etc/xdg/autostart
else
    if [ "$(id -u)" -eq 0 ]; then
        echo "As root without --system the files would go to /root." >&2
        echo "For your own user run it without sudo; for all users: sudo bash $SELF --system" >&2
        exit 1
    fi
    EXEC=$HOME/.local/bin/$NAME
    BIN=$EXEC
    AUTOSTART_DIR=${XDG_CONFIG_HOME:-$HOME/.config}/autostart
fi
BIN_DIR=${EXEC%/*}
DESKTOP=$AUTOSTART_DIR/$NAME.desktop

# pgrep/pkill pattern on the full command line (process names are cut to 15
# characters, too short for this name).
#   mine  copies started from this install's path
#   all   copies started from any path
pattern() {
    if [ "${1:-mine}" = all ]; then
        printf '/bin/bash .*/%s' "$NAME"
    else
        printf '/bin/bash %s' "$(printf '%s' "$EXEC" | sed 's/[][\.*^$+?(){}|]/\\&/g')"
    fi
}

# running [mine|all]
running() {
    if [ "${1:-mine}" = all ]; then
        pgrep -u "$(id -u)" -f -x "$(pattern all)" >/dev/null
    else
        pgrep -f -x "$(pattern)" >/dev/null
    fi
}

# stop_running [mine|all]. SIGTERM lets the helper stop udevadm and release its lock.
stop_running() {
    local i sig what=${1:-mine}
    [ -z "$DESTDIR" ] || return 0       # staging: nothing of ours runs
    running "$what" || return 0
    for sig in TERM KILL; do
        if [ "$what" = all ]; then
            pkill "-$sig" -u "$(id -u)" -f -x "$(pattern all)" || true
        else
            pkill "-$sig" -f -x "$(pattern)" || true
        fi
        for i in $(seq 1 50); do        # up to 5 s
            running "$what" || return 0
            sleep 0.1
        done
    done
}

# desktop_in LIST: is one of the names in XDG_CURRENT_DESKTOP in the ;-separated LIST?
desktop_in() {
    local d ds
    IFS=: read -ra ds <<<"${XDG_CURRENT_DESKTOP:-}"
    for d in "${ds[@]}"; do
        case ";$1" in *";$d;"*) return 0 ;; esac
    done
    return 1
}

# Desktops that switch to the host's size by themselves: the autostart entry's
# NotShowIn list, so the installer and autostart always agree.
self_resizing_desktop() {
    desktop_in "$(sed -n 's/^NotShowIn=//p' "$SRC/$NAME.desktop")"
}

# Started in its own systemd scope when possible, so that closing the terminal
# or app that ran the installer cannot stop the helper; cwd is /.
start_helper() {
    if command -v systemd-run >/dev/null 2>&1 &&
        systemd-run --user --scope --quiet --collect -- true >/dev/null 2>&1; then
        (cd / && exec setsid -f systemd-run --user --scope --quiet --collect -- "$BIN") \
            </dev/null >/dev/null 2>&1 || true
        sleep 2
        if running mine; then
            return 0
        fi
    fi
    (cd / && exec setsid -f "$BIN") </dev/null >/dev/null 2>&1 ||
        (cd / && exec setsid "$BIN" &) </dev/null >/dev/null 2>&1
    sleep 2
}

do_install() {
    local c f why missing=""
    for f in "$SRC/$NAME" "$SRC/$NAME.desktop"; do
        if [ ! -r "$f" ]; then
            echo "Missing $f: run install.sh from a complete copy of the repository" >&2
            exit 1
        fi
    done
    if [ -z "$DESTDIR" ] && ! command -v "$VDAGENT" >/dev/null 2>&1; then
        cat >&2 <<'EOF'
spice-vdagent is not installed. Without the SPICE guest agent, virt-manager does
not send the window size to the guest.

1. Install it:
     Debian, Ubuntu, Linux Mint:  sudo apt install spice-vdagent
     Fedora:                      sudo dnf install spice-vdagent
     Arch Linux:                  sudo pacman -S spice-vdagent
     openSUSE:                    sudo zypper install spice-vdagent

2. Start it now and at every boot:
     sudo systemctl enable --now spice-vdagentd

3. Log out and back in, then run this installer again.
EOF
        exit 1
    fi
    case $EXEC in
        *[\"\`\$\\%]* | *$'\n'*)
            echo "The path $EXEC contains characters that cannot go into the Exec= line of an autostart file" >&2
            exit 1 ;;
    esac
    for c in xrandr udevadm flock; do
        command -v "$c" >/dev/null 2>&1 || missing="$missing $c"
    done
    if [ -n "$missing" ]; then
        echo "Warning: not found:$missing" >&2
        echo "  xrandr is in the package x11-xserver-utils (Debian, Ubuntu, Mint), xorg-xrandr (Arch), xrandr (Fedora, openSUSE)" >&2
    fi

    install -Dm755 "$SRC/$NAME" "$BIN"
    mkdir -p "$AUTOSTART_DIR"
    tmp=$(mktemp "$AUTOSTART_DIR/.$NAME.XXXXXX")
    trap 'rm -f "$tmp"' EXIT
    sed "s|^Exec=.*|Exec=\"$(printf '%s' "$EXEC" | sed 's/[&|]/\\&/g')\"|" "$SRC/$NAME.desktop" > "$tmp"
    chmod 644 "$tmp"
    mv -f "$tmp" "$DESKTOP"
    echo "Installed:"
    echo "  $BIN"
    echo "  $DESKTOP"

    if [ "$scope" = system ]; then
        echo "The helper starts for every user at their next X11 login."
        return
    fi
    case ":$PATH:" in
        *":$BIN_DIR:"*) ;;
        *) echo "$BIN_DIR is not in PATH yet: until you log in again, run $BIN --status" ;;
    esac

    if [ "$start" = 0 ]; then
        echo "The helper will start at your next login."
        if running all; then
            echo "The copy that is already running keeps running until then."
        fi
    elif [ -z "${DISPLAY:-}" ] || [ -n "${WAYLAND_DISPLAY:-}" ]; then
        echo "This is not an X11 session: the helper will start at your next X11 login."
    elif self_resizing_desktop; then
        echo "$XDG_CURRENT_DESKTOP resizes the screen by itself: the helper was not started."
    elif ! why=$("$BIN" --dry-run 2>&1 >/dev/null); then
        echo "The helper cannot work in this session: ${why##*here: }"
        echo "Copies that are already running were left alone."
    else
        if ! pgrep -x "$VDAGENT" >/dev/null 2>&1; then
            echo "Note: spice-vdagent is installed but not running in this session. Run"
            echo "  sudo systemctl enable --now spice-vdagentd"
            echo "and log out and back in."
        fi
        stop_running all                # an older copy may be running
        start_helper
        if running mine; then
            echo "Started. Log: journalctl -t $NAME -f"
        else
            echo "Could not start it now; the reason is in the log: journalctl -t $NAME -n 5"
        fi
        if [ -z "${XDG_CURRENT_DESKTOP:-}" ]; then
            echo "Note: outside a desktop session, autostart may not run at login."
            echo "Add '$EXEC &' to your window manager's startup file."
        elif desktop_in "i3;" && ! command -v dex >/dev/null 2>&1 &&
            ! command -v dex-autostart >/dev/null 2>&1; then
            echo "Note: i3 runs autostart entries only through dex, which is not installed."
            echo "Install dex, or add these lines to ~/.config/i3/config:"
            echo "  exec --no-startup-id spice-vdagent"
            echo "  exec --no-startup-id $EXEC"
        fi
    fi
    echo
    "$BIN" --status || true
    echo
    echo "On the host, make sure virt-manager sends the window size:"
    echo "  View > Scale Display > Auto resize VM with window"
}

do_uninstall() {
    local f d dirs removed=()
    stop_running mine
    for f in "$BIN" "$DESKTOP"; do
        if [ -e "$f" ]; then
            rm -f "$f"
            removed+=("$f")
        fi
    done
    if [ ${#removed[@]} -gt 0 ]; then
        echo "Removed:"
        printf '  %s\n' "${removed[@]}"
    else
        echo "Nothing to remove: $BIN and $DESKTOP do not exist."
    fi
    if [ "$scope" = user ]; then
        f=${XDG_CONFIG_HOME:-$HOME/.config}/$NAME.disable
        if [ -e "$f" ]; then
            echo "Pause file kept: $f"
        fi
        if running all; then
            echo "A copy from another installation is still running; it stops when you log out."
        fi
        IFS=: read -ra dirs <<<"${XDG_CONFIG_DIRS:-/etc/xdg}"
        for d in "${dirs[@]}"; do
            if [ -e "$d/autostart/$NAME.desktop" ]; then
                echo "A system-wide installation remains ($d/autostart/$NAME.desktop)."
                echo "Remove it with: sudo bash $SELF --system --uninstall"
            fi
        done
    fi
    return 0
}

if [ "$action" = install ]; then
    do_install
else
    do_uninstall
fi
