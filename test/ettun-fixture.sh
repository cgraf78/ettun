#!/usr/bin/env bash
# ettun-fixture.sh - shared setup for ET tunnel behavior shards.

# shellcheck disable=SC1091,SC2016,SC2034
set -o pipefail
export NO_COLOR=1
# The generated bootstrap refuses to run inside a multiplexer. Suites started
# from a pane must still exercise it, and cases that need a marker set it.
unset TMUX TMUX_PANE HERDR_ENV
# Cases choose ettun's nap mode and socket-table snapshot explicitly (see
# _nap_mode below and the snapshot cases in ettun-default-test).
unset ETTUN_INTERNAL_NAP ETTUN_INTERNAL_PORT_SNAPSHOT
unset ETTUN_INTERNAL_RESTART_DELAY

# A non-interactive shell starts an asynchronous simple command (`suite &`)
# with SIGINT and SIGQUIT ignored, and a Bash started that way can neither
# trap nor reset them. Every ettun launched beneath would then ignore the
# Ctrl-C the terminal cases send, and wait out their deadlines. Re-execute
# the suite once with default dispositions, which only Python can restore;
# Python also detects them, since `trap -p` reporting varies across Bashes.
# Python itself ignores SIGPIPE and SIGXFSZ, so reset those before exec too,
# and unblock all four in case the caller blocked them. A one-shot marker
# bounds the re-exec even if a host defeats the checks below.
# A caller that ignores SIGPIPE (systemd does by default) also changes how
# pipelines behave; Python cannot see that, since it ignores SIGPIPE itself,
# but a writer into a closed pipe shows it.
signals_need_reset=0
if command -v yes >/dev/null 2>&1; then
  yes 2>/dev/null | head -n 1 >/dev/null
  ((PIPESTATUS[0] == 141)) || signals_need_reset=1
fi
if [[ -z "${ETTUN_TEST_SIGNALS_RESET:-}" ]] && {
  ((signals_need_reset == 1)) || python3 -I -c '
import signal, sys
ignored = (signal.getsignal(signal.SIGINT), signal.getsignal(signal.SIGQUIT))
sys.exit(0 if signal.SIG_IGN in ignored else 1)
'
}; then
  export ETTUN_TEST_SIGNALS_RESET=1
  exec python3 -I -c '
import os, signal, sys
names = ("SIGINT", "SIGQUIT", "SIGPIPE", "SIGXFSZ")
for name in names:
    signal.signal(getattr(signal, name), signal.SIG_DFL)
signal.pthread_sigmask(signal.SIG_UNBLOCK, {getattr(signal, name) for name in names})
os.execv(sys.argv[1], sys.argv[1:])
' "$BASH" "$0" "$@"
fi
unset ETTUN_TEST_SIGNALS_RESET signals_need_reset
# ettun hands a terminal on its standard input to the transport. Cases that
# need a terminal open their own pseudo-terminal, so never let the caller's
# terminal reach the rest.
exec </dev/null

# Every time bound in the suites derives from two exported values, which a
# static check in ettun-collision-test enforces:
# - ETTUN_TEST_WAIT_SECONDS (WAIT_DEADLINE_SECONDS here) bounds each "wait
#   until X happens" poll. A generous bound costs time only when a case
#   fails; a tight one turns CPU contention on a shared runner into false
#   failures, since each 0.1s sleep and every probe can take far longer than
#   nominal.
# - ETTUN_TEST_TIME_SCALE multiplies the deliberately short bounds, such as
#   a per-attempt connect timeout. Slow hosts and CI can raise it (a
#   positive integer, default 1); the shared wait scales with it.
ETTUN_TEST_TIME_SCALE=${ETTUN_TEST_TIME_SCALE:-1}
if [[ ! $ETTUN_TEST_TIME_SCALE =~ ^[1-9][0-9]*$ ]]; then
  printf 'ettun tests: ETTUN_TEST_TIME_SCALE must be a positive integer\n' >&2
  exit 2
fi
WAIT_DEADLINE_SECONDS=$((20 * ETTUN_TEST_TIME_SCALE))
export ETTUN_TEST_TIME_SCALE ETTUN_TEST_WAIT_SECONDS=$WAIT_DEADLINE_SECONDS

ETTUN_TEST_ROOT=$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck source=lib/test.sh
. "$ETTUN_TEST_ROOT/test/lib/test.sh"

SCRIPT="$ETTUN_TEST_ROOT/bin/ettun"
tmp=$(_tmpdir) || exit 1
# Some generated remote-shell fixtures honor TMPDIR just like a real remote
# host.  Pin it beneath this suite directory so the harness's guarded EXIT trap
# owns every test artifact, including artifacts left by an interrupted test.
TMPDIR="$tmp"
export TMPDIR
bin="$tmp/bin"
test_home="$tmp/home"
log="$tmp/commands.log"
test_python=$(python3 -c 'import sys; print(sys.executable)')
port_probe_error="$tmp/port-probe.error"
real_bash=$(command -v bash)
# Fixture PATHs intentionally exclude user-installed commands so missing-tool
# cases stay honest. Preserve the historical lookup order on FHS hosts, while
# adding Bash's actual directory when a platform such as Termux keeps all of
# its core tools below an app prefix and has no /usr/bin or /bin directory.
real_bash_dir=${real_bash%/*}
test_system_path=/usr/bin:/bin
test_extended_system_path=/usr/local/bin:/usr/bin:/bin
case ":$test_system_path:" in
  *":$real_bash_dir:"*) ;;
  *) test_system_path="$real_bash_dir:$test_system_path" ;;
esac
case ":$test_extended_system_path:" in
  *":$real_bash_dir:"*) ;;
  *) test_extended_system_path="$real_bash_dir:$test_extended_system_path" ;;
esac
real_ps=$(command -v ps)
printf -v real_ps_q '%q' "$real_ps"
real_mkdir=$(command -v mkdir)
printf -v real_mkdir_q '%q' "$real_mkdir"
real_mv=$(command -v mv)
printf -v real_mv_q '%q' "$real_mv"
real_sleep=$(command -v sleep)
printf -v real_sleep_q '%q' "$real_sleep"
printf -v test_python_q '%q' "$test_python"
# Stubs publish pid, state, and result files that harnesses read while the stub
# is still running. A plain redirection creates the file empty before it is
# written, so a reader that polls for existence could see it torn. Stubs embed
# this function to write a same-directory temporary file and rename it into
# place, using the real mv because some suites shadow mv in $bin. Each content
# argument becomes one line. Call it from the stub's own shell, not from a
# background subshell, because $$ names the temporary file.
# ETTUN_TEST_PUBLISH_DELAY pauses between creating the temporary file and
# writing it, so an in-place regression inside this function fails visibly.
publish_file_function=$(
  cat <<EOF
publish_file() {
  local publish_target="\${1:-}" publish_tmp
  # Like the redirection this replaces, an unset path fails just this write.
  if [[ -z "\$publish_target" ]]; then
    printf 'publish_file: missing path\\n' >&2
    return 1
  fi
  shift
  publish_tmp="\$publish_target.tmp.\$\$"
  {
    [[ -z "\${ETTUN_TEST_PUBLISH_DELAY:-}" ]] || $real_sleep_q "\$ETTUN_TEST_PUBLISH_DELAY"
    printf '%s\\n' "\$@"
  } >"\$publish_tmp" && $real_mv_q -f "\$publish_tmp" "\$publish_target"
}
EOF
)
mkdir -p "$bin" "$test_home"
# ettun prefers local control ports of the parity Linux connect() avoids: the
# opposite of ip_local_port_range's start, or odd where that is unknown.
preferred_parity=1
if [[ -r /proc/sys/net/ipv4/ip_local_port_range ]] &&
  read -r range_low _ </proc/sys/net/ipv4/ip_local_port_range &&
  [[ $range_low =~ ^[0-9]+$ ]]; then
  preferred_parity=$(((10#$range_low + 1) % 2))
fi
# In a slot of the preferred parity that parity is in the even palettes. The
# first remote tuple takes the first four odd ports, so the first local control
# candidate is palette eight when it is odd too, and palette zero otherwise.
first_local_palette=$((8 * preferred_parity))

_write_stub() {
  local path="$1"
  shift
  {
    printf '#!/usr/bin/env bash\n'
    printf '%s\n' "$@"
  } >"$path"
  chmod +x "$path"
}

# The lsof stub answers the three argv shapes ettun uses, chosen from the
# exact argv so a changed call exits 99 instead of quietly finding nothing.
# The message goes to ETTUN_TEST_PORT_PROBE_ERROR, which _run_ettun sets and
# turns into a failure. Outside _run_ettun it goes to stderr, which ettun
# discards along with lsof's status, so there a violation is silent; cases
# that depend on the stub's modes run through _run_ettun.
# - "-nP -iTCP:PORT -Fn" (port mode) reports the knob owners on PORT.
#   Generated control ports (49152+) overlap the kernel's ephemeral range,
#   where any client connection on the host can already own the port a
#   fixture will later bind. For such a port that no knob owns, this mode
#   performs the same bind the fixtures will, so ettun skips any candidate
#   that bind would reject. Bake in the suite interpreter: most scenarios
#   that launch ettun directly rather than through _run_ettun do not pass
#   ETTUN_TEST_PYTHON, and an empty interpreter name used to report every
#   candidate as free.
# - "-nP -iTCP:PORT -sTCP:LISTEN -Fn" (listen mode) reports a listener on
#   the port in ETTUN_TEST_LSOF_LISTENER_FILE.
# - "-nP -iTCP -Fn" (full mode, ettun's snapshot on hosts without ss) lists
#   the same knob owners as one table in real lsof's -Fn layout (p, f, and n
#   lines, after unrelated sockets), plus each endpoint in the
#   space-separated ETTUN_TEST_LSOF_TABLE. It cannot bind-probe candidates,
#   so cases in this mode put the real perl first on PATH. "Every queried
#   port is owned" (ETTUN_TEST_LSOF_EXIT=0) has no full-table meaning, so it
#   needs ETTUN_TEST_LSOF_TABLE there.
# With ETTUN_TEST_LSOF_MODE_LOG set, each call appends its mode and port, or
# for full mode the knob endpoints it listed, so a case can prove which path
# ettun took and what the table held.
_write_stub "$bin/lsof" \
  'lsof_fail() {' \
  '  if [[ -n "${ETTUN_TEST_PORT_PROBE_ERROR:-}" ]]; then' \
  '    printf "lsof stub: %s\n" "$1" >>"$ETTUN_TEST_PORT_PROBE_ERROR"' \
  '  else' \
  '    printf "lsof stub: %s\n" "$1" >&2' \
  '  fi' \
  '  exit 99' \
  '}' \
  'lsof_mode= query_port=' \
  'if (($# == 3)) && [[ $1 == -nP && $2 == -iTCP && $3 == -Fn ]]; then' \
  '  lsof_mode=full' \
  'elif (($# == 3)) && [[ $1 == -nP && $2 =~ ^-iTCP:[0-9]+$ && $3 == -Fn ]]; then' \
  '  lsof_mode=port query_port=${2#-iTCP:}' \
  'elif (($# == 4)) && [[ $1 == -nP && $2 =~ ^-iTCP:[0-9]+$ &&' \
  '  $3 == -sTCP:LISTEN && $4 == -Fn ]]; then' \
  '  lsof_mode=listen query_port=${2#-iTCP:}' \
  'else' \
  '  lsof_fail "unexpected argv: $*"' \
  'fi' \
  'if [[ -n "${ETTUN_TEST_LSOF_MODE_LOG:-}" && $lsof_mode != full ]]; then' \
  '  printf "%s %s\n" "$lsof_mode" "$query_port" >>"$ETTUN_TEST_LSOF_MODE_LOG"' \
  'fi' \
  'if [[ $lsof_mode == listen ]]; then' \
  '  listener_port=' \
  '  [[ -z "${ETTUN_TEST_LSOF_LISTENER_FILE:-}" || ! -r "$ETTUN_TEST_LSOF_LISTENER_FILE" ]] ||' \
  '    read -r listener_port <"$ETTUN_TEST_LSOF_LISTENER_FILE"' \
  '  if [[ -n "$listener_port" && "$query_port" == "$listener_port" ]]; then' \
  '    printf "p12345\\nn127.0.0.1:%s\\n" "$listener_port"' \
  '    exit 0' \
  '  fi' \
  '  exit 1' \
  'fi' \
  'owner_port=' \
  'if [[ -n "${ETTUN_TEST_LSOF_OWNER_FILE:-}" && -r "$ETTUN_TEST_LSOF_OWNER_FILE" ]]; then' \
  '  read -r owner_port <"$ETTUN_TEST_LSOF_OWNER_FILE"' \
  'fi' \
  'if [[ $lsof_mode == full ]]; then' \
  '  entries=()' \
  '  [[ -z "$owner_port" ]] || entries+=("127.0.0.1:$owner_port->127.0.0.1:443")' \
  '  [[ -z "${ETTUN_TEST_LSOF_ESTABLISHED_PORT:-}" ]] ||' \
  '    entries+=("127.0.0.1:$ETTUN_TEST_LSOF_ESTABLISHED_PORT->127.0.0.1:443")' \
  '  [[ -z "${ETTUN_TEST_LSOF_REMOTE_PORT:-}" ]] ||' \
  '    entries+=("127.0.0.1:54321->127.0.0.1:$ETTUN_TEST_LSOF_REMOTE_PORT")' \
  '  table_entries=()' \
  '  read -r -a table_entries <<<"${ETTUN_TEST_LSOF_TABLE:-}"' \
  '  if [[ "${ETTUN_TEST_LSOF_EXIT:-}" == 0 ]] && ((${#table_entries[@]} == 0)); then' \
  '    lsof_fail "ETTUN_TEST_LSOF_EXIT=0 needs ETTUN_TEST_LSOF_TABLE in full mode"' \
  '  fi' \
  '  entries+=(${table_entries[@]+"${table_entries[@]}"})' \
  '  # Unrelated sockets first, so the parser must skip p and f lines.' \
  '  printf "p1\\nf4\\nn127.0.0.1:2->127.0.0.1:4\\nf5\\nn*:3\\np12345\\n"' \
  '  descriptor=6' \
  '  for entry in ${entries[@]+"${entries[@]}"}; do' \
  '    printf "f%s\\nn%s\\n" "$descriptor" "$entry"' \
  '    descriptor=$((descriptor + 1))' \
  '  done' \
  '  if [[ -n "${ETTUN_TEST_LSOF_MODE_LOG:-}" ]]; then' \
  '    printf "full %s\\n" "${entries[*]+"${entries[*]}"}" >>"$ETTUN_TEST_LSOF_MODE_LOG"' \
  '  fi' \
  '  exit "${ETTUN_TEST_LSOF_EXIT:-0}"' \
  'fi' \
  'if [[ -n "$owner_port" && "$query_port" == "$owner_port" ]]; then' \
  '  printf "p12345\\nn127.0.0.1:%s->127.0.0.1:443\\n" "$owner_port"' \
  '  exit 0' \
  'fi' \
  'if [[ -n "${ETTUN_TEST_LSOF_ESTABLISHED_PORT:-}" &&' \
  '  "$query_port" == "$ETTUN_TEST_LSOF_ESTABLISHED_PORT" ]]; then' \
  '  printf "p12345\\nn127.0.0.1:%s->127.0.0.1:443\\n" "$query_port"' \
  '  exit 0' \
  'fi' \
  'if [[ -n "${ETTUN_TEST_LSOF_REMOTE_PORT:-}" &&' \
  '  "$query_port" == "$ETTUN_TEST_LSOF_REMOTE_PORT" ]]; then' \
  '  printf "p12345\\nn127.0.0.1:54321->127.0.0.1:%s\\n" "$query_port"' \
  '  exit 0' \
  'fi' \
  'if [[ -n "${ETTUN_TEST_LSOF_EXIT:-}" ]]; then' \
  '  [[ "$ETTUN_TEST_LSOF_EXIT" != 0 ]] || printf "p12345\\nn*:%s\\n" "$query_port"' \
  '  exit "$ETTUN_TEST_LSOF_EXIT"' \
  'fi' \
  "test_python=$test_python_q" \
  'probe_port=$query_port' \
  'if ((probe_port >= 49152)); then' \
  '  "${ETTUN_TEST_PYTHON:-$test_python}" - "$probe_port" <<PY' \
  'import errno' \
  'import os' \
  'import socket' \
  'import sys' \
  'probe = None' \
  'try:' \
  '    probe = socket.socket()' \
  '    probe.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)' \
  '    probe.bind(("127.0.0.1", int(sys.argv[1])))' \
  'except OSError as error:' \
  '    if error.errno == errno.EADDRINUSE:' \
  '        print(f"p1\\nn127.0.0.1:{sys.argv[1]}")' \
  '        sys.exit(0)' \
  '    message = f"port {sys.argv[1]}: {error}\\n"' \
  '    error_log = os.environ.get("ETTUN_TEST_PORT_PROBE_ERROR")' \
  '    if error_log:' \
  '        with open(error_log, "a", encoding="utf-8") as output:' \
  '            output.write(message)' \
  '    else:' \
  '        sys.stderr.write(message)' \
  '    sys.exit(2)' \
  'finally:' \
  '    if probe is not None:' \
  '        probe.close()' \
  'sys.exit(1)' \
  'PY' \
  '  exit $?' \
  'fi' \
  'exit 1'
# ettun prefers a real perl bind probe, then ss, then lsof. The probe sees the
# host's real sockets, so the stub reports it inconclusive and fixed fixture
# ports stay host-independent on the socket-table fallback. Bind-probe tests
# put the real perl first through perl_bin.
_write_stub "$bin/perl" 'exit 2'
perl_bin="$tmp/perl-bin"
mkdir -p "$perl_bin"
real_perl=$(command -v perl 2>/dev/null || true)
[[ -z "$real_perl" ]] || ln -s "$real_perl" "$perl_bin/perl"
# A failing ss keeps the lsof-driven fixtures above on that path wherever a
# real ss would otherwise be visible (Ubuntu installs it in /usr/bin).
_write_stub "$bin/ss" 'exit 1'
ss_bin="$tmp/ss-bin"
mkdir -p "$ss_bin"
ln -s "$real_bash" "$ss_bin/bash"
_write_stub "$ss_bin/ss" \
  'if [[ " $* " == *" -atn "* && " $* " == *" sport = :$ETTUN_TEST_SS_LISTENER_PORT "* ]]; then' \
  '  printf "LISTEN 0 128 127.0.0.1:%s 0.0.0.0:*\\n" "$ETTUN_TEST_SS_LISTENER_PORT"' \
  'fi' \
  'if [[ " $* " != *" exclude time-wait "* && " $* " == *" sport = :$ETTUN_TEST_SS_TIME_WAIT_PORT "* ]]; then' \
  '  printf "TIME-WAIT 0 0 127.0.0.1:%s 127.0.0.1:40000\\n" "$ETTUN_TEST_SS_TIME_WAIT_PORT"' \
  'fi'
# A loopback probe stub for ss's empty-answer path.
nc_bin="$tmp/nc-bin"
mkdir -p "$nc_bin"
_write_stub "$nc_bin/nc" 'exit "${ETTUN_TEST_NC_EXIT:-1}"'
_write_stub "$bin/et" \
  '[[ -z "${ETTUN_TEST_RECORD_LOG:-}" ]] || printf "PHASE transport\n" >>"$ETTUN_TEST_RECORD_LOG"' \
  'printf "et\n" >>"$ETTUN_TEST_LOG"' \
  'previous= tunnel_spec= typed=' \
  'for arg in "$@"; do' \
  '  printf "<%s>\n" "$arg" >>"$ETTUN_TEST_LOG"' \
  '  if [[ "$previous" == --command ]]; then printf "%s\n" "$arg" >"$ETTUN_TEST_REMOTE_COMMAND"; typed=$arg; fi' \
  '  if [[ "$previous" == --tunnel ]]; then tunnel_spec=$arg; fi' \
  '  previous="$arg"' \
  'done' \
  'printf "%s\n" "--" >>"$ETTUN_TEST_LOG"' \
  'count=0' \
  '[[ -r "$ETTUN_TEST_COUNT" ]] && read -r count <"$ETTUN_TEST_COUNT"' \
  'count=$((count + 1))' \
  'printf "%s\n" "$count" >"$ETTUN_TEST_COUNT"' \
  '# Like ET 7.1, forward the remote pty on stdout: the echoed typed command,' \
  '# CRLF line endings, and the remote status.' \
  'if [[ ${ETTUN_TEST_PTY_OUTPUT:-0} == 1 ]]; then' \
  '  printf "%s; exit\r\n" "$typed"' \
  '  if ((count <= ${ETTUN_TEST_COLLISIONS:-0})); then' \
  '    printf "\033[?2004l\r%s\r\n" "$ETTUN_RETRY_MARKER"' \
  '    exit 75' \
  '  fi' \
  'elif ((count <= ${ETTUN_TEST_COLLISIONS:-0})); then' \
  '  printf "%s\n" "$ETTUN_RETRY_MARKER" >&2' \
  'fi' \
  'if [[ -n "${ETTUN_TEST_FATAL_STATUS:-}" ]]; then' \
  '  token=${ETTUN_RETRY_MARKER#ETTUN_COLLISION:}' \
  '  token=${token%%:*}' \
  '  printf "ETTUN_FATAL:%s:%s:test-failure\n" "$token" "$ETTUN_TEST_FATAL_STATUS" >&2' \
  'fi' \
  'if [[ "${ETTUN_TEST_ECHO_ARGS:-0}" == 1 ]]; then printf "%s\n" "$@"; fi' \
  'if [[ -n "${ETTUN_TEST_BOOTSTRAP_PAYLOAD:-}" && "${ETTUN_TEST_EXIT:-0}" == 0 && "${ETTUN_TEST_COLLISIONS:-0}" == 0 && -z "${ETTUN_TEST_FATAL_STATUS:-}" ]]; then' \
  '  bootstrap_mapping=${tunnel_spec##*,}' \
  '  bootstrap_port=${bootstrap_mapping%%:*}' \
  '  "$ETTUN_TEST_PYTHON" - "$bootstrap_port" "$ETTUN_TEST_BOOTSTRAP_PAYLOAD" "$ETTUN_RETRY_MARKER" <<PY' \
  'import os' \
  'import socket' \
  'import sys' \
  'port, output, retry_marker = sys.argv[1:]' \
  'token = retry_marker.split(":")[1]' \
  '# Like ET, fall back to ::1 if a socket claimed 127.0.0.1 after the probe.' \
  'try:' \
  '    server = socket.socket()' \
  '    server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)' \
  '    server.bind(("127.0.0.1", int(port)))' \
  'except OSError:' \
  '    server.close()' \
  '    server = socket.socket(socket.AF_INET6)' \
  '    server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)' \
  '    server.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)' \
  '    server.bind(("::1", int(port)))' \
  'server.listen(2)' \
  'server.settimeout(float(os.environ.get("ETTUN_TEST_WAIT_SECONDS", "20")))' \
  'for _ in range(4):' \
  '    connection, _ = server.accept()' \
  '    connection.sendall(b"ETTUN_BOOTSTRAP\\n")' \
  '    received = b""' \
  '    while True:' \
  '        chunk = connection.recv(65536)' \
  '        if not chunk:' \
  '            break' \
  '        received += chunk' \
  '    if received.startswith(b"ETTUN_PAYLOAD:"):' \
  '        with open(output, "wb") as payload_file:' \
  '            payload_file.write(received)' \
  '        connection.close()' \
  '        break' \
  '    connection.close()' \
  'server.close()' \
  'PY' \
  'fi' \
  'exit "${ETTUN_TEST_EXIT:-0}"'
_write_stub "$bin/test-transport" \
  'printf "transport\n" >>"$ETTUN_TEST_LOG"' \
  'for arg in "$@"; do printf "<%s>\n" "$arg" >>"$ETTUN_TEST_LOG"; done' \
  'printf "%s\n" "$3" >"$ETTUN_TEST_REMOTE_COMMAND"' \
  'printf "%s\n" "--" >>"$ETTUN_TEST_LOG"'
_write_stub "$bin/v2-transport" \
  'if [[ ${1:-} == --ettun-capabilities ]]; then' \
  '  printf "capability-query\n" >>"$ETTUN_TEST_LOG"' \
  '  printf "connect-v2\n"' \
  '  exit 0' \
  'fi' \
  'printf "transport-v2\n" >>"$ETTUN_TEST_LOG"' \
  'for arg in "$@"; do printf "<%s>\n" "$arg" >>"$ETTUN_TEST_LOG"; done' \
  'printf "%s\n" "$5" >"$ETTUN_TEST_REMOTE_COMMAND"' \
  'printf "%s\n" "--" >>"$ETTUN_TEST_LOG"'
_write_stub "$bin/single-invocation-transport" \
  'if [[ ${1:-} == --ettun-capabilities ]]; then' \
  '  printf "%s\n" connect-v2 single-invocation-v1' \
  '  exit 0' \
  'fi' \
  'printf "single-invocation\n" >>"$ETTUN_TEST_LOG"' \
  'printf "%s\n" "$ETTUN_RETRY_MARKER" >&2' \
  'exit 75'
# Control-side helper for the losing-transport stub. "handshake" binds the
# control port the way ET binds localhost (127.0.0.1 and ::1, keeping
# whichever succeeds), records the bound families, and completes ettun's
# control handshake. With "time-wait" it first leaves an outgoing TIME-WAIT
# on 127.0.0.1:PORT, modeling a socket that claimed the port after ettun's
# probe but before the transport bound it. Exit 4 means host traffic already
# held a port the scenario needed, so the caller retries with fresh ports.
losing_helper="$tmp/losing-transport.py"
cat >"$losing_helper" <<'PY'
import errno
import os
import select
import socket
import sys

_, port, token, state, mode = sys.argv
port = int(port)


def record(line):
    with open(state, "a", encoding="utf-8") as output:
        output.write(line + "\n")


if mode == "time-wait":
    peer = socket.socket()
    peer.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    peer.bind(("127.0.0.1", 0))
    peer.listen(1)
    client = socket.socket()
    try:
        client.bind(("127.0.0.1", port))
    except OSError as error:
        if error.errno == errno.EADDRINUSE:
            sys.exit(4)
        raise
    client.connect(peer.getsockname())
    accepted, _ = peer.accept()
    client.close()
    accepted.settimeout(float(os.environ.get("ETTUN_TEST_WAIT_SECONDS", "20")))
    accepted.recv(1)
    accepted.close()
    peer.close()
if mode == "early-close":
    # A transport listener without SO_REUSEADDR that closes ettun's first
    # control connection itself, leaving its own TIME-WAIT on the port.
    listener = socket.socket()
    try:
        listener.bind(("127.0.0.1", port))
    except OSError as error:
        if error.errno == errno.EADDRINUSE:
            sys.exit(4)
        raise
    listener.listen(1)
    listener.settimeout(float(os.environ.get("ETTUN_TEST_WAIT_SECONDS", "20")))
    connection, _ = listener.accept()
    listener.close()
    connection.close()
    record("closed")
    sys.exit(0)
listeners = []
for family, host in ((socket.AF_INET, "127.0.0.1"), (socket.AF_INET6, "::1")):
    try:
        listener = socket.socket(family)
        listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        if family == socket.AF_INET6:
            listener.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)
        listener.bind((host, port))
        listener.listen(1)
    except OSError as error:
        listener.close()
        # The ::1 case needs ET's other family available on this port.
        if (mode == "time-wait" and family == socket.AF_INET6
                and error.errno == errno.EADDRINUSE):
            sys.exit(4)
        continue
    listeners.append(listener)
    record(f"bound {host}")
if not listeners:
    sys.exit(1)
ready, _, _ = select.select(listeners, [], [], float(os.environ.get("ETTUN_TEST_WAIT_SECONDS", "20")))
if not ready:
    sys.exit(1)
connection, _ = ready[0].accept()
for listener in listeners:
    listener.close()
connection.settimeout(float(os.environ.get("ETTUN_TEST_WAIT_SECONDS", "20")))
reader = connection.makefile("rb")
connection.sendall(b"ETTUN_CONTROL\n")
if reader.readline() != f"{token}\n".encode():
    sys.exit(1)
connection.sendall(f"ETTUN_ATTACHED:{token}\n".encode())
if reader.readline() != f"ETTUN_CONFIRM:{token}\n".encode():
    sys.exit(1)
connection.sendall(f"ETTUN_CONFIRMED:{token}\n".encode())
record("attached")
PY
printf -v losing_helper_q '%q' "$losing_helper"
# Models a local socket claiming a port after ettun probed it but before the
# transport's listener bound it. The first invocation asks the test's occupier
# to take its control or local data port, then fails as a bind failure would
# (or exits with ETTUN_TEST_OCCUPY_EXIT). Role "attached" first completes the
# control handshake, so the port is lost only after a real session attached.
# Role "et" leaves a TIME-WAIT on 127.0.0.1 and then, like ET, serves the
# handshake on ::1 and exits successfully. Role "linger" only publishes its
# control port, for a socket-table stub to list as a leftover connection.
# Role "early-close" accepts ettun's first control connection on a listener
# without SO_REUSEADDR, closes it first, and fails.
_write_stub "$bin/losing-transport" \
  "$publish_file_function" \
  "losing_helper=$losing_helper_q" \
  'printf "losing\n" >>"$ETTUN_TEST_LOG"' \
  'printf "<%s>\n" "$2" >>"$ETTUN_TEST_LOG"' \
  'count=0' \
  '[[ -r "$ETTUN_TEST_COUNT" ]] && read -r count <"$ETTUN_TEST_COUNT"' \
  'count=$((count + 1))' \
  'printf "%s\n" "$count" >"$ETTUN_TEST_COUNT"' \
  'if ((count == 1)) && [[ -n "${ETTUN_TEST_OCCUPY_ROLE:-}" ]]; then' \
  '  mapping=$2' \
  '  control_mapping=${mapping##*,}' \
  '  case $ETTUN_TEST_OCCUPY_ROLE in' \
  '    control | attached | et | linger | early-close) port=${control_mapping%%:*} ;;' \
  '    local) port=${mapping%%:*} ;;' \
  '  esac' \
  '  token=${ETTUN_RETRY_MARKER#ETTUN_COLLISION:}' \
  '  token=${token%%:*}' \
  '  case $ETTUN_TEST_OCCUPY_ROLE in' \
  '    attached | et | early-close)' \
  '      helper_mode=plain' \
  '      [[ $ETTUN_TEST_OCCUPY_ROLE != et ]] || helper_mode=time-wait' \
  '      [[ $ETTUN_TEST_OCCUPY_ROLE != early-close ]] || helper_mode=early-close' \
  '      helper_status=0' \
  '      "$ETTUN_TEST_PYTHON" "$losing_helper" "$port" "$token" "$ETTUN_TEST_OCCUPY_STATE" "$helper_mode" || helper_status=$?' \
  '      if ((helper_status == 4)); then' \
  '        printf "losing-transport: precondition missed on port %s\\n" "$port" >&2' \
  '        exit 98' \
  '      fi' \
  '      ((helper_status == 0)) || exit 1' \
  '      [[ $ETTUN_TEST_OCCUPY_ROLE != et ]] || exit 0' \
  '      [[ $ETTUN_TEST_OCCUPY_ROLE != early-close ]] || exit 1' \
  '      ;;' \
  '  esac' \
  '  publish_file "$ETTUN_TEST_OCCUPY_REQUEST" "$port"' \
  '  [[ $ETTUN_TEST_OCCUPY_ROLE != linger ]] || exit 1' \
  '  # Wait as long as the occupier waits for this request.' \
  '  ack_wait=$((SECONDS + 3 * ${ETTUN_TEST_WAIT_SECONDS:-20}))' \
  '  while ((SECONDS < ack_wait)); do' \
  '    [[ -e "$ETTUN_TEST_OCCUPY_ACK" || -e "$ETTUN_TEST_OCCUPY_ACK.failed" ]] && break' \
  '    sleep 0.05' \
  '  done' \
  '  if [[ -e "$ETTUN_TEST_OCCUPY_ACK.failed" ]]; then' \
  '    printf "losing-transport: precondition missed on port %s\\n" "$port" >&2' \
  '    exit 98' \
  '  fi' \
  '  if [[ ! -e "$ETTUN_TEST_OCCUPY_ACK" ]]; then' \
  '    printf "losing-transport: occupier never confirmed port %s\n" "$port" >&2' \
  '    exit 97' \
  '  fi' \
  '  printf "bind 127.0.0.1:%s: Address already in use\n" "$port" >&2' \
  '  exit "${ETTUN_TEST_OCCUPY_EXIT:-1}"' \
  'fi' \
  'exit "${ETTUN_TEST_EXIT:-0}"'
_write_stub "$bin/blocking-transport" \
  "$publish_file_function" \
  'publish_file "$ETTUN_TEST_TRANSPORT_PID" "$$"' \
  'sleep 300 &' \
  'child=$!' \
  'publish_file "$ETTUN_TEST_TRANSPORT_CHILD_PID" "$child"' \
  'wait "$child"'
_write_stub "$bin/interactive-transport" \
  "$publish_file_function" \
  'publish_file "$ETTUN_TEST_TRANSPORT_PID" "$$"' \
  'trap "" INT' \
  '[[ -z "${ETTUN_TEST_TRANSPORT_COUNT:-}" ]] || printf "1\n" >>"$ETTUN_TEST_TRANSPORT_COUNT"' \
  'if [[ -n "${ETTUN_TEST_RESUME_MARKER:-}" ]]; then' \
  '  resume_ready="$ETTUN_TEST_RESUME_MARKER.ready"' \
  '  resume_pid_file="$ETTUN_TEST_RESUME_MARKER.pid"' \
  '  rm -f "$resume_ready" "$resume_pid_file" "$ETTUN_TEST_RESUME_MARKER"' \
  '  "$ETTUN_TEST_PYTHON" - "$resume_ready" "$ETTUN_TEST_RESUME_MARKER" <<PY >/dev/null 2>&1 &' \
  'import signal' \
  'import sys' \
  'def mark_resumed(_signum, _frame):' \
  '    open(sys.argv[2], "wb").close()' \
  'signal.signal(signal.SIGCONT, mark_resumed)' \
  'open(sys.argv[1], "wb").close()' \
  'while True:' \
  '    signal.pause()' \
  'PY' \
  '  resume_observer=$!' \
  '  publish_file "$resume_pid_file" "$resume_observer"' \
  '  # Stay alive to avoid SIGCHLD during read; group cleanup is asserted by the test.' \
  '  resume_wait=$((SECONDS + ${ETTUN_TEST_WAIT_SECONDS:-20}))' \
  '  while [[ ! -e "$resume_ready" ]] && ((SECONDS < resume_wait)); do sleep 0.1; done' \
  '  if [[ ! -e "$resume_ready" ]]; then' \
  '    printf "resume observer did not become ready\n" >&2' \
  '    kill "$resume_observer" 2>/dev/null || true' \
  '    exit 1' \
  '  fi' \
  'fi' \
  '[[ -z "${ETTUN_TEST_AUTH_STATE:-}" ]] ||' \
  '  publish_file "$ETTUN_TEST_AUTH_STATE" "$(ps -o pid=,pgid=,tpgid=,stat= -p "$$")"' \
  'printf "Passcode: "' \
  'IFS= read -r answer' \
  'publish_file "$ETTUN_TEST_AUTH_RESULT" "$answer"' \
  'exec sleep 300'
_write_stub "$bin/interactive-attached-transport" \
  "$publish_file_function" \
  'publish_file "$ETTUN_TEST_TRANSPORT_PID" "$$"' \
  'printf "Passcode: "' \
  'if [[ -n "${ETTUN_TEST_PREAUTH_STOPPED:-}" ]]; then' \
  '  : >"$ETTUN_TEST_PREAUTH_STOPPED"' \
  '  kill -TTIN 0' \
  'fi' \
  'IFS= read -r answer' \
  'publish_file "$ETTUN_TEST_AUTH_RESULT" "$answer"' \
  'mapping=$2' \
  'control_mapping=${mapping#*,}' \
  'control_port=${control_mapping%%:*}' \
  'token=${ETTUN_RETRY_MARKER#ETTUN_COLLISION:}' \
  'token=${token%%:*}' \
  'exec python3 - "$control_port" "$token" <<PY' \
  'import os' \
  'import signal' \
  'import socket' \
  'import sys' \
  'import time' \
  'resume_count = 0' \
  'def mark_resumed(_signum, _frame):' \
  '    global resume_count' \
  '    resume_count += 1' \
  '    with open(os.environ["ETTUN_TEST_CONTROL_RESUMED"], "w", encoding="utf-8") as output:' \
  '        output.write(str(resume_count))' \
  '    if resume_count <= 3 and os.environ.get("ETTUN_TEST_RESTOP_AFTER_CONT") == "1":' \
  '        os.killpg(os.getpgrp(), signal.SIGSTOP)' \
  'signal.signal(signal.SIGINT, lambda _signum, _frame: sys.exit(130))' \
  'signal.signal(signal.SIGCONT, signal.SIG_DFL)' \
  'signal.pthread_sigmask(signal.SIG_UNBLOCK, {signal.SIGINT, signal.SIGCONT})' \
  '# Like ET, fall back to ::1 if a socket claimed 127.0.0.1 after the probe.' \
  'try:' \
  '    server = socket.socket()' \
  '    server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)' \
  '    server.bind(("127.0.0.1", int(sys.argv[1])))' \
  'except OSError:' \
  '    server.close()' \
  '    server = socket.socket(socket.AF_INET6)' \
  '    server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)' \
  '    server.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)' \
  '    server.bind(("::1", int(sys.argv[1])))' \
  'server.listen(1)' \
  'open(os.environ["ETTUN_TEST_CONTROL_READY"], "wb").close()' \
  'connection, _ = server.accept()' \
  'connection.sendall(b"ETTUN_CONTROL\\n")' \
  'received = b""' \
  'with connection:' \
  '    while b"\\n" not in received:' \
  '        chunk = connection.recv(256)' \
  '        if not chunk:' \
  '            break' \
  '        received += chunk' \
  '    with open(os.environ["ETTUN_TEST_CONTROL_TOKEN"], "wb") as output:' \
  '        output.write(received)' \
  '    expected_token = f"{sys.argv[2]}\\n".encode()' \
  '    if received != expected_token:' \
  '        raise RuntimeError(f"unexpected token: {received!r}")' \
  '    time.sleep(float(os.environ.get("ETTUN_TEST_ACK_DELAY", "0")))' \
  '    connection.sendall(f"ETTUN_ATTACHED:{sys.argv[2]}\\n".encode())' \
  '    confirm = b""' \
  '    while b"\\n" not in confirm:' \
  '        chunk = connection.recv(256)' \
  '        if not chunk:' \
  '            break' \
  '        confirm += chunk' \
  '    expected = f"ETTUN_CONFIRM:{sys.argv[2]}\\n".encode()' \
  '    if confirm != expected:' \
  '        raise RuntimeError(f"unexpected confirmation: {confirm!r}")' \
  '    signal.pthread_sigmask(signal.SIG_BLOCK, {signal.SIGCONT})' \
  '    signal.signal(signal.SIGCONT, mark_resumed)' \
  '    connection.sendall(f"ETTUN_CONFIRMED:{sys.argv[2]}\\n".encode())' \
  '    signal.pthread_sigmask(signal.SIG_UNBLOCK, {signal.SIGCONT})' \
  '    resume_deadline = time.monotonic() + float(os.environ.get("ETTUN_TEST_WAIT_SECONDS", "20"))' \
  '    resumed = os.environ["ETTUN_TEST_CONTROL_RESUMED"]' \
  '    while not os.path.exists(resumed) and time.monotonic() < resume_deadline:' \
  '        time.sleep(0.01)' \
  '    if not os.path.exists(resumed):' \
  '        raise TimeoutError("transport did not resume after control handoff")' \
  '    connection.sendall(b"ETTUN_HELD\\n")' \
  '    open(os.environ["ETTUN_TEST_CONTROL_HELD"], "wb").close()' \
  '    try:' \
  '        while connection.recv(256):' \
  '            pass' \
  '    except ConnectionResetError:' \
  '        pass' \
  'open(os.environ["ETTUN_TEST_CONTROL_EOF"], "wb").close()' \
  'server.close()' \
  '# Optionally behave like ET waiting to reconnect: stay alive after the' \
  '# graceful-stop EOF so only a forced stop can end the transport.' \
  'if os.environ.get("ETTUN_TEST_LINGER_AFTER_EOF") == "1":' \
  '    linger_deadline = time.monotonic() + 3 * float(os.environ.get("ETTUN_TEST_WAIT_SECONDS", "20"))' \
  '    while time.monotonic() < linger_deadline:' \
  '        time.sleep(0.05)' \
  'PY'
_write_stub "$bin/worker-pgrp-transport" \
  'worker_pgid=$(ps -o pgid= -p "$PPID" | tr -d " ")' \
  'adapter_pgid=$(ps -o pgid= -p "$$" | tr -d " ")' \
  'printf "%s %s\n" "$worker_pgid" "$adapter_pgid" >"$ETTUN_TEST_WORKER_PGRPS"'
_write_stub "$bin/tstp-exit-transport" \
  'kill -TSTP 0' \
  'exit 127'
_write_stub "$bin/exit-127-transport" \
  'exit 127'
_write_stub "$bin/delayed-control-transport" \
  "$publish_file_function" \
  'publish_file "$ETTUN_TEST_TRANSPORT_PID" "$$"' \
  'mapping=$2' \
  'control_mapping=${mapping#*,}' \
  'control_port=${control_mapping%%:*}' \
  'token=${ETTUN_RETRY_MARKER#ETTUN_COLLISION:}' \
  'token=${token%%:*}' \
  'sleep 1' \
  'python3 - "$control_port" "$ETTUN_TEST_CONTROL_TOKEN" "${ETTUN_TEST_CONTROL_READY:-}" "$token" "${ETTUN_TEST_CONTROL_ATTACHED:-}" "${ETTUN_TEST_CONTROL_EOF:-}" <<PY' \
  'import os' \
  'import socket' \
  'import signal' \
  'import sys' \
  'import time' \
  'signal.signal(signal.SIGINT, lambda _signum, _frame: sys.exit(130))' \
  'signal.pthread_sigmask(signal.SIG_UNBLOCK, {signal.SIGINT})' \
  '# Like ET, fall back to ::1 if a socket claimed 127.0.0.1 after the probe.' \
  'try:' \
  '    server = socket.socket()' \
  '    server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)' \
  '    server.bind(("127.0.0.1", int(sys.argv[1])))' \
  'except OSError:' \
  '    server.close()' \
  '    server = socket.socket(socket.AF_INET6)' \
  '    server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)' \
  '    server.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)' \
  '    server.bind(("::1", int(sys.argv[1])))' \
  'server.listen(1)' \
  'if sys.argv[3]:' \
  '    open(sys.argv[3], "wb").close()' \
  'expected_stop = f"ETTUN_STOP:{sys.argv[4]}\n".encode()' \
  'expected_attach = f"{sys.argv[4]}\n".encode()' \
  '# Without an attach marker the case expects a stop request. Under load the' \
  '# control helper can still attach before the signal lands; turn it away' \
  '# and keep listening rather than record that race as the result.' \
  'while True:' \
  '    connection, _ = server.accept()' \
  '    connection.sendall(b"ETTUN_CONTROL\\n")' \
  '    received = b""' \
  '    while b"\n" not in received:' \
  '        chunk = connection.recv(256)' \
  '        if not chunk:' \
  '            break' \
  '        received += chunk' \
  '    if received == expected_attach and not sys.argv[5]:' \
  '        connection.close()' \
  '        continue' \
  '    break' \
  'with connection:' \
  '    with open(sys.argv[2], "wb") as output:' \
  '        output.write(received)' \
  '    # ETTUN_TEST_CONTROL_SILENT keeps a stop request unacknowledged, like a' \
  '    # supervisor that ET can no longer reach.' \
  '    if received == expected_stop and not os.environ.get("ETTUN_TEST_CONTROL_SILENT"):' \
  '        connection.sendall(f"ETTUN_STOPPED:{sys.argv[4]}\n".encode())' \
  '    elif received == expected_attach:' \
  '        connection.sendall(f"ETTUN_ATTACHED:{sys.argv[4]}\n".encode())' \
  '        confirm = b""' \
  '        while b"\n" not in confirm:' \
  '            chunk = connection.recv(256)' \
  '            if not chunk:' \
  '                break' \
  '            confirm += chunk' \
  '        expected_confirm = f"ETTUN_CONFIRM:{sys.argv[4]}\n".encode()' \
  '        if confirm == expected_confirm:' \
  '            connection.sendall(f"ETTUN_CONFIRMED:{sys.argv[4]}\n".encode())' \
  '            if sys.argv[5]:' \
  '                open(sys.argv[5], "wb").close()' \
  '    try:' \
  '        while connection.recv(256):' \
  '            pass' \
  '    except ConnectionResetError:' \
  '        pass' \
  'if sys.argv[6]:' \
  '    open(sys.argv[6], "wb").close()' \
  'server.close()' \
  '# Optionally keep running after the control EOF, as ET does while it' \
  '# finishes its own shutdown, so a case can observe the stop poll.' \
  '# ETTUN_TEST_CONTROL_LINGERED marks that the linger ran to its end, so a' \
  '# case can tell an exit from a kill.' \
  'linger = float(os.environ.get("ETTUN_TEST_CONTROL_LINGER", "0"))' \
  'if linger:' \
  '    time.sleep(linger)' \
  '    lingered = os.environ.get("ETTUN_TEST_CONTROL_LINGERED")' \
  '    if lingered:' \
  '        open(lingered, "wb").close()' \
  'PY'
# Accepts each control connection and closes it at once, the way ET's local
# listener behaves while nothing on VIA accepts the forwarded channel yet. Each
# accept appends a monotonic timestamp to ETTUN_TEST_CONTROL_CONNECTS; after
# ETTUN_TEST_CONTROL_CONNECT_LIMIT accepts the transport exits successfully.
_write_stub "$bin/closing-control-transport" \
  "$publish_file_function" \
  'publish_file "$ETTUN_TEST_TRANSPORT_PID" "$$"' \
  'mapping=$2' \
  'control_mapping=${mapping#*,}' \
  'control_port=${control_mapping%%:*}' \
  'exec python3 - "$control_port" <<PY' \
  'import os' \
  'import socket' \
  'import sys' \
  'import time' \
  '# Like ET, fall back to ::1 if a socket claimed 127.0.0.1 after the probe.' \
  'try:' \
  '    server = socket.socket()' \
  '    server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)' \
  '    server.bind(("127.0.0.1", int(sys.argv[1])))' \
  'except OSError:' \
  '    server.close()' \
  '    server = socket.socket(socket.AF_INET6)' \
  '    server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)' \
  '    server.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)' \
  '    server.bind(("::1", int(sys.argv[1])))' \
  'server.listen(4)' \
  'server.settimeout(float(os.environ.get("ETTUN_TEST_WAIT_SECONDS", "20")))' \
  'limit = int(os.environ.get("ETTUN_TEST_CONTROL_CONNECT_LIMIT", "6"))' \
  'with open(os.environ["ETTUN_TEST_CONTROL_CONNECTS"], "a", encoding="utf-8") as log:' \
  '    for _ in range(limit):' \
  '        connection, _ = server.accept()' \
  '        log.write(f"{time.monotonic():.3f}\\n")' \
  '        log.flush()' \
  '        connection.close()' \
  'server.close()' \
  'PY'
# Records which descriptors the adapter inherited, then exits successfully:
# whether fd 6 is open (with the first line read from it, so a caller's
# descriptor proves it arrived unread), how many nap FIFOs exist below
# TMPDIR's run directories, which inherited descriptors (if any) refer to
# one, and whether the launcher had enabled builtin naps (nap.on).
_write_stub "$bin/fd-listing-transport" \
  'fd6=closed' \
  'if { : <&6; } 2>/dev/null; then' \
  '  # Never read a FIFO here: an inherited nap FIFO would block forever.' \
  '  if [[ -p /dev/fd/6 ]]; then' \
  '    fd6=open:fifo' \
  '  else' \
  '    fd6_line=' \
  '    IFS= read -r fd6_line <&6 || true' \
  '    fd6="open:$fd6_line"' \
  '  fi' \
  'fi' \
  'exec python3 - "$fd6" "$ETTUN_TEST_FD_RESULT" <<PY' \
  'import glob' \
  'import os' \
  'import sys' \
  'fd6, result = sys.argv[1:]' \
  'runs = glob.glob(os.path.join(os.environ["TMPDIR"], "ettun.*"))' \
  'naps = set()' \
  'for run in runs:' \
  '    try:' \
  '        info = os.stat(os.path.join(run, "nap.fifo"))' \
  '    except OSError:' \
  '        continue' \
  '    naps.add((info.st_dev, info.st_ino))' \
  'held = []' \
  'for name in os.listdir("/dev/fd"):' \
  '    try:' \
  '        info = os.fstat(int(name))' \
  '    except (OSError, ValueError):' \
  '        continue' \
  '    if (info.st_dev, info.st_ino) in naps:' \
  '        held.append(name)' \
  'nap_on = any(os.path.exists(os.path.join(run, "nap.on")) for run in runs)' \
  'held_text = ",".join(sorted(held)) or "none"' \
  'with open(result + ".tmp", "w", encoding="utf-8") as output:' \
  '    output.write(f"fd6={fd6}\\nnap_fifos={len(naps)}\\nheld={held_text}\\nnap_on={int(nap_on)}\\n")' \
  'os.replace(result + ".tmp", result)' \
  'PY'
_write_stub "$bin/dropping-control-transport" \
  "$publish_file_function" \
  'publish_file "$ETTUN_TEST_TRANSPORT_PID" "$$"' \
  'mapping=$2' \
  'control_mapping=${mapping#*,}' \
  'control_port=${control_mapping%%:*}' \
  'token=${ETTUN_RETRY_MARKER#ETTUN_COLLISION:}' \
  'token=${token%%:*}' \
  'python3 - "$control_port" "$token" <<PY' \
  'import os' \
  'import socket' \
  'import time' \
  'import sys' \
  '# Like ET, fall back to ::1 if a socket claimed 127.0.0.1 after the probe.' \
  'try:' \
  '    server = socket.socket()' \
  '    server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)' \
  '    server.bind(("127.0.0.1", int(sys.argv[1])))' \
  'except OSError:' \
  '    server.close()' \
  '    server = socket.socket(socket.AF_INET6)' \
  '    server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)' \
  '    server.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)' \
  '    server.bind(("::1", int(sys.argv[1])))' \
  'server.listen(4)' \
  'open(os.environ["ETTUN_TEST_CONTROL_READY"], "wb").close()' \
  'while not os.path.exists(os.environ["ETTUN_TEST_CONTROL_GATE"]):' \
  '    time.sleep(0.05)' \
  'expected_stop = f"ETTUN_STOP:{sys.argv[2]}\n".encode()' \
  'dropped_stop = False' \
  'while True:' \
  '    connection, _ = server.accept()' \
  '    connection.sendall(b"ETTUN_CONTROL\\n")' \
  '    received = b""' \
  '    with connection:' \
  '        while b"\n" not in received:' \
  '            chunk = connection.recv(256)' \
  '            if not chunk:' \
  '                break' \
  '            received += chunk' \
  '        if received != expected_stop:' \
  '            continue' \
  '        if not dropped_stop:' \
  '            open(os.environ["ETTUN_TEST_CONTROL_DROPPED"], "wb").close()' \
  '            dropped_stop = True' \
  '            continue' \
  '        with open(os.environ["ETTUN_TEST_CONTROL_TOKEN"], "wb") as output:' \
  '            output.write(received)' \
  '        connection.sendall(f"ETTUN_STOPPED:{sys.argv[2]}\n".encode())' \
  '        while connection.recv(256):' \
  '            pass' \
  '        break' \
  'server.close()' \
  'PY'

_decode_remote_payload() {
  local wire="$1" magic token payload

  IFS=: read -r magic token payload <<<"$wire"
  [[ "$magic" == ETTUN_PAYLOAD && "$token" =~ ^[0-9a-f]{32}$ ]] || return 1
  if printf '%s' "$payload" | base64 -d 2>/dev/null | gzip -dc 2>/dev/null; then
    return
  fi
  printf '%s' "$payload" | base64 -D 2>/dev/null | gzip -dc
}

# Stub transports exit 0 without ever attaching a control stream, which ettun
# reports as a tunnel that was never ready. For them this status is success.
# shellcheck disable=SC2034 # Read by the suites.
UNATTACHED_EXIT=69

_run_ettun() {
  : >"$log"
  stdout="$tmp/stdout"
  stderr="$tmp/stderr"
  count="$tmp/count"
  remote_command_file="$tmp/remote-command"
  bootstrap_payload_file="$tmp/bootstrap-payload"
  run_exit=0
  : >"$count"
  : >"$remote_command_file"
  rm -f "$bootstrap_payload_file"
  rm -f "$port_probe_error"
  PATH="${ETTUN_TEST_PATH:-$bin:$test_system_path}" \
    HOME="$test_home" \
    XDG_STATE_HOME="$test_home/state" \
    ETTUN_TEST_LOG="$log" \
    ETTUN_TEST_REMOTE_COMMAND="$remote_command_file" \
    ETTUN_TEST_BOOTSTRAP_PAYLOAD="$bootstrap_payload_file" \
    ETTUN_TEST_PYTHON="$test_python" \
    ETTUN_TEST_PORT_PROBE_ERROR="$port_probe_error" \
    ETTUN_TEST_COUNT="$count" \
    ETTUN_TEST_COLLISIONS="${ETTUN_TEST_COLLISIONS:-0}" \
    ETTUN_TEST_PTY_OUTPUT="${ETTUN_TEST_PTY_OUTPUT:-0}" \
    ETTUN_TEST_EXIT="${ETTUN_TEST_EXIT:-0}" \
    ETTUN_TEST_FATAL_STATUS="${ETTUN_TEST_FATAL_STATUS:-}" \
    ETTUN_TEST_ECHO_ARGS="${ETTUN_TEST_ECHO_ARGS:-0}" \
    ETTUN_CLIENT_ID="${ETTUN_TEST_CLIENT_ID-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa}" \
    ETTUN_TEST_LSOF_EXIT="${ETTUN_TEST_LSOF_EXIT:-}" \
    ETTUN_TEST_LSOF_ESTABLISHED_PORT="${ETTUN_TEST_LSOF_ESTABLISHED_PORT:-}" \
    ETTUN_TEST_LSOF_REMOTE_PORT="${ETTUN_TEST_LSOF_REMOTE_PORT:-}" \
    ETTUN_TEST_SS_LISTENER_PORT="${ETTUN_TEST_SS_LISTENER_PORT:-}" \
    ETTUN_ET="${ETTUN_TEST_ET:-et}" \
    ETTUN_TRANSPORT="${ETTUN_TEST_TRANSPORT:-}" \
    bash "$SCRIPT" "$@" >"$stdout" 2>"$stderr" || run_exit=$?
  if [[ -s "$port_probe_error" ]]; then
    printf 'fixture port probe failed:\n' >>"$stderr"
    cat "$port_probe_error" >>"$stderr"
    run_exit=1
    _fail "fixture: local port availability probe failed"
    return 1
  fi
}

# Wait for a complete record: every fixture record ends in a newline, and a
# writer that does not publish atomically can leave a non-empty partial file.
_wait_for_file() {
  local path="$1" deadline=$((SECONDS + WAIT_DEADLINE_SECONDS)) last
  while :; do
    if [[ -s "$path" ]] && last=$(tail -c 1 "$path" 2>/dev/null) &&
      [[ -z "$last" ]]; then
      return
    fi
    ((SECONDS < deadline)) || return 1
    sleep 0.1
  done
}

_wait_for_marker() {
  local path="$1" deadline=$((SECONDS + WAIT_DEADLINE_SECONDS))
  while :; do
    [[ -e "$path" ]] && return
    ((SECONDS < deadline)) || return 1
    sleep 0.1
  done
}

# Leave one loopback TCP endpoint in TIME-WAIT and print its port. "client"
# models an outgoing connection, such as an `nc -z` health check, whose source
# port is PORT (or an ephemeral one) and which closes first without
# SO_REUSEADDR. "server" models a just-stopped SO_REUSEADDR listener that
# closed its accepted connection first. Exit 3 means PORT was already taken.
_make_time_wait() {
  "$test_python" - "$1" "${2:-0}" <<'PY'
import errno
import os
import socket
import sys

side, port = sys.argv[1], int(sys.argv[2])
server = socket.socket()
server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
client = socket.socket()
try:
    if side == "server":
        server.bind(("127.0.0.1", port))
    else:
        server.bind(("127.0.0.1", 0))
        if port:
            client.bind(("127.0.0.1", port))
except OSError as error:
    if error.errno == errno.EADDRINUSE:
        sys.exit(3)
    raise
server.listen(1)
if side == "server":
    client.connect(server.getsockname())
    accepted, _ = server.accept()
    held = server.getsockname()[1]
    first, second = accepted, client
else:
    client.connect(server.getsockname())
    accepted, _ = server.accept()
    held = client.getsockname()[1]
    first, second = client, accepted
first.close()
# Wait for the first closer's FIN so that side, not its peer, ends in TIME-WAIT.
second.settimeout(float(os.environ.get("ETTUN_TEST_WAIT_SECONDS", "20")))
second.recv(1)
second.close()
server.close()
print(held)
PY
}

# Every transport worker a suite starts carries a runtime directory beneath
# this suite's private temporary root in its argv, which proves ownership.
# Give exiting workers the usual bound, then kill and report any survivor so
# a cleanup gap fails the suite instead of leaving orphans on the host.
_leaked_workers() {
  local processes pid args

  # An unsuccessful census can omit a live worker, even if it printed rows.
  processes=$("$real_ps" -axo pid=,args= 2>/dev/null) || return $?
  while read -r pid args; do
    if [[ $pid =~ ^[0-9]+$ && $args == *--ettun-transport-worker*"$tmp/"* ]]; then
      printf '%s\n' "$pid"
    fi
  done <<<"$processes"
}

_assert_no_leaked_workers() {
  local workers pid deadline=$((SECONDS + WAIT_DEADLINE_SECONDS))

  while :; do
    if ! workers=$(_leaked_workers); then
      _fail "suite cleanup: could not inspect transport workers"
      return
    fi
    if [[ -z "$workers" ]]; then
      _pass "suite cleanup: no transport worker survives"
      return
    fi
    ((SECONDS < deadline)) || break
    sleep 0.1
  done
  while IFS= read -r pid; do
    # A worker started under job control leads its own process group.
    kill -KILL -- "-$pid" 2>/dev/null || kill -KILL "$pid" 2>/dev/null || true
  done <<<"$workers"
  _fail "suite cleanup: no transport worker survives (killed ${workers//$'\n'/ })"
}

_process_has_stopped() {
  local pid="$1" state

  state=$(ps -o stat= -p "$pid" 2>/dev/null || true)
  [[ -z "$state" || "$state" == *Z* ]]
}

_wait_for_processes_stopped() {
  local pid all_stopped deadline=$((SECONDS + WAIT_DEADLINE_SECONDS))

  while :; do
    all_stopped=1
    for pid in "$@"; do
      if ! _process_has_stopped "$pid"; then
        all_stopped=0
      fi
    done
    ((all_stopped == 1)) && return
    ((SECONDS < deadline)) || return 1
    sleep 0.1
  done
}

# Print ROOT and every live descendant, one PID per line, in PID order (a
# stable order lets _kill_process_tree compare snapshots).
_process_tree() {
  "$real_ps" -axo pid=,ppid= 2>/dev/null | awk -v root="$1" '
    { parent[$1] = $2 }
    END {
      tree[root] = 1
      print root
      do {
        grew = 0
        for (pid in parent) {
          if (!(pid in tree) && (parent[pid] in tree)) {
            tree[pid] = 1
            print pid
            grew = 1
          }
        }
      } while (grew)
    }' | sort -n
}

# SIGKILL ROOT's whole tree. A background job shares the suite's process
# group, so walk parentage instead. Stop each generation before reading the
# table again, so a parent cannot fork a child past the final snapshot, and
# kill every PID any snapshot saw: one reparented away from the tree after it
# was stopped would otherwise stay stopped forever.
_kill_process_tree() {
  local root="$1" tree previous='' seen=''
  # A tree that keeps changing (one that cannot be stopped, or a busy ps
  # table) must not keep cleanup here forever; kill what was seen by then.
  local deadline=$((SECONDS + WAIT_DEADLINE_SECONDS))
  while ((SECONDS < deadline)); do
    tree=$(_process_tree "$root")
    [[ "$tree" != "$previous" ]] || break
    previous=$tree
    seen+=" $tree"
    # Word splitting is intentional: signal every PID collected above.
    # shellcheck disable=SC2086
    kill -STOP $tree 2>/dev/null || true
  done
  # shellcheck disable=SC2086
  kill -KILL $seen 2>/dev/null || true
}

# Print what a stuck job is doing: its tree with each process's kernel wait
# channel, its signal masks (a lost or blocked wake shows up there), and the
# tail of each LOG it wrote.
_report_stuck_process() {
  local root="$1" tree pid log
  shift
  tree=$(_process_tree "$root")
  printf 'stuck process tree of %s:\n' "$root" >&2
  # procps truncates an unsized wait channel to six characters; other ps
  # implementations reject the width or the column, so fall back in steps.
  "$real_ps" -ww -o pid=,ppid=,stat=,wchan:32=,args= -p "${tree//$'\n'/,}" \
    >&2 2>/dev/null ||
    "$real_ps" -ww -o pid=,ppid=,stat=,wchan=,args= -p "${tree//$'\n'/,}" \
      >&2 2>/dev/null ||
    "$real_ps" -ww -o pid=,ppid=,stat=,args= -p "${tree//$'\n'/,}" >&2 ||
    true
  for pid in $tree; do
    [[ -r "/proc/$pid/status" ]] || continue
    printf '%s: %s\n' "$pid" "$(awk '/^(State|SigPnd|ShdPnd|SigBlk|SigIgn|SigCgt):/ {
      printf "%s%s", sep, $0; sep = " " }' "/proc/$pid/status")" >&2
  done
  for log in "$@"; do
    printf -- '--- %s:\n' "$log" >&2
    tail -n 40 "$log" >&2 2>/dev/null || printf '<unreadable>\n' >&2
  done
}

# Reap the background job PID and return its exit status. A bare `wait` on a
# job that never exits stalls the suite until CI cancels it, with no trace of
# why. Past the shared bound this instead fails LABEL, reports the job's
# process tree and the tail of each LOG, and kills the tree, so the suite
# fails fast with the evidence. The timing lint in ettun-collision-test
# rejects a bare `wait` anywhere else in the test tree.
_reap() {
  local pid="$1" label="$2" status=0 parent self
  shift 2
  if ! _wait_for_processes_stopped "$pid"; then
    _fail "$label: exits within ${WAIT_DEADLINE_SECONDS}s"
    _report_stuck_process "$pid" "$@"
    # Only kill our own child. A job this shell already reaped can leave its
    # PID to an unrelated process, which `wait` below simply rejects. Bash
    # 3.2 lacks BASHPID; there $$ names this shell only outside a subshell,
    # so inside one the check falls back to trusting the PID.
    self=${BASHPID:-}
    if [[ -z "$self" && "${BASH_SUBSHELL:-0}" == 0 ]]; then
      self=$$
    fi
    parent=$("$real_ps" -o ppid= -p "$pid" 2>/dev/null || true)
    parent=${parent//[[:space:]]/}
    if [[ -z "$self" || "$parent" == "$self" ]]; then
      _kill_process_tree "$pid"
    else
      printf '%s is not a child of this shell; left running\n' "$pid" >&2
    fi
  fi
  wait "$pid" 2>/dev/null || status=$?
  return "$status"
}

# Drain-latency cases must fail deterministically when a stop path still
# depends on a 1 s poll, not merely when that poll's phase happens to be
# unlucky. This sleep stretches exactly `sleep 1` far past every bound, so
# only a wake or a short poll can end such a wait in time. Each stretched
# sleep publishes its PID (exec keeps it) to ETTUN_TEST_STRETCH_MARKER, and
# ETTUN_TEST_STRETCH_ARM, when set, stretches only once that file exists.
stretch_bin="$tmp/stretch-bin"
mkdir -p "$stretch_bin"
_write_stub "$stretch_bin/sleep" \
  'if [[ $# -eq 1 && $1 == 1 ]] &&' \
  '  [[ -z ${ETTUN_TEST_STRETCH_ARM:-} || -e $ETTUN_TEST_STRETCH_ARM ]]; then' \
  '  [[ -z ${ETTUN_TEST_STRETCH_MARKER:-} ]] ||' \
  '    printf "%s\n" "$$" >>"$ETTUN_TEST_STRETCH_MARKER"' \
  "  exec $real_sleep_q \"\$((3 * \${ETTUN_TEST_WAIT_SECONDS:-20}))\"" \
  'fi' \
  "exec $real_sleep_q \"\$@\""

# Kill the stretched sleeps a failed drain case left behind, by recorded PID.
_kill_stretched_sleeps() {
  local marker="$1" pid
  [[ -r "$marker" ]] || return 0
  while read -r pid; do
    [[ "$pid" =~ ^[0-9]+$ ]] && kill -KILL "$pid" 2>/dev/null || true
  done <"$marker"
}

# Send SIGNAL to PID and print how many seconds pass until it has stopped
# (gone or a zombie). Fails after the shared wait bound.
_seconds_until_stopped_after_signal() {
  "$test_python" - "$1" "$2" <<'PY'
import os
import signal
import subprocess
import sys
import time

name, pid = sys.argv[1], int(sys.argv[2])
wait = float(os.environ.get("ETTUN_TEST_WAIT_SECONDS", "20"))
start = time.monotonic()
os.kill(pid, getattr(signal, f"SIG{name}"))
while True:
    state = subprocess.run(
        ["ps", "-o", "stat=", "-p", str(pid)],
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
        text=True,
    ).stdout.strip()
    if not state or "Z" in state:
        break
    if time.monotonic() - start >= wait:
        sys.exit(1)
    time.sleep(0.02)
print(f"{time.monotonic() - start:.2f}")
PY
}

# Succeed when the decimal SECONDS is below LIMIT seconds.
_seconds_below() {
  awk -v seconds="$1" -v limit="$2" 'BEGIN { exit !(seconds + 0 < limit + 0) }'
}

# ettun waits with builtin naps (a timed read on a private FIFO) where Bash
# allows it and falls back to `sleep` elsewhere. Cases whose signal handling
# depends on how ettun waits run in both modes through ettun's hidden
# ETTUN_INTERNAL_NAP=sleep switch. _nap_mode sets nap_env for the ettun
# environment and nap_label for case names.
nap_modes=(builtin sleep)
_nap_mode() {
  nap_env='' nap_label=''
  if [[ $1 == sleep ]]; then
    nap_env=sleep nap_label=' [sleep naps]'
  fi
}
# Builtin naps need Bash 5; an older Bash takes the sleep path in both modes.
nap_bash_major=$(PATH="$bin:$test_extended_system_path" bash -c 'printf %s "${BASH_VERSINFO[0]}"')

# Exec recorder. Put recorder_bin first on ettun's PATH and set
# ETTUN_TEST_RECORD_LOG: each recorded tool appends "PPID ROLE TOOL ARGS"
# and then execs the tool the fixture PATH would have run. ROLE comes from
# the parent's argv: "worker" for the transport worker, "ettun" for the
# launcher, its control helper subshell, and their command substitutions,
# "other" for the adapter and everything below it. A case appends
# "PHASE NAME" lines to the log to split it into phases; the et stub
# appends "PHASE transport" each time it starts. _write_recorder DIR
# LOOKUP_PATH builds another recorder over a different PATH; a tool
# LOOKUP_PATH lacks is not wrapped, so it stays missing.
printf -v recorder_script_q '%q' "$SCRIPT"
_write_recorder() {
  local recorder_dir="$1" lookup_path="$2" recorded_tool recorded_real
  local recorded_real_q

  mkdir -p "$recorder_dir"
  for recorded_tool in awk base64 cat chmod gzip grep head lsof mkdir mkfifo \
    mktemp mv od openssl perl ps rm rmdir sed sha256sum shasum sleep ss tee \
    tr wc; do
    recorded_real=$(PATH="$lookup_path" type -P "$recorded_tool") || continue
    printf -v recorded_real_q '%q' "$recorded_real"
    _write_stub "$recorder_dir/$recorded_tool" \
      "real_tool=$recorded_real_q" \
      "real_ps=$real_ps_q" \
      "ettun_script=$recorder_script_q" \
      'if [[ -n "${ETTUN_TEST_RECORD_LOG:-}" ]]; then' \
      '  # Read /proc where it exists: a ps per recorded launch would slow the' \
      '  # polls being measured.' \
      '  parent=' \
      '  if [[ -r /proc/$PPID/cmdline ]]; then' \
      '    while IFS= read -r -d "" parent_arg; do' \
      '      parent+=" $parent_arg"' \
      '    done </proc/$PPID/cmdline' \
      '    parent+=" "' \
      '  else' \
      '    parent=$("$real_ps" -ww -o args= -p "$PPID" 2>/dev/null </dev/null)' \
      '  fi' \
      '  case $parent in' \
      '    *" --ettun-transport-worker "*) role=worker ;;' \
      '    *"$ettun_script"*) role=ettun ;;' \
      '    *) role=other ;;' \
      '  esac' \
      '  printf "%s %s %s %s\n" "$PPID" "$role" "${0##*/}" "$*" >>"$ETTUN_TEST_RECORD_LOG"' \
      'fi' \
      'exec "$real_tool" "$@"'
  done
}
recorder_bin="$tmp/recorder-bin"
_write_recorder "$recorder_bin" "$bin:$test_extended_system_path"

# Print the recorded launches of TOOL by ettun's own processes (roles ettun
# and worker), optionally only those after the "PHASE NAME" line.
_recorded_launches() {
  local record="$1" tool="$2" phase="${3:-}" in_phase=1 ppid role name args

  [[ -z "$phase" ]] || in_phase=0
  while read -r ppid role name args; do
    if [[ $ppid == PHASE ]]; then
      [[ $role != "$phase" ]] || in_phase=1
      continue
    fi
    ((in_phase == 1)) || continue
    [[ $name == "$tool" && ($role == ettun || $role == worker) ]] || continue
    printf '%s %s %s %s\n' "$ppid" "$role" "$name" "$args"
  done <"$record"
}

# Print how many launches the record holds from processes of ROLE, so a case
# can prove the recorder classified ettun's own processes at all.
_recorded_role_count() {
  local record="$1" wanted="$2" ppid role name args count=0

  while read -r ppid role name args; do
    [[ $ppid != PHASE && $role == "$wanted" ]] || continue
    count=$((count + 1))
  done <"$record"
  printf '%s\n' "$count"
}

_recorded_count() {
  local launches
  launches=$(_recorded_launches "$@")
  [[ -n "$launches" ]] || {
    printf '0\n'
    return
  }
  printf '%s\n' "$launches" | wc -l | tr -d ' '
}

# Print the current wall-clock time in decimal seconds.
_now() {
  "$test_python" -c 'import time; print(f"{time.time():.3f}")'
}

# Succeed when COUNT <= RATE * SECONDS + SLACK.
_count_within_rate() {
  awk -v count="$1" -v rate="$2" -v seconds="$3" -v slack="$4" \
    'BEGIN { exit !(count + 0 <= rate * seconds + slack) }'
}
