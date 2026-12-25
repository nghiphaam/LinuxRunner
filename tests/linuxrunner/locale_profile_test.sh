#!/bin/sh
# Login locale for every distribution (GUISupport.bundle/locale-profile.sh).
# Needs a glibc system without vi_VN; run it with each shell to be supported:
#   for s in dash "bash --norc" zsh ksh; do sh tests/linuxrunner/locale_profile_test.sh $s; done
script=$(cd "$(dirname "$0")/../.." && pwd)/app/LinuxRunner/GUISupport.bundle/locale-profile.sh
fails=0
[ $# -gt 0 ] || set -- sh
expect() { # name, wanted, variables...
    name=$1 want=$2; shift 2
    got=$(env -i HOME=/nonexistent PATH="$PATH" "$@" $shell_command -c '. "$1"; echo "${LANG-}|${LC_ALL-}|${LC_CTYPE-}|${LC_TIME-}|${TERM-}|$(locale charmap 2>/dev/null)"' x "$script" 2>&1 | grep -v '^[a-z]*: warning: setlocale') # said by bash before the script runs
    if [ "$got" = "$want" ]; then echo "ok $name"; else echo "FAIL $name: $got, not $want"; fails=$((fails + 1)); fi
}
shell_command="$*"
expect "nothing set" "C.UTF-8||||x|UTF-8" TERM=x
expect "a Mac's LC_CTYPE=UTF-8" "C.UTF-8||||x|UTF-8" TERM=x LC_CTYPE=UTF-8
expect "a language that is not installed" "C.UTF-8||||x|UTF-8" TERM=x LANG=vi_VN.UTF-8
expect "LC_ALL that is not installed" "C.UTF-8||||x|UTF-8" TERM=x LANG=C.UTF-8 LC_ALL=vi_VN.UTF-8
expect "only LC_TIME is not installed" "C.UTF-8||||x|UTF-8" TERM=x LANG=C.UTF-8 LC_TIME=vi_VN.UTF-8
expect "not UTF-8" "C.UTF-8||||x|UTF-8" TERM=x LANG=en_US.ISO-8859-1
expect "LC_ALL=C is kept" "|C|||x|ANSI_X3.4-1968" TERM=x LC_ALL=C
expect "a good locale is kept" "C.utf8||C.UTF-8||x|UTF-8" TERM=x LANG=C.utf8 LC_CTYPE=C.UTF-8
expect "unknown terminal" "C.UTF-8||||xterm-256color|UTF-8" TERM=xterm-ghostty-nowhere LANG=C.UTF-8 TERM=contour-nowhere
expect "known terminal" "C.UTF-8||||xterm-256color|UTF-8" TERM=xterm-256color LANG=C.UTF-8
[ $fails = 0 ] && echo "PASS login locale ($shell_command)" || exit 1
