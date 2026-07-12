#!/bin/bash
# Re-runs the backgrounded-launch reproduction from
# backgrounded-segfault-repro.sh, but against a KeePassXC binary built from
# this repository's own `develop` branch (Qt6), instead of the Debian
# trixie `keepassxc-full` package (Qt5). Requested by a maintainer on
# https://github.com/keepassxreboot/keepassxc/issues/13521 to check whether
# the crash is specific to the Debian trixie / Qt5 package.
#
# Runs two independent scenarios, each both backgrounded and foreground:
#   1. QT_QPA_PLATFORM=offscreen (headless, no real display)
#   2. a real Xvfb X11 display
#
# KEEPASSXC_BIN must point at the built `keepassxc` binary's directory
# (added to PATH), e.g. /build/src/build/src.
set -uo pipefail

ARTIFACT_DIR="${ARTIFACT_DIR:-$HOME/artifacts}"
mkdir -p "$ARTIFACT_DIR"
cd "$HOME" || exit 1

eval "$(dbus-launch --sh-syntax)"
export DBUS_SESSION_BUS_ADDRESS
export XDG_RUNTIME_DIR="$HOME/.xdg-runtime"
mkdir -p "$XDG_RUNTIME_DIR" && chmod 700 "$XDG_RUNTIME_DIR"

{
    echo "== keepassxc-cli --version =="
    keepassxc-cli --version
    echo "== uname -a =="
    uname -a
    echo "== Qt6 version =="
    pkg-config --modversion Qt6Core 2>&1
} > "$ARTIFACT_DIR/versions.txt" 2>&1

run_case() {
    local label="$1" env_prefix="$2" mode="$3" # mode: bg | fg
    local db="$HOME/${label}.kdbx"
    rm -f "$db"
    printf '%s\n%s\n' "test-password" "test-password" \
        | keepassxc-cli db-create -p "$db" > /dev/null 2>&1

    local logfile="$ARTIFACT_DIR/${label}.log"
    if [ "$mode" = "bg" ]; then
        env $env_prefix bash -c "printf '%s\n' test-password | keepassxc '$db' --pw-stdin" \
            > "$logfile" 2>&1 &
        local pid=$!
        sleep 6
        if kill -0 "$pid" 2>/dev/null; then
            echo "RESULT=no_crash" >> "$logfile"
            kill "$pid" 2>/dev/null
            wait "$pid" 2>/dev/null
        else
            wait "$pid"
            local status=$?
            echo "RESULT=$([ "$status" -eq 139 ] && echo crash || echo other_exit:$status)" >> "$logfile"
        fi
    else
        env $env_prefix timeout 6 bash -c "printf '%s\n' test-password | keepassxc '$db' --pw-stdin" \
            > "$logfile" 2>&1
        local status=$?
        echo "RESULT=$([ "$status" -eq 139 ] && echo crash || echo other_exit:$status)" >> "$logfile"
    fi
    grep RESULT= "$logfile"
}

echo "### offscreen / backgrounded ###"
run_case "offscreen-bg" "QT_QPA_PLATFORM=offscreen" bg
echo "### offscreen / foreground ###"
run_case "offscreen-fg" "QT_QPA_PLATFORM=offscreen" fg

Xvfb :99 -screen 0 1280x1024x24 &
XVFB_PID=$!
sleep 2
echo "### Xvfb / backgrounded ###"
run_case "xvfb-bg" "DISPLAY=:99" bg
echo "### Xvfb / foreground ###"
run_case "xvfb-fg" "DISPLAY=:99" fg
kill "$XVFB_PID" 2>/dev/null

##############################################################################
# Capture a full gdb backtrace + core dump for whichever offscreen case
# crashed (both do, consistently) so there's something concrete to inspect.
##############################################################################
rm -f "$HOME/gdbtest.kdbx"
printf '%s\n%s\n' "test-password" "test-password" \
    | keepassxc-cli db-create -p "$HOME/gdbtest.kdbx" > /dev/null 2>&1

cat > "$ARTIFACT_DIR/gdb_cmds.txt" <<'EOF'
set pagination off
set backtrace past-main on
run
echo \n===== SIGNAL INFO =====\n
print $_siginfo
echo \n===== BACKTRACE (crashing thread) =====\n
bt full
echo \n===== ALL THREADS BACKTRACE =====\n
thread apply all bt
echo \n===== GENERATE CORE FILE =====\n
generate-core-file keepassxc-qt6-develop.core
quit
EOF

(
    cd "$ARTIFACT_DIR" || exit 1
    printf '%s\n' "test-password" | QT_QPA_PLATFORM=offscreen \
        gdb -q -batch -x gdb_cmds.txt --args keepassxc "$HOME/gdbtest.kdbx" --pw-stdin \
        > gdb-output.txt 2>&1
)
[ -f "$ARTIFACT_DIR/keepassxc-qt6-develop.core" ] && gzip -f "$ARTIFACT_DIR/keepassxc-qt6-develop.core"

echo "=== summary ==="
grep -H RESULT= "$ARTIFACT_DIR"/*.log
echo "=== artifacts ==="
ls -la "$ARTIFACT_DIR"
