# Ubuntu 24.04 LTS -> 26.04 LTS, in place. Sourced by desktop-profile.sh
# (`desktop-profile.sh ubuntu-upgrade`), which provides stage, classify_failure,
# support_fail and apt's unattended configuration answers.
#
# Ubuntu's own do-release-upgrade expects systemd, a reboot and a terminal, so
# this performs the same package work with apt directly:
#   1. finish and update 24.04 as it is
#   2. write 26.04 versions of the package sources beside the real ones; other
#      sources made for 24.04 are switched off there, not deleted
#   3. plan and download everything with those. Up to here a failure, or the
#      app being closed, leaves a normal 24.04 system
#   4. put the sources in place and install. Interrupted from here on, running
#      it again continues
# `ubuntu-upgrade-prepare` stops after step 3. The app then keeps a copy of the
# whole 24.04 system (fs/fake-snapshot.c) and only then asks for step 4.
# Accounts, home folders, settings and installed applications stay.
up_from=noble up_to=resolute up_version=26.04
up_state=/var/lib/linuxrunner/ubuntu-upgrade
up_options=
up_codename() { ( . /etc/os-release 2>/dev/null; printf '%s' "${VERSION_CODENAME:-}" ); }

# Prints a sources file (one-line or deb822) for the new release. Ubuntu's own
# entries are renamed; anything else that names the old release is disabled.
up_convert() { # file
    case "$1" in
    *.sources) awk -v from="$up_from" -v to="$up_to" '
        function flush(  i, official, dated, suites, off) {
            if (!n) return
            for (i = 1; i <= n; i++) {
                if (tolower(line[i]) ~ /^uris:/ && line[i] ~ /(\/\/([a-z0-9-]+\.)*ubuntu\.com\/)|(\/ubuntu-ports)/) official = 1
                if (tolower(line[i]) ~ /^suites:/ && line[i] ~ from) { dated = 1; suites = i }
                if (tolower(line[i]) ~ /^enabled:/) off = i
            }
            if (dated && official) gsub(from, to, line[suites])
            if (dated && !official) { if (off) line[off] = "Enabled: no"; else line[n] = line[n] "\nEnabled: no" }
            for (i = 1; i <= n; i++) print line[i]
            n = 0
        }
        /^[ \t]*$/ { flush(); print; next }
        { line[++n] = $0 }
        END { flush() }' "$1";;
    *) awk -v from="$up_from" -v to="$up_to" '
        /^[ \t]*deb(-src)?[ \t]/ && $0 ~ from {
            if ($0 ~ /(\/\/([a-z0-9-]+\.)*ubuntu\.com\/)|(\/ubuntu-ports)/) gsub(from, to)
            else $0 = "# for " from ", disabled by the upgrade: " $0
        } { print }' "$1";;
    esac
}
up_source_files() { for f in /etc/apt/sources.list /etc/apt/sources.list.d/*.list /etc/apt/sources.list.d/*.sources; do [ -f "$f" ] && [ ! -L "$f" ] && echo "$f"; done; }
up_prepare_sources() {
    rm -rf "$up_state/new" "$up_state/old"; mkdir -p "$up_state/new/sources.list.d" "$up_state/old/sources.list.d" || return 1
    : > "$up_state/new/sources.list"
    up_source_files > "$up_state/files"
    while read -r f; do
        name=${f#/etc/apt/}
        cp -p "$f" "$up_state/old/$name" && cp -p "$f" "$up_state/new/$name" && up_convert "$f" > "$up_state/new/$name" || return 1
        if ! cmp -s "$f" "$up_state/new/$name" && grep -q '^Enabled: no\|disabled by the upgrade' "$up_state/new/$name"; then
            echo "PROFILE: package source ${f##*/} was made for 24.04 and will be switched off"
        fi
    done < "$up_state/files"
    grep -qrs "$up_to" "$up_state/new"
}
up_place_sources() {
    while read -r f; do
        name=${f#/etc/apt/}
        cmp -s "$f" "$up_state/new/$name" || { cp -p "$up_state/new/$name" "$f.lr-new" && mv "$f.lr-new" "$f"; } || return 1
    done < "$up_state/files"
}
up_restore_sources() { while read -r f; do cp -p "$up_state/old/${f#/etc/apt/}" "$f"; done < "$up_state/files"; }
# up_apt <label> <apt arguments...>: progress to the app, output to the log.
up_apt() {
    up_label=$1; shift
    : > "$SUPPORT_DIR/apt-status"
    if apt-get -y $up_options -o APT::Status-Fd=3 -o Dpkg::Use-Pty=0 "$@" 3> "$SUPPORT_DIR/apt-status" > "$apt_log" 2>&1; then tail -n 3 "$apt_log"; return 0; fi
    tail -n 40 "$apt_log"; return 1
}
# Before the point of no return: forget the 26.04 lists, 24.04 is as it was.
up_abort() {
    [ -z "$1" ] || classify_failure "$1"
    rm -f /var/lib/apt/lists/*_dists_"$up_to"*; echo 'PROFILE: Ubuntu 24.04 is unchanged'
    support_fail PROFILE "ubuntu-upgrade-$2"
}

# Installing needs the new packages next to the old ones for a while, and with a
# copy of 24.04 kept, the old files stay on the device for good.
up_space() { # KiB still to be downloaded
    up_free=$(df -Pk / 2>/dev/null | awk 'NR==2 {print $4}')
    case "$up_free" in ''|*[!0-9]*) up_free=0;; esac
    up_used=$(dpkg-query -W -f='${Installed-Size}\n' 2>/dev/null | awk '{s += $1} END {print int(s)}')
    up_need=$((up_used + up_used / 8 + 524288 + $1))
    [ "$up_free" -gt 0 ] && [ "$up_free" -lt "$up_need" ] || return 0
    echo "PROFILE_FAILURE: category=INSUFFICIENT_STORAGE stage=check detail=about $((up_need / 1048576 + 1)) GB free is needed, $((up_free / 1048576)) GB is available"
    support_fail PROFILE ubuntu-upgrade-storage
}
# Did anyone edit the package sources after the upgrade was prepared?
up_sources_unchanged() {
    up_source_files | cmp -s - "$up_state/files" || return 1
    while read -r f; do cmp -s "$f" "$up_state/old/${f#/etc/apt/}" || return 1; done < "$up_state/files"
}
# Everything up to the point where 24.04 changes. Sets phase=ready.
up_prepare() {
    rm -f "$up_state/phase"
    stage "Checking free space"
    up_space 1048576
    # apt.conf/man-db: same reason as install_packages (index rebuilds).
    echo 'man-db man-db/auto-update boolean false' | debconf-set-selections 2>/dev/null || true
    stage "Updating Ubuntu 24.04 first"
    dpkg --configure -a >> "$apt_log" 2>&1 || true
    up_apt "Ubuntu 24.04 package lists" update || { classify_failure "Ubuntu 24.04 package lists"; support_fail PROFILE ubuntu-upgrade-lists; }
    cp "$apt_log" "$apt_log.update"
    up_apt "Ubuntu 24.04 repair" -f install || { classify_failure "Ubuntu 24.04 repair"; support_fail PROFILE ubuntu-upgrade-repair; }
    up_apt "Ubuntu 24.04 updates" upgrade || { classify_failure "Ubuntu 24.04 updates"; support_fail PROFILE ubuntu-upgrade-updates; }
    # Start only from a sound system: an upgrade on top of half-installed
    # packages is how systems break.
    up_audit=$(dpkg --audit 2>&1)
    [ -z "$up_audit" ] || { printf '%s\n' "$up_audit"; echo 'PROFILE_FAILURE: category=PACKAGE_DATABASE_RECOVERY_REQUIRED stage=check detail=some 24.04 packages are only half installed'; support_fail PROFILE ubuntu-upgrade-audit; }
    up_held=$(apt-mark showhold 2>/dev/null | tr '\n' ' ')
    [ -z "$up_held" ] || echo "PROFILE: packages on hold (they may block the upgrade): $up_held"

    stage "Reading the Ubuntu $up_version package lists"
    up_prepare_sources || up_abort "package sources" sources
    up_options="-o Dir::Etc::sourcelist=$up_state/new/sources.list -o Dir::Etc::sourceparts=$up_state/new/sources.list.d -o APT::Get::List-Cleanup=0"
    up_apt "Ubuntu $up_version package lists" update || up_abort "Ubuntu $up_version package lists" lists
    cp "$apt_log" "$apt_log.update"
    # apt-get update only warns when a list could not be fetched.
    apt-cache $up_options policy base-files 2>/dev/null | grep -q "$up_to" || up_abort "Ubuntu $up_version package lists" lists
    stage "Planning the upgrade"
    # The simulator ends with "Conf Broken" where dpkg only passes through a
    # moment with two packages at odds (sudo and sudo-common, coreutils and
    # uutils); the plan above that line is complete. Real problems say so.
    apt-get $up_options -s dist-upgrade > "$apt_log" 2>&1 || true
    if grep -E '^E: ' "$apt_log" | grep -qv '^E: Conf Broken ' || ! grep -q "^Inst base-files .*$up_to" "$apt_log"; then up_abort "upgrade plan" plan; fi
    sed -n 's/^Remv \([^ ]*\).*/\1/p' "$apt_log" > "$up_state/removed"
    for p in apt dpkg bash coreutils libc6 passwd sudo ubuntu-minimal; do
        if packages_present "$p" && grep -qx "$p" "$up_state/removed"; then
            echo "PROFILE_FAILURE: category=DEPENDENCY_CONFLICT stage=plan detail=the upgrade would remove $p"
            up_abort "" plan
        fi
    done
    echo "PROFILE: $(grep -c '^Inst ' "$apt_log") packages to install, $(grep -c . "$up_state/removed") replaced or removed: $(tr '\n' ' ' < "$up_state/removed" | cut -c 1-600)"
    stage "Downloading Ubuntu $up_version"
    up_apt "download" --download-only dist-upgrade || up_apt "download" --download-only dist-upgrade || up_abort "Ubuntu $up_version download" download
    up_options=
    echo ready > "$up_state/phase"
}

up_run() { # prepare: stop when everything is downloaded
    [ "$(id -u)" = 0 ] || support_fail PROFILE root-required
    [ "$os_id" = ubuntu ] || { echo "PROFILE_FAILURE: category=UPGRADE_NOT_AVAILABLE stage=check detail=$os_id follows its own vendor's releases"; support_fail PROFILE ubuntu-upgrade-not-ubuntu; }
    if pgrep -x Xvfb > /dev/null 2>&1 || pgrep -x x11vnc > /dev/null 2>&1; then
        echo 'PROFILE_FAILURE: category=UPGRADE_NOT_AVAILABLE stage=check detail=close the Linux desktop first'; support_fail PROFILE ubuntu-upgrade-desktop-running; fi
    export DEBIAN_FRONTEND=noninteractive DEBCONF_NONINTERACTIVE_SEEN=true NEEDRESTART_SUSPEND=1 APT_LISTCHANGES_FRONTEND=none
    mkdir -p "$up_state"
    up_phase=$(cat "$up_state/phase" 2>/dev/null)
    up_now=$(up_codename)
    if [ "$up_phase" != installing ]; then
        if [ "$up_now" = "$up_to" ]; then echo "PROFILE: ubuntu-upgrade=PASS already on $up_version"; return 0; fi
        [ "$up_now" = "$up_from" ] || { echo "PROFILE_FAILURE: category=UPGRADE_NOT_AVAILABLE stage=check detail=only 24.04 LTS can be upgraded to $up_version here (found: ${up_now:-unknown})"; support_fail PROFILE ubuntu-upgrade-release; }
        if [ "${1:-}" = prepare ]; then
            up_prepare
            echo "PROFILE: ubuntu-upgrade=READY everything is downloaded, Ubuntu 24.04 is unchanged"; return 0
        fi
        if [ "$up_phase" = ready ] && up_sources_unchanged; then up_space 0; else up_prepare; fi
        # What was there, for the check at the end and for repairs by hand.
        rm -rf "$up_state/before" "$up_state/placed"; mkdir -p "$up_state/before"
        cp -p /etc/passwd /var/lib/dpkg/status "$up_state/before/" || up_abort "package database copy" sources
        cp -p /var/lib/apt/extended_states "$up_state/before/" 2>/dev/null || true
        echo installing > "$up_state/phase"
        # If the app is closed before they are all placed, continuing does it.
        up_place_sources && : > "$up_state/placed" || { rm -f "$up_state/phase"; up_restore_sources; up_abort "package sources" sources; }
    else
        echo "PROFILE: continuing the upgrade that was interrupted"
        [ -f "$up_state/placed" ] || up_place_sources && : > "$up_state/placed" || { echo 'PROFILE_FAILURE: category=FILESYSTEM_ERROR stage=sources detail=the package sources could not be written'; support_fail PROFILE ubuntu-upgrade-sources; }
    fi

    stage "Installing Ubuntu $up_version"
    up_done=0
    for up_try in 1 2 3; do
        if up_apt "Ubuntu $up_version" dist-upgrade; then up_done=1; break; fi
        echo "PROFILE: attempt $up_try stopped; finishing what is unpacked and continuing"
        dpkg --configure -a 2>&1 | tail -n 20
        up_apt "repair" -f install || true
    done
    [ "$up_done" = 1 ] || { classify_failure "Ubuntu $up_version packages"; support_fail PROFILE ubuntu-upgrade-incomplete; }

    # GNOME and Budgie are Wayland sessions on the new release and need its
    # viewer packages; the other desktops only need what apt just upgraded.
    up_extra=
    if packages_present gnome-shell ubuntu-session; then up_extra="$(gnome_packages)"; fi
    if packages_present budgie-desktop; then up_extra="$up_extra labwc wlr-randr xwayland"; fi
    if [ -n "$up_extra" ]; then
        stage "Preparing the desktop for Wayland"
        up_apt "desktop packages" install --no-install-recommends $up_extra || { classify_failure "desktop packages"; support_fail PROFILE ubuntu-upgrade-desktop; }
        if have gcc && packages_present gnome-shell ubuntu-session; then build_window_fit; fi
    fi

    stage "Verifying Ubuntu $up_version"
    [ "$(up_codename)" = "$up_to" ] || { echo "PROFILE_FAILURE: category=UNKNOWN stage=verify detail=the system still reports $(up_codename)"; support_fail PROFILE ubuntu-upgrade-verify; }
    up_audit=$(dpkg --audit 2>&1)
    [ -z "$up_audit" ] || { printf '%s\n' "$up_audit"; echo 'PROFILE_FAILURE: category=PACKAGE_DATABASE_RECOVERY_REQUIRED stage=verify detail=dpkg --audit reports unfinished packages'; support_fail PROFILE ubuntu-upgrade-verify; }
    for tool in bash apt-get dpkg passwd; do have "$tool" && "$tool" --version > /dev/null 2>&1 || [ "$tool" = passwd ] || { echo "PROFILE_FAILURE: category=UNKNOWN stage=verify detail=$tool does not run"; support_fail PROFILE ubuntu-upgrade-verify; }; done
    # Every account and home folder of 24.04 is still there.
    if [ -f "$up_state/before/passwd" ]; then
        awk -F: 'NR==FNR {now[$1 ":" $3 ":" $6]; next} $3 == 0 || ($3 >= 1000 && $3 < 60000) {if (!(($1 ":" $3 ":" $6) in now)) {print $1; bad = 1}} END {exit bad}' /etc/passwd "$up_state/before/passwd" > "$up_state/lost" ||
            { rm -f "$up_state/before/passwd"   # say it once; continuing then finishes
              echo "PROFILE_FAILURE: category=UNKNOWN stage=verify detail=these accounts changed: $(tr '\n' ' ' < "$up_state/lost")"; support_fail PROFILE ubuntu-upgrade-verify; }
    fi
    apt-get clean 2>/dev/null || true
    echo complete > "$up_state/phase"
    echo "PROFILE: ubuntu-upgrade=PASS version=$( . /etc/os-release; echo "$VERSION_ID")"
}
