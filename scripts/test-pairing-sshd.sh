#!/bin/sh
# kelpie-pair's integration tests against a throwaway sshd (macOS).
#
#   scripts/test-pairing-sshd.sh
#
# Starts /usr/sbin/sshd unprivileged, as you, on a free high port on 127.0.0.1, with its own
# generated host key and a temporary home: AuthorizedKeysFile is that home's file, StrictModes is
# on, ~/.ssh/rc is never run (PermitUserRC no), and the sessions get KELPIE_PAIR_HOME (with
# KELPIE_PAIR_TEST=1, which it needs to count) and HOME pointing at it, a PATH with a stub `hc`, and
# a stub login shell. Then it runs the PairingSSHDTests suite, then PairingEndToEndTests (the built
# kelpie-pair --json against HerdrKit's PairingClient), with HERDR_PAIR_SSH_DIR/_PORT set.
# The real ~/.ssh, the system sshd and port 22 are never used. sshd is killed and the temporary
# directory removed on exit, whatever happens.
#
# The temporary home lives under ~/Library/Caches, not /tmp: sshd's StrictModes refuses a key
# file below a world-writable directory such as /tmp, and a Unix socket path (the pairing socket
# is under that home) is limited to 103 bytes, which rules out $TMPDIR's long path.
set -eu

root=$(cd "$(dirname "$0")/.." && pwd)
mkdir -p "$HOME/Library/Caches"
work=$(mktemp -d "$HOME/Library/Caches/kp.XXXXXX")
sshd_pid=""
test_pid=""
watchdog_pid=""

cleanup() {
  # Interrupted mid-suite: the suite's and the watchdog's process groups go too.
  [ -z "$test_pid" ] || kill -KILL -"$test_pid" 2>/dev/null || :
  [ -z "$watchdog_pid" ] || kill -KILL -"$watchdog_pid" 2>/dev/null || :
  if [ -n "$sshd_pid" ]; then
    kill "$sshd_pid" 2>/dev/null || :
    wait "$sshd_pid" 2>/dev/null || :
  fi
  rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

chmod 700 "$work"
home="$work/home"
bin="$work/bin"
mkdir -m 700 "$home" "$home/.ssh" "$bin"
: > "$home/.ssh/authorized_keys"
chmod 600 "$home/.ssh/authorized_keys"

# A stub hc: the enrolled key's forced command reaches it.
cat > "$bin/hc" <<'EOF'
#!/bin/sh
echo "KELPIE-STUB-HC $*"
EOF
# A stub login shell for `$SHELL -lc '...'`: the system profile would replace PATH (and could find
# a real hc), so this one sets its own and runs the command.
cat > "$bin/login-shell" <<EOF
#!/bin/sh
PATH=$bin:/usr/bin:/bin
export PATH
[ "\$1" = -lc ] || exit 9
eval "\$2"
EOF
chmod 755 "$bin/hc" "$bin/login-shell"

ssh-keygen -q -t ed25519 -N '' -C kelpie-pair-test -f "$work/host_key"

echo "Building kelpie-pair..."
swift build --package-path "$root" --product kelpie-pair >/dev/null
helper=$(cd "$(swift build --package-path "$root" --show-bin-path)" && pwd -P)/kelpie-pair
[ -x "$helper" ] || { echo "no kelpie-pair at $helper" >&2; exit 1; }

user=$(id -un)
port=$(( 40000 + $$ % 20000 ))
started=""
for _ in 1 2 3 4 5 6 7 8 9 10; do
  cat > "$work/sshd_config" <<EOF
Port $port
ListenAddress 127.0.0.1
HostKey $work/host_key
PidFile $work/sshd.pid
AuthorizedKeysFile $home/.ssh/authorized_keys
StrictModes yes
UsePAM no
PasswordAuthentication no
KbdInteractiveAuthentication no
PubkeyAuthentication yes
PermitRootLogin no
PermitUserRC no
AllowUsers $user
SetEnv KELPIE_PAIR_TEST=1 KELPIE_PAIR_HOME=$home HOME=$home SHELL=$bin/login-shell PATH=$bin:/usr/bin:/bin
# Every test connects from 127.0.0.1, and many on purpose fail to authenticate (refused seeds,
# revoked keys: 5 s of penalty each) or never try (a wrong host key): within seconds that passes
# OpenSSH 9.8+'s 15 s threshold, and sshd drops 127.0.0.1 for a while. A real run doesn't get
# near it: 25 kelpie-pair runs back to back against a default sshd accrued one 1 s penalty.
PerSourcePenalties no
LogLevel VERBOSE
EOF
  : > "$work/sshd.log"
  /usr/sbin/sshd -D -f "$work/sshd_config" -E "$work/sshd.log" &
  sshd_pid=$!
  for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
    if grep -q 'Server listening' "$work/sshd.log" 2>/dev/null; then started=1; break; fi
    kill -0 "$sshd_pid" 2>/dev/null || break
    sleep 0.1
  done
  [ -n "$started" ] && break
  kill "$sshd_pid" 2>/dev/null || :
  wait "$sshd_pid" 2>/dev/null || :
  sshd_pid=""
  port=$(( port + 1 ))
done
if [ -z "$started" ]; then
  echo "sshd didn't start:" >&2
  tail -n 20 "$work/sshd.log" >&2
  exit 1
fi
echo "sshd (pid $sshd_pid) on 127.0.0.1:$port"

# One suite at a time: both edit the same authorized_keys, and swift-testing runs suites in
# parallel. PairingEndToEndTests runs the built kelpie-pair itself (--json), which needs the stub
# login shell (HERDR_PAIR_SSH_BIN) for its pre-flight's hc check.
#
# The whole run (both suites) has KELPIE_PAIR_TEST_TIMEOUT seconds (default 900). A suite still
# running then is killed (its whole process group: swift test, the test runner, any kelpie-pair)
# and the script fails with 124 and says so: a hung suite is never a pass.
status=0
timed_out=""
deadline=$(( $(date +%s) + ${KELPIE_PAIR_TEST_TIMEOUT:-900} ))
for suite in PairingSSHDTests PairingEndToEndTests; do
  echo "--- $suite ---"
  remaining=$(( deadline - $(date +%s) ))
  if [ "$remaining" -le 0 ]; then
    timed_out="$suite (not started)"
    break
  fi
  # Job control: each background job gets its own process group, so the watchdog can kill
  # everything the suite started.
  set -m
  HERDR_PAIR_SSH_DIR="$home" HERDR_PAIR_SSH_PORT="$port" HERDR_PAIR_SSH_HOSTKEY="$work/host_key.pub" \
    HERDR_PAIR_SSH_BIN="$bin" KELPIE_PAIR_BIN="$helper" \
    swift test --package-path "$root" --filter "$suite" &
  test_pid=$!
  ( sleep "$remaining"
    : > "$work/timed-out"
    kill -TERM -"$test_pid" 2>/dev/null
    sleep 5
    kill -KILL -"$test_pid" 2>/dev/null ) &
  watchdog_pid=$!
  set +m
  rc=0
  wait "$test_pid" || rc=$?
  kill -TERM -"$watchdog_pid" 2>/dev/null || :
  wait "$watchdog_pid" 2>/dev/null || :
  watchdog_pid=""
  if [ -e "$work/timed-out" ]; then
    # swift test went on SIGTERM; the test runner and any kelpie-pair it started may not have.
    kill -KILL -"$test_pid" 2>/dev/null || :
    test_pid=""
    timed_out="$suite"
    break
  fi
  test_pid=""
  [ "$rc" -eq 0 ] || status=$rc
done

if [ -n "$timed_out" ]; then
  echo "" >&2
  echo "TIMED OUT: the run passed ${KELPIE_PAIR_TEST_TIMEOUT:-900} s in $timed_out; it was killed. This is a failure, not a pass." >&2
  status=124
fi
if [ "$status" -ne 0 ]; then
  echo "--- sshd log (last 40 lines) ---" >&2
  tail -n 40 "$work/sshd.log" >&2
fi
exit "$status"
