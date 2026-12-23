# lr_wait <milliseconds> <old sleep> [f:<file>] [d:<directory>] [p:<pid>] ...
# Returns 0 after the time, 10 when a file appeared, a directory received a
# *.sh request or a process ended (see session-wait.c). Where the helper cannot
# run, it is the `sleep` the caller used before, which the caller's own loop
# already handles.
lr_wait_helper= lr_wait_early=0
if ./session-wait.arm64 0 2>/dev/null; then lr_wait_helper=./session-wait.arm64; fi
lr_wait() {
    lr_wait_ms=$1 lr_wait_sleep=$2; shift 2
    if [ -z "$lr_wait_helper" ]; then sleep "$lr_wait_sleep"; return 0; fi
    lr_wait_result=0; "$lr_wait_helper" "$lr_wait_ms" "$@" || lr_wait_result=$?
    # Something the caller does not act on (a stray file, a process its parent
    # has not collected) must not turn its loop into a busy one.
    if [ "$lr_wait_result" = 0 ]; then lr_wait_early=0
    else lr_wait_early=$((lr_wait_early + 1)); [ "$lr_wait_early" -lt 4 ] || sleep "$lr_wait_sleep"; fi
    return "$lr_wait_result"
}
