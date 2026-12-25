#!/bin/sh
# Creates a Linux account: create-account.sh <name> <administrators group|-> [ask]
# The password's hash comes on standard input; with "ask" passwd asks for the
# password in the terminal instead. The app runs this through
# "sh -c", so nothing here depends on where the file is. Works with the tools
# of any distribution: shadow (most) or BusyBox (Alpine).
set -e
PATH=$PATH:/run/wrappers/bin:/run/current-system/sw/bin   # NixOS
name=$1 group=${2:--}
hash=
if [ "${3:-}" != ask ]; then
    stty -echo 2>/dev/null || true
    IFS= read -r hash
    [ -n "$hash" ] || { echo 'ACCOUNT: no password hash'; exit 1; }
fi
for shell in /bin/bash /usr/bin/bash /run/current-system/sw/bin/bash /bin/sh; do [ ! -x "$shell" ] || break; done
if grep -q "^$name:" /etc/passwd; then echo 'ACCOUNT: already there'
elif command -v useradd >/dev/null; then useradd --create-home --shell "$shell" -- "$name"
else adduser -D -h "/home/$name" -s "$shell" "$name"; fi
# The password first: an account whose group fails can still be used.
[ -z "$hash" ] || printf '%s:%s\n' "$name" "$hash" | chpasswd -e
if [ "$group" != - ]; then
    if command -v usermod >/dev/null; then
        grep -q "^$group:" /etc/group || groupadd --system "$group"
        usermod -aG "$group" -- "$name"
    else
        grep -q "^$group:" /etc/group || addgroup -S "$group"
        addgroup "$name" "$group"
    fi
    # Debian's own sudoers file has its sudo group and NixOS's has wheel.
    rules=/etc/sudoers.d/linuxrunner-wheel
    if [ "$group" != sudo ] && [ ! -d /nix/store ]; then
        mkdir -p /etc/sudoers.d
        [ -e $rules ] || printf '%%%s ALL=(ALL:ALL) ALL\n' "$group" > $rules
        # openSUSE asks for root's password, which nobody has set here: ask for
        # the user's own, as everywhere else.
        if ! grep -q targetpw $rules && cat /etc/sudoers /usr/etc/sudoers 2>/dev/null | grep -q '^Defaults[[:space:]]*targetpw'; then
            printf 'Defaults:%%%s !targetpw\n' "$group" >> $rules
        fi
        chmod 0440 $rules
    fi
fi
[ "${3:-}" != ask ] || exec passwd "$name"
echo 'ACCOUNT: ready'
