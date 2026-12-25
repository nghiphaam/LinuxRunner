# LinuxRunner: every login gets a UTF-8 locale and a terminal type that exists.
# The app writes this file at each start; change /etc/locale.conf or
# /etc/default/locale for another language, not this file.
#
# Without a UTF-8 locale a program takes each byte of "ế" for a character of
# its own: letters show as "??", Backspace leaves half of one behind. Some
# systems here set none, and an SSH client often sends one that is not
# installed ("vi_VN.UTF-8", or plain "UTF-8" from a Mac), which is as good as none.
_lr_utf8() {
    case "${LC_ALL:-${LC_CTYPE:-${LANG:-}}}" in
        C.UTF-8 | C.utf8) return 0 ;;
        *.[Uu][Tt][Ff]8* | *.[Uu][Tt][Ff]-8*) ;;
        C | POSIX) [ -n "${LC_ALL:-}" ]; return ;; # LC_ALL=C is somebody's decision
        *) return 1 ;;
    esac
    # musl has every UTF-8 locale and no locale command.
    command -v locale >/dev/null 2>&1 || return 0
    [ "$(locale charmap 2>/dev/null)" = UTF-8 ]
}
# bash itself complains about a locale that is not there, also while it goes.
{
if ! _lr_utf8; then
    unset LC_ALL LC_CTYPE
    if ! _lr_utf8; then
        LANG=
        for _lr_file in /etc/locale.conf /etc/default/locale; do
            [ -z "$LANG" ] && [ -r "$_lr_file" ] || continue
            LANG=$(sed -n 's/^[[:space:]]*LANG=//p' "$_lr_file" 2>/dev/null | tail -n 1 | tr -d "\"'")
        done
        export LANG
        _lr_utf8 || LANG=C.UTF-8
    fi
fi
# The same for the other categories a client sends: perl, apt and man warn
# about each that is not installed.
if [ -n "${LC_TIME:-}${LC_NUMERIC:-}${LC_COLLATE:-}${LC_MONETARY:-}${LC_MESSAGES:-}" ] && command -v locale >/dev/null &&
    [ -n "$(locale 2>&1 >/dev/null)" ]; then
    unset LC_NUMERIC LC_TIME LC_COLLATE LC_MONETARY LC_MESSAGES LC_PAPER LC_NAME LC_ADDRESS LC_TELEPHONE LC_MEASUREMENT LC_IDENTIFICATION
fi
# Backspace in programs without their own line editor (cat, read, passwd) then
# removes a whole letter; many SSH clients do not ask for it.
if [ -t 0 ] && _lr_utf8; then stty iutf8; fi
} 2>/dev/null
unset -f _lr_utf8 2>/dev/null
unset _lr_file
# Ghostty, kitty and others name themselves; vim, htop and tmux do not start
# when their description is not installed on this side.
case "${TERM:-}" in
    xterm-ghostty | ghostty | xterm-kitty | alacritty* | wezterm | foot* | rio | contour*)
        for _lr_dir in "$HOME/.terminfo" /etc/terminfo /lib/terminfo /usr/lib/terminfo /usr/share/terminfo; do
            for _lr_entry in "$_lr_dir"/?/"$TERM" "$_lr_dir"/??/"$TERM"; do [ -e "$_lr_entry" ] && break 2; done
        done
        [ -e "${_lr_entry:-}" ] || export TERM=xterm-256color
        unset _lr_dir _lr_entry ;;
esac
