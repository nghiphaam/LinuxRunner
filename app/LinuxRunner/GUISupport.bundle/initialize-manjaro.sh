#!/bin/sh
# Manjaro ARM first start. Called by the app's PID 1. The official Manjaro ARM
# root filesystem is used as published (pacman, Manjaro's signed repositories);
# no systemd boot. Same steps as LinuxRunner's Arch Linux ARM first start.
set -u
umask 022
mkdir -p /tmp /run /var/lib/linuxrunner /var/cache/pacman/pkg /var/log /root
chmod 1777 /tmp
# pacman 7 confines downloads with Landlock and seccomp, which LinuxRunner does
# not implement yet; use pacman's documented switches (downloads stay signed).
# The image has pacman 6, which does not know them: the hook runs when an
# upgrade brings pacman 7. No sed here: the image does not have it. Also for
# installations made by older versions.
if [ ! -f /etc/pacman.d/hooks/linuxrunner-sandbox.hook ]; then
    mkdir -p /etc/pacman.d/hooks /usr/local/lib/linuxrunner
    cat > /usr/local/lib/linuxrunner/pacman-sandbox <<'SCRIPT'
#!/bin/sh
# LinuxRunner: pacman 7's download sandbox needs kernel features that are not here.
version=$(pacman -Q pacman) || exit 0
version=${version#pacman } version=${version#*:}
case "$version" in
    [0-6].*) exit 0;;
    7.0.*) options=DisableSandbox;;
    *) options='DisableSandboxFilesystem DisableSandboxSyscalls';;
esac
for option in $options; do
    grep -q "^[[:space:]]*$option[[:space:]]*$" /etc/pacman.conf && continue
    printf '\n[options]\n%s\n' "$option" >> /etc/pacman.conf
done
SCRIPT
    chmod 755 /usr/local/lib/linuxrunner/pacman-sandbox
    cat > /etc/pacman.d/hooks/linuxrunner-sandbox.hook <<'HOOK'
[Trigger]
Operation = Install
Operation = Upgrade
Type = Package
Target = pacman
[Action]
Description = Adjusting pacman for LinuxRunner...
When = PostTransaction
Exec = /usr/local/lib/linuxrunner/pacman-sandbox
HOOK
    /usr/local/lib/linuxrunner/pacman-sandbox
fi
# The image has no UTF-8 locale at all (its C library should bring C.UTF-8):
# accented letters broke. localedef puts it in the locale archive, where it
# cannot conflict with a file of a later glibc package.
if [ "$(LC_ALL=C.UTF-8 locale charmap 2>/dev/null)" != UTF-8 ]; then
    mkdir -p /usr/lib/locale
    # bsdcat (pacman's own libarchive): the image has no gzip for localedef.
    bsdcat /usr/share/i18n/charmaps/UTF-8.gz > /tmp/linuxrunner-UTF-8 && localedef -i C -f /tmp/linuxrunner-UTF-8 C.UTF-8 2>/dev/null
    rm -f /tmp/linuxrunner-UTF-8
    [ "$(LC_ALL=C.UTF-8 locale charmap 2>/dev/null)" = UTF-8 ] || echo 'MANJARO_INIT: no UTF-8 locale'
fi
[ -f /var/lib/linuxrunner/initialized ] && exit 0
. /etc/os-release
case "$ID" in manjaro-arm|manjaro) ;; *) echo 'MANJARO_INIT: FAIL wrong distribution'; exit 1;; esac
[ -x /usr/bin/pacman ] || { echo 'MANJARO_INIT: FAIL pacman missing'; exit 1; }
# The image's resolv.conf names systemd-resolved's stub (127.0.0.53), which
# does not run here; the app writes the device's resolvers at each boot.
grep -v '^nameserver 127\.0\.0\.53' /etc/resolv.conf 2>/dev/null | grep -q '^nameserver [0-9]' || { rm -f /etc/resolv.conf; printf 'nameserver 1.1.1.1\nnameserver 8.8.8.8\n' > /etc/resolv.conf; }
echo 'MANJARO_INIT: system users and runtime files'
systemd-sysusers >/dev/null 2>&1 || echo 'MANJARO_INIT: systemd-sysusers reported errors'
systemd-tmpfiles --create >/dev/null 2>&1
ldconfig 2>/dev/null
# The image is shared by every download: this installation's own machine id.
if [ ! -f /var/lib/linuxrunner/machine-id-regenerated ]; then
    od -An -N16 -tx1 /dev/urandom | tr -d ' \n' > /etc/machine-id.new
    [ "$(wc -c < /etc/machine-id.new)" -eq 32 ] || { echo 'MANJARO_INIT: FAIL machine-id generation'; exit 1; }
    echo >> /etc/machine-id.new; chmod 0444 /etc/machine-id.new; mv /etc/machine-id.new /etc/machine-id
    : > /var/lib/linuxrunner/machine-id-regenerated
fi
# The image's root account has an empty password: lock it. LinuxRunner's
# account step creates the user's own account.
hash=$(grep '^root:' /etc/shadow | cut -d: -f2)
case "$hash" in '!'*|'*'*) ;; *) passwd -l root >/dev/null 2>&1 && echo 'MANJARO_INIT: locked the empty root password';; esac
grep -q '^Server' /etc/pacman.d/mirrorlist 2>/dev/null ||
    printf 'Server = https://mirror.manjaro.org/arm-stable/$repo/$arch\nServer = https://ftp.halifax.rwth-aachen.de/manjaro/arm-stable/$repo/$arch\n' > /etc/pacman.d/mirrorlist
echo 'MANJARO_INIT: certificates and pacman keyring'
update-ca-trust >/dev/null 2>&1
pacman-key --init >/dev/null 2>&1 || { echo 'MANJARO_INIT: FAIL pacman keyring'; exit 1; }
pacman-key --populate archlinuxarm manjaro manjaro-arm >/dev/null 2>&1 || pacman-key --populate >/dev/null 2>&1 ||
    { echo 'MANJARO_INIT: FAIL pacman keyring'; exit 1; }
printf 'distribution=manjaro\nbase_validation=passed\n' > /var/lib/linuxrunner/initialized
echo 'MANJARO_INIT: PASS'
