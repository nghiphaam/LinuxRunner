#!/bin/sh
# Package source conversion of upgrade-ubuntu.sh. Needs only sh and awk.
set -eu
cd "$(dirname "$0")/../../.."
. app/LinuxRunner/GUISupport.bundle/upgrade-ubuntu.sh
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
cat > "$work/ubuntu.sources" <<'X'
Types: deb
URIs: http://ports.ubuntu.com/ubuntu-ports/
Suites: noble noble-updates noble-backports
Components: main universe
Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg

Types: deb
URIs: https://ppa.launchpadcontent.net/x/y/ubuntu
Suites: noble
Components: main

Types: deb
URIs: https://packages.example.com/stable
Suites: stable
Components: main
X
cat > "$work/ubuntu.expected" <<'X'
Types: deb
URIs: http://ports.ubuntu.com/ubuntu-ports/
Suites: resolute resolute-updates resolute-backports
Components: main universe
Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg

Types: deb
URIs: https://ppa.launchpadcontent.net/x/y/ubuntu
Suites: noble
Components: main
Enabled: no

Types: deb
URIs: https://packages.example.com/stable
Suites: stable
Components: main
X
up_convert "$work/ubuntu.sources" | diff "$work/ubuntu.expected" -
printf '%s\n' 'deb http://ports.ubuntu.com/ubuntu-ports noble-security main' 'deb [signed-by=/k.gpg] https://pkgs.example.com/ubuntu noble main' 'deb https://example.org stable main' > "$work/old.list"
printf '%s\n' 'deb http://ports.ubuntu.com/ubuntu-ports resolute-security main' '# for noble, disabled by the upgrade: deb [signed-by=/k.gpg] https://pkgs.example.com/ubuntu noble main' 'deb https://example.org stable main' > "$work/list.expected"
up_convert "$work/old.list" | diff "$work/list.expected" -
echo 'UBUNTU_UPGRADE_SOURCES: PASS'
