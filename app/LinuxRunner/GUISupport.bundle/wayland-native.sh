# Desktops that run as Wayland sessions inside this session's X server. Sourced
# by session.sh, desktop-components.sh and desktop-profile.sh.
#
# KDE Plasma does wherever its Wayland session is installed (plasma-wayland.sh;
# KWin 6 as a window). KWin refuses to run as root: root keeps the X11 session.
#
# GNOME 46 and later (Ubuntu 24.04, Zorin OS 18) does too; since GNOME 49 and
# Budgie 10.10 (Ubuntu 26.04) there is no X11 session any more. The viewer,
# input and external display are those of every other desktop:
#   GNOME   Mutter's nested mode, since 49 its devkit viewer (gnome-wayland.sh)
#   Budgie  labwc on wlroots' X11 backend, as Wayfire
# Older versions keep their X11 session.
# An account can go back to X11 where the desktop still has it:
#   echo x11 > ~/.config/linuxrunner/session-type
lr_wayland_desktop() { # desktop [start]   start: for this account, not only installed
    if [ "${2:-}" = start ] && [ "$(cat "${XDG_CONFIG_HOME:-$HOME/.config}/linuxrunner/session-type" 2>/dev/null)" = x11 ]; then
        case "$1" in
            plasma) ! command -v startplasma-x11 >/dev/null 2>&1 || ! command -v kwin_x11 >/dev/null 2>&1 || return 1;;
            gnome) lr_wayland_desktop gnome-devkit || return 1;;
        esac
    fi
    case "$1" in
        plasma)
            lr_version=
            [ "${2:-}" != start ] || [ "$(id -u)" != 0 ] || return 1
            [ "$(sed -n 's/^ID=//p' /etc/os-release 2>/dev/null | tr -d '"')" != steamos ] || return 1
            for lr_tool in startplasma-wayland kwin_wayland kwin_wayland_wrapper Xwayland; do command -v "$lr_tool" >/dev/null 2>&1 || return 1; done
            return 0;;
        gnome) lr_package=gnome-shell lr_first=46;;
        gnome-devkit) lr_package=gnome-shell lr_first=49;;
        budgie) lr_package=budgie-desktop lr_first=10.10;;
        *) return 1;;
    esac
    command -v dpkg >/dev/null 2>&1 || return 1
    # Installed version, or the one an installation would bring.
    lr_version=$(dpkg-query -W -f='${Version}' "$lr_package" 2>/dev/null) || lr_version=
    [ -n "$lr_version" ] || lr_version=$(apt-cache policy "$lr_package" 2>/dev/null | awk '$1 == "Candidate:" {print $2}')
    case "$lr_version" in ''|'(none)') return 1;; esac
    dpkg --compare-versions "${lr_version#*:}" ge "$lr_first"
}
