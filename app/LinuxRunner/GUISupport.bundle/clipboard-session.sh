#!/bin/sh
# Copy and paste between the app and a Wayland desktop running inside this
# session's X server. Usage: clipboard-session.sh <kde|gnome> <session directory>
# Runs until the X server or this script ends. The helper is built once per
# account and version.
set -eu
base=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
# Klipper, Plasma's clipboard, is part of its shell. klipper [options] <method> [argument]
klipper() {
    options=; while case "$1" in --*) ;; *) false;; esac; do options="$options $1"; shift; done
    method=$1; shift
    # shellcheck disable=SC2086
    dbus-send --session $options --dest=org.kde.klipper /klipper "org.kde.klipper.klipper.$method" "$@"
}
if [ "$1" = kde-set ]; then   # from clip-bridge: a new text for the desktop
    [ "$(wc -c < "$2/to-desktop")" -le 100000 ] || exit 0   # one argument holds 128 KiB
    # Command substitution drops newlines at the end: x keeps them, then goes.
    text=$(cat "$2/to-desktop"; printf x)
    # Without waiting for the reply the call is dropped with the connection.
    klipper --print-reply --reply-timeout=5000 setClipboardContents "string:${text%x}" >/dev/null; exit
fi
tools="${XDG_CACHE_HOME:-$HOME/.cache}/linuxrunner"
helper="$tools/clip-bridge-$(sha256sum "$base/clip-bridge.c" | cut -c1-16)"
if [ ! -x "$helper" ]; then
    mkdir -p "$tools"; rm -f "$tools"/clip-bridge-*
    gcc -O2 "$base/clip-bridge.c" -lX11 -l:libXfixes.so.3 -o "$helper.new" && mv "$helper.new" "$helper" || { echo 'CLIPBOARD: helper build failed; no copy and paste with iOS'; exit 1; }
fi
dir="$XDG_RUNTIME_DIR/linuxrunner-clipboard"; mkdir -p -m 700 "$dir"
ln -sf "$helper" "$dir/clip-bridge"
bridge= watch=
stop() { trap - EXIT; for pid in $bridge $watch; do kill "$pid" 2>/dev/null || true; done; }
trap stop EXIT; trap 'exit 0' HUP INT TERM
case "$1" in
kde)
    # Its signals name the caller's private connection, so any sender counts.
    [ -p "$dir/signals" ] || mkfifo "$dir/signals"
    dbus-monitor --session "type='signal',interface='org.kde.klipper.klipper',member='clipboardHistoryUpdated'" > "$dir/signals" 2>/dev/null & watch=$!
    "$helper" "$dir" "exec /bin/sh '$base/clipboard-session.sh' kde-set '$dir'" & bridge=$!
    while read -r line; do
        case "$line" in *member=clipboardHistoryUpdated*) ;; *) continue;; esac
        # Literal replies are indented by three spaces.
        klipper --print-reply=literal --reply-timeout=5000 getClipboardContents 2>/dev/null | sed '1s/^   //' | "$helper" --put "$dir" || true
    done < "$dir/signals";;
gnome)
    # The LinuxRunner Display extension (gnome-wayland.sh) reads and offers texts.
    "$helper" "$dir" 'dbus-send --session --print-reply --reply-timeout=5000 --dest=org.gnome.Shell /org/linuxrunner/Clipboard org.linuxrunner.Clipboard.Load >/dev/null' & bridge=$!
    wait "$bridge";;
*) exit 2;;
esac
