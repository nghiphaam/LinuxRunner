#!/bin/sh
# GNOME Shell as a Wayland session inside this session's X server.
# Usage: gnome-wayland.sh <session directory>   (as the desktop user, DISPLAY set)
#
# `gnome-shell --devkit` is upstream's nested mode since GNOME 49: Mutter renders
# to a virtual monitor and its viewer (mutter-dev-bin) shows that monitor through
# PipeWire and returns pointer and keyboard through libei. window-fit gives the
# viewer the whole screen and Mutter resizes the monitor to match.
# GNOME 46 to 48: `gnome-shell --nested`, Mutter's output is itself a window of
# the X server. If that never becomes ready, the X11 session starts instead.
set -eu
session=$1; base=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
major=$(dpkg-query -W -f='${Version}' gnome-shell 2>/dev/null | sed 's/^[0-9]*://;s/[^0-9].*//')
viewer=/usr/libexec/mutter-devkit devkit=1 tools='gnome-shell gsettings xhost'
if [ "${major:-49}" -lt 49 ]; then devkit=0; else tools="$tools pipewire wireplumber"; fi
for tool in $tools; do
    command -v "$tool" >/dev/null || { echo "GNOME_WAYLAND: missing=$tool"; exit 127; }
done
if [ "$devkit" = 1 ]; then
[ -x "$viewer" ] && [ -x "$base/window-fit" ] || { echo 'GNOME_WAYLAND: missing=mutter-devkit or window-fit; install GNOME again in Settings'; exit 127; }

# The viewer is a developer tool with its own title bar. GLib can replace a
# program's built-in interface files: hide the title bar and window border in
# the installed version's own definitions. If they ever change shape, the bar
# simply stays visible.
ui="$session/devkit-ui"; mkdir -p "$ui"
if command -v gresource >/dev/null; then
    prefix=
    for resource in $(gresource list "$viewer" 2>/dev/null); do
        case "$resource" in */mdk-main-window.ui|*/mdk-devkit.css) gresource extract "$viewer" "$resource" > "$ui/${resource##*/}" && prefix=${resource%/*};; esac
    done
    if [ -n "$prefix" ] && [ -s "$ui/mdk-main-window.ui" ]; then
        sed -i 's|<object class="GtkHeaderBar" id="headerbar">|&<property name="visible">False</property>|' "$ui/mdk-main-window.ui"
        printf '\nwindow, window.csd, window.solid-csd { margin: 0; padding: 0; border: none; border-radius: 0; outline: none; box-shadow: none; }\n' >> "$ui/mdk-devkit.css"
        export G_RESOURCE_OVERLAYS="$prefix=$ui"
    fi
fi
fi

# A small extension: the viewer counts as a screen share, so GNOME shows a "stop
# sharing" button that would switch the display off; it hides that. It is
# GNOME's side of copy and paste with iOS (clipboard-session.sh). And GNOME 46
# gives up on programs that need X11 when it cannot ask systemd for its settings
# service first; there is no systemd here and the service is not needed.
id=display@linuxrunner; extension="${XDG_DATA_HOME:-$HOME/.local/share}/gnome-shell/extensions/$id"
mkdir -p "$extension"
printf '{"uuid":"%s","name":"LinuxRunner Display","description":"Hides the screen sharing indicator (the shared screen is this display) and joins the clipboard with iOS.","shell-version":["%s"]}\n' "$id" "$major" > "$extension/metadata.json"
cat > "$extension/extension.js" <<'JS'
import Gio from 'gi://Gio';
import GLib from 'gi://GLib';
import Meta from 'gi://Meta';
import St from 'gi://St';
import * as Main from 'resource:///org/gnome/shell/ui/main.js';
const CLIPBOARD = `<node><interface name="org.linuxrunner.Clipboard"><method name="Load"/></interface></node>`;
const folder = `${GLib.get_user_runtime_dir()}/linuxrunner-clipboard`;
export default class {
    // from iOS: clip-bridge wrote the text and calls this
    Load() {
        const [ok, bytes] = GLib.file_get_contents(`${folder}/to-desktop`);
        if (!ok) return;
        this._text = new TextDecoder().decode(bytes);
        St.Clipboard.get_default().set_text(St.ClipboardType.CLIPBOARD, this._text);
    }
    _copied() {
        St.Clipboard.get_default().get_text(St.ClipboardType.CLIPBOARD, (_, text) => {
            if (!text || text === this._text) return;
            this._text = text;
            try {
                const put = Gio.Subprocess.new([`${folder}/clip-bridge`, '--put', folder], Gio.SubprocessFlags.STDIN_PIPE);
                put.communicate_utf8_async(text, null, null);
            } catch (e) { console.log(`LinuxRunner clipboard: ${e.message}`); }
        });
    }
    enable() {
        this._object = Gio.DBusExportedObject.wrapJSObject(CLIPBOARD, this);
        this._object.export(Gio.DBus.session, '/org/linuxrunner/Clipboard');
        this._selection = global.display.get_selection();
        this._owner = this._selection.connect('owner-changed', (_, type) => {
            if (type === Meta.SelectionType.SELECTION_CLIPBOARD) this._copied();
        });
        this._startX11 = Main.wm._startX11Services;
        if (this._startX11) Main.wm._startX11Services = task => task.return_boolean(true);
        this._held = [];
        for (const role of ['screenSharing', 'screenRecording']) {
            const item = Main.panel.statusArea[role]?.container;
            if (!item) continue;
            item.hide();
            this._held.push([item, item.connect('show', () => item.hide())]);
        }
    }
    disable() {
        if (this._startX11) Main.wm._startX11Services = this._startX11;
        this._selection.disconnect(this._owner);
        this._object.unexport();
        for (const [item, signal] of this._held) item.disconnect(signal);
        this._held = [];
    }
}
JS
enabled=$(gsettings get org.gnome.shell enabled-extensions 2>/dev/null || echo '@as []')
case "$enabled" in *"$id"*) ;; *'[]') gsettings set org.gnome.shell enabled-extensions "['$id']";; *) gsettings set org.gnome.shell enabled-extensions "${enabled%]}, '$id']";; esac

# First start of an account; later choices in GNOME Settings are kept.
# iOS locks the device itself, and GNOME's lock needs a login manager that does
# not run here. Animations cost whole seconds without a GPU.
defaults="${XDG_CONFIG_HOME:-$HOME/.config}/linuxrunner-gnome-wayland"
if [ ! -e "$defaults" ]; then
    gsettings set org.gnome.desktop.session idle-delay 0 || true
    gsettings set org.gnome.desktop.screensaver lock-enabled false || true
    gsettings set org.gnome.desktop.interface enable-animations false || true
    mkdir -p "${defaults%/*}" && : > "$defaults"
fi

# Mutter gives every program it starts, its viewer included, the X authority of
# its own Xwayland. Let this same user (who owns the cookie) in without it.
xhost "+SI:localuser:$(id -un)" >/dev/null || { echo 'GNOME_WAYLAND: xhost failed'; exit 1; }

pids=
stop() { trap - EXIT; for pid in $pids; do kill "$pid" 2>/dev/null || true; done; }
trap stop EXIT; trap 'exit 143' HUP INT TERM
# Programs that the session bus starts (Terminal, portals) belong inside the
# desktop too; the bus still has this X server's settings.
dbus-update-activation-environment WAYLAND_DISPLAY=wayland-1 XDG_SESSION_TYPE=wayland QT_QPA_PLATFORM='wayland;xcb' || true
/bin/sh "$base/clipboard-session.sh" gnome "$session" > "$session/clipboard.log" 2>&1 & pids=$!
if [ "$devkit" = 1 ]; then
pipewire > "$session/pipewire.log" 2>&1 & pids="$pids $!"
i=0; until [ -S "$XDG_RUNTIME_DIR/pipewire-0" ]; do i=$((i+1)); [ "$i" -lt 600 ] || { echo 'GNOME_WAYLAND: PipeWire did not start'; exit 1; }; sleep .1; done
wireplumber > "$session/wireplumber.log" 2>&1 & pids="$pids $!"
"$base/window-fit" mutter-devkit > "$session/window-fit.log" 2>&1 & pids="$pids $!"
else
geometry=$(xwininfo -root 2>/dev/null | awk '/-geometry/{split($2,g,"+"); print g[1]}')
export MUTTER_DEBUG_DUMMY_MODE_SPECS="${geometry:-1024x768}"
fi

# GTK 4 programs and the viewer draw with cairo unless Mesa has a GPU here.
# Not wayland-0: that is what a program without WAYLAND_DISPLAY looks for, and
# the viewer itself must find the X server, not the compositor it shows.
if [ "$devkit" = 1 ]; then nested=--devkit; else nested="--nested --wayland"; fi
# shellcheck disable=SC2086
run() { gnome-shell $nested --wayland-display wayland-1 & shell=$!; pids="$pids $shell"; status=0; wait "$shell" || status=$?; }
if (exec 3<>/dev/dri/renderD129) 2>/dev/null; then
    echo 'GNOME_WAYLAND: renderer=virgl (GPU)'
    started=$(date +%s); run
    # A GPU that cannot carry the compositor ends it at once: use software.
    if [ "$status" = 0 ] || [ $(( $(date +%s) - started )) -ge 60 ]; then exit "$status"; fi
    echo "GNOME_WAYLAND: GPU start failed status=$status; using software rendering"
fi
echo 'GNOME_WAYLAND: renderer=software'
export LIBGL_ALWAYS_SOFTWARE=1 GSK_RENDERER=cairo
run
if [ "$devkit" = 1 ] || [ -e "$session/stop" ] || [ -e "$session/desktop-state" ]; then exit "$status"; fi
echo "GNOME_WAYLAND: ended before it was ready status=$status; fallback=x11"
export XDG_SESSION_TYPE=x11
dbus-update-activation-environment WAYLAND_DISPLAY= XDG_SESSION_TYPE=x11 QT_QPA_PLATFORM=xcb || true
gnome-shell --x11 --replace & shell=$!; pids="$pids $shell"
status=0; wait "$shell" || status=$?
exit "$status"
