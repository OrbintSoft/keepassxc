# Segfault when KeePassXC is launched as a backgrounded (non-foreground) process

## Summary

`keepassxc` reliably segfaults right after a database is unlocked, but only
when the process is started as a backgrounded/detached job (`keepassxc … &`,
including under `setsid`). The same command run in the foreground of an
interactive shell completes the unlock successfully every time.

This looks like the same underlying issue as
[keepassxreboot/keepassxc#9799](https://github.com/keepassxreboot/keepassxc/issues/9799)
("Segmentation fault upon unlocking when using --pw-stdin option"), which was
closed as "not reproducible" / "not planned" because the maintainers could not
trigger it on their own systems. The reproduction below is deterministic
(5/5 runs) and isolates the "backgrounded, not foreground" condition, which
issue #9799 does not mention — this may be the missing piece needed to
reproduce it.

## Context

This was found while building a headless integration-test container for
[sshakku](https://github.com/OrbintSoft/sshakku), an SSH agent that talks to
desktop secret stores (including KeePassXC's Secret Service / `FdoSecrets`
plugin) over D-Bus. The test container needs to run KeePassXC detached in the
background while a test suite exercises it over D-Bus — the same shape a
real desktop session's `ksecretd`/`gnome-keyring-daemon` already run in — and
KeePassXC crashed under exactly that shape.

sshakku worked around this by switching its test container's base image from
Debian trixie to Fedora 44, where the crash does not reproduce (see
[caveat](#open-question-debian-packaging-or-already-fixed-upstream) below).
sshakku itself is otherwise unaffected — it never launches KeePassXC, it only
talks to whatever instance is already running.

## Environment

- Debian trixie, package `keepassxc-full` **2.7.10+dfsg1-1**
- Reproduced with both `QT_QPA_PLATFORM=offscreen` and a real `Xvfb` display
  (`:99`, 1280x1024x24) — rules out "offscreen platform plugin is buggy"
- Reproduced as a normal (non-root) user, D-Bus session bus up
  (`dbus-daemon --session`)

## Steps to reproduce

```sh
# 1. Create a database non-interactively.
printf '%s\n%s\n' "test-password" "test-password" \
  | keepassxc-cli db-create -p /tmp/test.kdbx

# 2. Open it as a BACKGROUNDED job (this is the crashing case).
printf '%s\n' "test-password" | keepassxc /tmp/test.kdbx --pw-stdin &
sleep 2
# -> process is gone; dmesg / journalctl show a SIGSEGV for `keepassxc`

# For comparison, the same command in the FOREGROUND does not crash:
printf '%s\n' "test-password" | keepassxc /tmp/test.kdbx --pw-stdin
# -> unlocks normally, stays running until closed
```

Reproduced 5/5 times. Also reproduces with a key-file-only database (no
password/stdin involved at all), which rules out `--pw-stdin` itself as the
cause:

```sh
keepassxc-cli db-create --set-key-file /tmp/test.keyx -p /tmp/test2.kdbx \
  <<<"$(printf '%s\n%s\n' test-password test-password)"
keepassxc /tmp/test2.kdbx --keyfile /tmp/test.keyx &
sleep 2
# -> also segfaults
```

Things checked and ruled out as the cause:

- `--pw-stdin`-specific behavior (keyfile-only database also crashes)
- The offscreen QPA platform plugin (`QT_QPA_PLATFORM=offscreen` vs. a real
  `Xvfb` display: both crash)
- Tray icon / notifications (`GUI/ShowTrayIcon=false`,
  `FdoSecrets/ShowNotification=false` in `keepassxc.ini`, `--minimized`: no
  effect)

## Crash details

`strace -f` on the backgrounded process shows a `SIGSEGV`, null-pointer
dereference (`si_addr=0x20`), happening immediately after the app finishes
decrypting/touching the database file (`rename`/`unlink`/`statx` on the
`.kdbx` path) and starts a burst of Qt event-loop self-pipe writes —
consistent with a crash somewhere in post-unlock UI/tray setup rather than in
the crypto/unlock path itself. Not root-caused further than this (would need
a symboled build + `gdb`, or maintainer access to a build with debug info).

## Open question: Debian packaging, or already fixed upstream?

The same scenario (`db-create`, then a backgrounded `--pw-stdin` open) was
also tried on a throwaway Fedora 44 container running
`keepassxc-2.7.12-1.fc44.x86_64` — a newer upstream release than Debian
trixie's 2.7.10 — and it did **not** crash there.

That comparison changes two variables at once (distro packaging *and*
KeePassXC version), so it does not, by itself, prove which one matters. It
has not been tested whether:

- Debian trixie's `keepassxc-full` 2.7.10+dfsg1-1 specifically (vs. a plain
  upstream 2.7.10 build) is what crashes, or
- the bug was simply fixed somewhere between 2.7.10 and 2.7.12 upstream,
  independent of Debian's packaging.

If someone can reproduce (or fail to reproduce) this on a non-Debian build of
2.7.10, or on Debian trixie's package once it updates past 2.7.10, that would
resolve the question.

## Why this report exists

sshakku's own container-based tests worked around this by using Fedora
instead of Debian trixie, so this isn't a blocker for that project. It's
filed here because the reproduction is more deterministic than what was
available on #9799 and isolates a condition (backgrounded vs. foreground
launch) that report doesn't mention, which might help pin the crash down.
