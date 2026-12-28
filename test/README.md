# Test Harness

`test/run` is the local and CI entrypoint. It runs the suites sequentially
because they exercise process groups, terminal foreground ownership, signals,
and real loopback listeners. Parallel execution would make those operating
system boundaries contend with one another and turn timing failures into host
load measurements.

## Suite scope

- `install-test` covers the generated checkout installer: the direct wrapper
  and piped curl bootstrap, idempotent reinstall, `BIN_DIR` placement, refusal
  to replace a non-symlink destination, and a working published command.
- `ettun-collision-test` covers retry classification, transport failures,
  provider-assigned port palettes, single-invocation adapters, client identity,
  validation, signal forwarding, stop latency before and after attachment,
  parent death, and process-tree cleanup. The second-INT cases also run
  `bin/ettun` with a Bash before 5.1 where there is one (`/bin/bash` on macOS,
  or the one that `ETTUN_TEST_OLD_BASH` names). With Bash 3.2 there, a case on a
  pseudo-terminal checks that `ettun` refuses the Bash of macOS. The
  stop-latency and parent-death cases run with ettun's builtin naps and again
  with its `sleep` fallback
  (`ETTUN_INTERNAL_NAP=sleep`). The attached and pre-attachment stop cases
  in its local-launch section, and the unanswered pre-attachment stop, put
  the fixture's exec recorder on ettun's PATH and check which recorded tools
  the local side still launches per phase. The rest of that section checks
  how fast the control helper retries a listener that closes every
  connection, that the adapter never inherits the nap FIFO, and, statically,
  that nothing in `bin/ettun` writes to it.
- `ettun-custom-test` covers the legacy and capability-negotiated adapter
  contracts, worker status publication, pseudo-terminal authentication,
  Ctrl-C/Ctrl-Z behavior, and the foreground handoff between launcher and
  adapter. The Ctrl-C at a credential prompt and the second Ctrl-C during a
  graceful stop run in both nap modes, the latter with the exec recorder;
  the gate Ctrl-Z cases force the `sleep` fallback, since only an external
  sleep can be stopped there.
- `ettun-restart-test` covers session restarts with a scripted transport that
  completes the real control handshake: a server that goes away and returns, a
  first session that ends before it is ready, with and without a reason reported
  over the control port, a first session of stock ET that cannot reach the
  server, a first login that is refused at once or after that, the status
  record, the wait and a stop during it,
  refusals, a tunnel taken over by another launch before or during a wait,
  runtime files removed during a long session, the record of the port sets that
  a reverse route may still hold on the server, the traffic record with and
  without answers from the far side, a restart that hangs, a reverse
  route, a busy local port, and Ctrl-C and foreground ownership on a
  pseudo-terminal. A unit check runs ettun's own wait function to read the
  delays. The cases that stop or replace a launch during a wait, and one plain
  recovery, use the real delays; the rest shorten them
  (`ETTUN_INTERNAL_RESTART_DELAY=short`).
- `ettun-default-test` characterizes the ET argv contract, generated bootstrap
  (including how each installed shell family parses the typed command inside
  and outside tmux) and remote supervisor, private remote state, authenticated
  attachment and stop flows, stale-owner recovery, local/reverse relay
  cleanup, fixed reverse listener failures, coordinated local/remote port
  separation, local port probing, and recovery when a local port is lost
  before the transport binds it, also when connects to that port get no
  answer. Its bind-probe cases use real loopback
  listeners and TIME-WAIT sockets and compare ettun's answer with an actual
  bind on the host. They run once with perl when it is installed and once on a
  PATH that mirrors the system directories without perl, so the python3
  fallback is covered wherever ettun uses it (everywhere but macOS).
  The socket-table snapshot cases run on a PATH that mirrors the fixture and
  system directories without `ss`, with the real perl first, mostly behind
  an exec recorder: one full-table `lsof` per start that the first control
  choice reuses, fresh probes on a retry and after a transport failure, the
  hidden `off` switch, a skipped first attempt, a reverse-only start, a
  failing `ss`, a missing `lsof`, and one case with the system `lsof` and a
  `::1`-only listener that only the parsed table can see. The bind-probe
  cases run again on that PATH. Static checks pin the snapshot's single
  sources, its callers, and its lifetime; a unit check runs ettun's own
  snapshot functions in a scratch Bash to show that a failed parse leaves
  the snapshot unready; and direct calls pin the `lsof` stub's exit-99
  contract.
  Cases that run real listeners on generated ports retry with a fresh launch
  when the supervisor's own collision marker shows host traffic took a port,
  and the losing-transport cases retry with fresh ports when the stub reports
  that host traffic already held a port the scenario needed. The supervisor's
  poll bounds are checked with logging `sleep` stubs that accept or reject
  fractional seconds; a `ps` stub holds it in a listener's wait while a wake
  arrives, and another sends a second signal in the middle of its cleanup; and,
  with each available real relay, the failure report on the control port while
  another socket holds the relay port, the control handler's wake and the drain
  after an attached stream closes are checked end to end.
  Loopback targets are pinned to the generated `localhost` relay commands,
  which each available real relay then runs against IPv4-only, IPv6-only,
  dual-stack, and absent services, checking that the service's close reaches
  the client and that a reset session is never retried on another address.
- `ettun-fixture.sh` creates isolated command stubs and shared transport
  fixtures. It is sourced by the suites and is not an independent entrypoint.
  Its `perl` stub keeps most cases on the stubbed socket-table checks so
  fixed fixture ports do not depend on the host's real sockets. Its `lsof`
  stub picks a mode from the exact argv (per port, listener, or the full
  table, which lists the knob owners plus `ETTUN_TEST_LSOF_TABLE` in real
  `-Fn` layout), fails loudly on any other shape, and logs each call's mode
  to `ETTUN_TEST_LSOF_MODE_LOG`. Its
  stretched `sleep` turns any one-second poll left on a stop path into a
  failure rather than a lucky pass. Its exec recorder wraps common tools,
  logs each launch with the launching process's role (`ettun` for the
  launcher or its control helper, `worker`, or `other`) to
  `ETTUN_TEST_RECORD_LOG`, and runs the real tool; a case appends `PHASE`
  lines to split the log, the `et` stub appends `PHASE transport`, and
  `_write_recorder` builds a recorder over another PATH. When a
  caller starts a suite with SIGINT and SIGQUIT ignored, as a script's
  `suite &` does, the fixture re-executes it with default dispositions so
  the terminal Ctrl-C cases stay meaningful.
- `namespace-self-connect-test` is the dedicated Linux CI entrypoint for
  forcing a real TCP self-connection. It creates a network namespace before
  narrowing the ephemeral port range and fails if the kernel does not make
  the self-connection. The ordinary suite never changes that range. On Linux
  with Perl, iproute2, and access to network namespaces, run it explicitly
  with `sudo test/namespace-self-connect-test`.
- `lib/test.sh` owns the small assertion vocabulary and a guarded per-suite
  temporary root.

Most coverage uses deterministic fake ET, relay, and process-boundary helpers,
so it does not need a configured ET server. Where `ncat` or `socat` is available,
the default suite also exercises real loopback bootstrap and supervisor-stop
paths; otherwise those focused checks report a skip. Python 3 supplies portable
pseudo-terminal and socket fixtures on Linux and macOS.

Run everything with:

```bash
test/run
```

Every time bound in the suites derives from `ETTUN_TEST_WAIT_SECONDS`, the
shared bound for "wait until it happens" polls (20 seconds), or from
`ETTUN_TEST_TIME_SCALE`, a positive integer that multiplies every bound,
including that shared one. On a slow or heavily loaded host, raise it:

```bash
ETTUN_TEST_TIME_SCALE=3 test/run
```

A static check in `ettun-collision-test` fails on literal deadlines in the
test tree (`monotonic() + N`, `timeout=N`, `read -t N`, `SECONDS + N`,
sleeps or socket timeouts of half a second or more, and counted polls such as
`for _ in {1..N}` or `while ((n < N))` whose body sleeps), so new waits must
use those values too. It also rejects a bare `wait` in any form (`wait
"$pid"`, `wait $!`, `wait -n`, or a `wait` with no operand), which has no
deadline at all: reap background jobs with the fixture's `_reap PID LABEL
[LOG...]`, which waits out the shared bound, then fails the case, prints the
job's process tree and the tail of each log, and kills the tree. Only a
`wait "$pid"` on the line after an unconditional `kill -KILL` of the same
PID may stay bare.

Local runs invoke ShellCheck when it is installed. Shared CI sets
`ETTUN_SKIP_SHELLCHECK=1` for the behavioral matrix because its separate
required inventory job performs the same pinned lint once. To reproduce that
split locally:

```bash
ETTUN_SKIP_SHELLCHECK=1 test/run
awk -F '\t' '$1 == "program" { print $2 }' .github/shellcheck-files.txt |
  xargs shellcheck -x -P SCRIPTDIR
```

Both CI and `test/run` lint the `program` records in
`.github/shellcheck-files.txt`, so the inventory is the single list of shell
programs to update when adding one.

Keep fixtures generic and public. Tests should use reserved example names such
as `gateway.example` and `service.internal`, synthetic tokens, and temporary
paths rather than real hosts, accounts, or deployment details.
