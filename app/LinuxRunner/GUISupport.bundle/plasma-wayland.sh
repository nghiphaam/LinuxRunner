#!/bin/sh
# KDE Plasma as a Wayland session inside this session's X server.
# Usage: plasma-wayland.sh <session directory>   (as the desktop user, DISPLAY set)
#
# Upstream's own session (startplasma-wayland); only KWin is told to show its
# output as a window that fills this X server, so the viewer, input and external
# display are those of every other desktop. If the Wayland session never becomes
# ready and Plasma's X11 session is installed, that one starts instead.
set -eu
session=$1; base=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
runtime_dir=$XDG_RUNTIME_DIR
wrapper=$(command -v kwin_wayland_wrapper) || { echo 'PLASMA_WAYLAND: missing=kwin_wayland_wrapper; install KDE Plasma again in Settings'; exit 127; }
geometry=$(xwininfo -root 2>/dev/null | awk '/-geometry/{split($2,g,"+"); print g[1]}')
case "$geometry" in [0-9]*x[0-9]*) ;; *) echo 'PLASMA_WAYLAND: display size unknown'; exit 1;; esac

# Plasma starts kwin_wayland_wrapper by name and offers no option for KWin's
# window size (1024x768): put the options in front of its own.
bin="$runtime_dir/linuxrunner-bin"; mkdir -p "$bin"; rm -f "$bin/kwin-pid"
cat > "$bin/kwin_wayland_wrapper" <<SHIM
#!/bin/sh
echo \$\$ > "$bin/kwin-pid"
exec "$wrapper" --x11-display "$DISPLAY" --width "${geometry%x*}" --height "${geometry#*x}" --no-lockscreen "\$@"
SHIM
chmod 755 "$bin/kwin_wayland_wrapper"

pid= clipboard=
stop() { trap - EXIT; for child in $pid $clipboard; do kill "$child" 2>/dev/null || true; done; }
trap stop EXIT; trap 'exit 143' HUP INT TERM
(
    . "$base/plasma-defaults.sh"
    unset WAYLAND_DISPLAY GDK_BACKEND
    # KWin draws with QPainter: no GPU reaches this display.
    export PATH="$bin:$PATH" KWIN_COMPOSE=Q XDG_SESSION_TYPE=wayland
    export QT_QPA_PLATFORM="wayland;xcb" QT_QUICK_BACKEND=software QSG_RENDER_LOOP=basic QT_OPENGL=software LIBGL_ALWAYS_SOFTWARE=1
    exec startplasma-wayland
) & pid=$!
/bin/sh "$base/clipboard-session.sh" kde "$session" > "$session/clipboard.log" 2>&1 & clipboard=$!
# Plasma's launcher keeps waiting when KWin is gone: end it until the desktop
# has been ready once. (KWin's wrapper itself restarts a crashed KWin.)
(
    while [ ! -e "$session/desktop-state" ] && kill -0 "$pid" 2>/dev/null; do
        sleep 2
        kwin=$(cat "$bin/kwin-pid" 2>/dev/null) && [ -n "$kwin" ] && ! kill -0 "$kwin" 2>/dev/null || continue
        echo 'PLASMA_WAYLAND: KWin ended'; kill "$pid" 2>/dev/null; sleep 5; kill -KILL "$pid" 2>/dev/null; exit
    done
) &
status=0; wait "$pid" || status=$?
if [ -e "$session/stop" ] || [ -e "$session/desktop-state" ]; then exit "$status"; fi
echo "PLASMA_WAYLAND: ended before it was ready status=$status"
command -v startplasma-x11 >/dev/null && command -v kwin_x11 >/dev/null || exit "$status"
echo 'PLASMA_WAYLAND: fallback=x11'
kill "$clipboard" 2>/dev/null || true; clipboard=   # X11 shares its clipboard by itself
export XDG_SESSION_TYPE=x11 QT_QPA_PLATFORM=xcb
startplasma-x11 & pid=$!
status=0; wait "$pid" || status=$?
exit "$status"
