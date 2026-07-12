#!/bin/bash
# Deterministic reproduction of the "backgrounded launch" segfault described in
# BACKGROUNDED-SEGFAULT-REPORT.md / https://github.com/keepassxreboot/keepassxc/issues/9799
#
# Runs as an unprivileged user, exactly as in the original report: creates a
# database non-interactively, then launches keepassxc against it as a
# backgrounded job (`... &`). On affected builds this segfaults deterministically
# right after the database is unlocked.
#
# Produces, under $ARTIFACT_DIR:
#   versions.txt          - package/binary/kernel versions
#   plain-run.log          - stdout/stderr + exit code of the unassisted crash
#   strace.log              - strace -f of the unassisted crash
#   gdb-output.txt          - full gdb session: signal info, per-thread
#                             backtraces, registers, disassembly, shared libs
#   keepassxc.core.gz        - full ELF core dump captured via
#                             `gdb generate-core-file` (gzip-compressed).
#                             KeePassXC disables the kernel's own core dumps in
#                             release builds (Bootstrap::disableCoreDumps(),
#                             src/core/Bootstrap.cpp) via setrlimit(RLIMIT_CORE,0)
#                             and prctl(PR_SET_DUMPABLE,0), so this is captured
#                             by attaching gdb to the process from launch instead
#                             of relying on the kernel's automatic dump.
#   crash-summary.json      - structured "minidump-equivalent" summary (signal,
#                             faulting frame, versions, thread count). KeePassXC
#                             has no Breakpad/Crashpad integration on Linux and
#                             Debian ships no minidump converter, so this JSON
#                             plus keepassxc.core.gz + gdb-output.txt together
#                             are the closest practical equivalent to a
#                             Windows-style minidump+fulldump pair.
set -uo pipefail

ARTIFACT_DIR="${ARTIFACT_DIR:-$HOME/artifacts}"
mkdir -p "$ARTIFACT_DIR"
cd "$HOME" || exit 1

eval "$(dbus-launch --sh-syntax)"
export DBUS_SESSION_BUS_ADDRESS
export QT_QPA_PLATFORM=offscreen
export XDG_RUNTIME_DIR="$HOME/.xdg-runtime"
mkdir -p "$XDG_RUNTIME_DIR" && chmod 700 "$XDG_RUNTIME_DIR"

{
    echo "== dpkg =="
    dpkg -l keepassxc-full 2>&1 | tail -n +6
    echo "== keepassxc-cli --version =="
    keepassxc-cli --version
    echo "== uname -a =="
    uname -a
    echo "== ldd keepassxc (Qt5 libs) =="
    ldd "$(command -v keepassxc)" | grep -i qt5
} > "$ARTIFACT_DIR/versions.txt" 2>&1

printf '%s\n%s\n' "test-password" "test-password" \
    | keepassxc-cli db-create -p "$HOME/test.kdbx" > /dev/null

##############################################################################
# Pass 1: unassisted crash, exactly as in the original report, under strace.
##############################################################################
{
    printf '%s\n' "test-password" \
        | strace -f -o "$ARTIFACT_DIR/strace.log" keepassxc "$HOME/test.kdbx" --pw-stdin &
    KPX_PID=$!
    sleep 4
    if kill -0 "$KPX_PID" 2>/dev/null; then
        echo "PLAIN RUN: process $KPX_PID still alive after 4s (no crash) - killing"
        kill "$KPX_PID"
        wait "$KPX_PID" 2>/dev/null
        echo "PLAIN_RUN_CRASHED=0"
    else
        wait "$KPX_PID"
        status=$?
        echo "PLAIN RUN: exited with status $status"
        echo "PLAIN_RUN_CRASHED=$([ "$status" -eq 139 ] && echo 1 || echo 0)"
        echo "PLAIN_RUN_STATUS=$status"
    fi
} > "$ARTIFACT_DIR/plain-run.log" 2>&1

##############################################################################
# Pass 2: same reproduction, launched under gdb from the start so we can pull
# a full backtrace + core dump despite KeePassXC's disableCoreDumps().
##############################################################################
cat > "$ARTIFACT_DIR/gdb_cmds.txt" <<'EOF'
set pagination off
set backtrace past-main on
set debuginfod enabled on
run
echo \n===== SIGNAL INFO =====\n
print $_siginfo
echo \n===== BACKTRACE (crashing thread) =====\n
bt full
echo \n===== ALL THREADS BACKTRACE =====\n
thread apply all bt
echo \n===== REGISTERS =====\n
info registers
echo \n===== DISASSEMBLE AT PC =====\n
x/20i $pc-40
echo \n===== SHARED LIBS =====\n
info sharedlibrary
echo \n===== GENERATE CORE FILE =====\n
generate-core-file keepassxc.core
quit
EOF

# Fresh DB: the first one is already unlocked/touched by pass 1.
printf '%s\n%s\n' "test-password" "test-password" \
    | keepassxc-cli db-create -p "$HOME/test2.kdbx" > /dev/null

(
    cd "$ARTIFACT_DIR" || exit 1
    printf '%s\n' "test-password" | DEBUGINFOD_URLS="https://debuginfod.debian.net" \
        gdb -q -batch -x gdb_cmds.txt --args keepassxc "$HOME/test2.kdbx" --pw-stdin \
        > gdb-output.txt 2>&1
)

CRASHED=0
if grep -q "received signal SIGSEGV" "$ARTIFACT_DIR/gdb-output.txt"; then
    CRASHED=1
fi

if [ -f "$ARTIFACT_DIR/keepassxc.core" ]; then
    gzip -f "$ARTIFACT_DIR/keepassxc.core"
fi

FAULT_LINE=$(awk '/received signal SIGSEGV/{f=1; next} f && /^0x00007|^#0/{print; exit}' "$ARTIFACT_DIR/gdb-output.txt")
SIGINFO_LINE=$(grep -m1 '\$1 = {si_signo' "$ARTIFACT_DIR/gdb-output.txt")

python3 - "$ARTIFACT_DIR/crash-summary.json" "$CRASHED" "$FAULT_LINE" "$SIGINFO_LINE" <<'PYEOF'
import json, sys, subprocess, datetime

out_path, crashed, fault_line, siginfo_line = sys.argv[1:5]

version = subprocess.run(["keepassxc-cli", "--version"], capture_output=True, text=True).stdout.strip()
kernel = subprocess.run(["uname", "-a"], capture_output=True, text=True).stdout.strip()

summary = {
    "generated_at_utc": datetime.datetime.utcnow().isoformat() + "Z",
    "reproduced": bool(int(crashed)),
    "keepassxc_version": version,
    "kernel": kernel,
    "distro": "Debian trixie",
    "package": "keepassxc-full",
    "signal": "SIGSEGV",
    "faulting_frame": fault_line.strip(),
    "siginfo_raw": siginfo_line.strip(),
    "note": (
        "This JSON plus keepassxc.core.gz (full ELF core, gdb-generated) and "
        "gdb-output.txt (per-thread backtraces/registers/disasm) together stand "
        "in for a Windows-style minidump+fulldump pair: KeePassXC has no "
        "Breakpad/Crashpad crash reporter on Linux, and calls "
        "Bootstrap::disableCoreDumps() in release builds, so the kernel never "
        "writes a core file on its own for this crash."
    ),
}

with open(out_path, "w") as f:
    json.dump(summary, f, indent=2)
print(json.dumps(summary, indent=2))
PYEOF

echo "=== artifacts ==="
ls -la "$ARTIFACT_DIR"

if [ "$CRASHED" -ne 1 ]; then
    echo "::error::Crash did NOT reproduce in this run - see plain-run.log / gdb-output.txt. This may mean the bug is fixed in this environment." >&2
    exit 1
fi

echo "Crash reproduced successfully."
