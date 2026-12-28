# ettun

[![Tests](https://github.com/cgraf78/ettun/actions/workflows/test.yml/badge.svg?branch=main)](https://github.com/cgraf78/ettun/actions/workflows/test.yml?query=branch%3Amain)
[![License](https://img.shields.io/badge/license-MIT-67ac09)](LICENSE)
[![Bash](https://img.shields.io/badge/bash-%3E%3D3.2%20%28macOS%3A%20newer%29-blue)](#requirements)
[![Platform](https://img.shields.io/badge/platform-Linux%20%7C%20macOS%20%7C%20WSL%20%7C%20Termux-lightgrey)](#requirements)

`ettun` exposes a TCP endpoint reachable from an Eternal Terminal server at a
local loopback port. The command stays in the foreground while ET keeps the
underlying connection alive across roaming, sleep, and ordinary network loss.

```console
$ ettun gateway.example 10443 database.internal 443
ettun: localhost:10443 -> database.internal:443 via gateway.example (ET; Ctrl-C to stop)
```

The requested data port (`localhost:10443`) and one dynamically selected,
token-protected control port are opened on the client's loopback interface.
Only loopback listeners are opened on the ET server. `database.internal:443`
does not need to run ET; it only needs to be reachable from `gateway.example`.
A local route to `localhost` or `127.0.0.1` relays to `localhost`, and the
relay tries each address that name resolves to, as `ssh -L` does, so a service
listening on only one of `127.0.0.1` and `::1` is reachable either way. socat
1.7 resolves IPv4 only, and socat 1.8 skips `::1` on hosts with no other IPv6
address. A service listening on both may see the connection arrive from `::1`,
which matters to address-based allowlists.

Why not ET's own `--tunnel`/`--reversetunnel` forwards? In ET releases through
7.0.0, those always connect to localhost on the far end, even when given a
destination host. `ettun` relays to any host the far end can reach (the ET
server for a local route, the client for a reverse route). Ctrl-C cleans up
the remote relay, and a relay left behind by a lost connection is reclaimed by
the next run from the same client for the same port.

## Installation

Install with a checkout-backed curl bootstrap:

```bash
curl -fsSL https://raw.githubusercontent.com/cgraf78/ettun/main/install.sh | bash
```

This keeps a durable managed checkout under `$XDG_DATA_HOME` when that path is
absolute, or under `$HOME/.local/share` otherwise, and publishes a link to its
`ettun` command. It does not use a release asset or copy a second runtime tree.
Git and Bash 3.2 or newer are required, and macOS needs a newer Bash than its own
to run `ettun` in a terminal (see [Requirements](#requirements)).

To choose and manage the checkout yourself instead:

```bash
git clone https://github.com/cgraf78/ettun.git
cd ettun
bash install.sh
```

Keep that checkout in place: the installer publishes a symlink to `bin/ettun`,
so updating the checkout updates the installed command without creating a
second program copy. Rerunning the curl command safely fast-forwards its clean
managed checkout before republishing the same link.

`PREFIX` defaults to `$HOME/.local`; set `BIN_DIR` to override only the binary
directory. The installer retargets an existing symlink but refuses to replace a
real file or directory. Dependency managers can instead expose `bin/ettun`
directly. For example, a shdeps registry entry is:

```text
cgraf78/ettun  github
```

## Usage

```text
ettun VIA LOCAL_PORT TARGET TARGET_PORT
ettun VIA [--jump-host JUMP_HOST]
               [--local LOCAL_PORT TARGET TARGET_PORT]
               [--reverse REMOTE_PORT TARGET TARGET_PORT]
```

- `VIA` is an ET host or SSH-config-style name accepted by the ET client.
- `--jump-host` selects ET's native single-hop jump mode. It is available only
  with stock ET, not with a custom `ETTUN_TRANSPORT` adapter.
- A local route exposes an endpoint reachable from `VIA` on the client's
  loopback `LOCAL_PORT`. The original four-argument form remains equivalent to
  one `--local` route.
- A reverse route exposes an endpoint reachable from the client on
  `VIA`'s loopback `REMOTE_PORT`.
- The explicit form accepts one local route, one reverse route, or both. Both
  routes share one ET connection and one foreground lifecycle.

For a relay whose ET connection must cross one SSH jump host:

```bash
ettun relay.example --jump-host jump.example \
  --local 10443 database.internal 443
```

Press `Ctrl-C` to request authenticated remote cleanup and stop the tunnel. If
ET is disconnected and graceful cleanup is waiting for it to reconnect, press
`Ctrl-C` again to force local teardown. `Ctrl-Z` is intentionally ignored: the
control stream must stay alive for the remote relay's lifetime.

After bootstrap, the remote supervisor waits up to 120 seconds of polling
for the client to confirm its control stream. Rejected handshakes share
that budget. If the client disappears during startup, the supervisor
releases its listeners and reports an attachment timeout. This limit
ends at confirmation. Established tunnels can still resume after an outage.

## Requirements

The client needs:

- Bash 3.2 or newer. In a terminal on macOS, the system's own `/bin/bash` 3.2
  does not work, and `ettun` refuses to start with it: install a newer Bash, for
  example with `brew install bash`, and put it first on `PATH`. CI tests mostly
  newer Bash;
- the `et` client (ET 7.0 or newer), unless a custom transport adapter is
  configured;
- `base64`, `gzip`, and one of `sha256sum`, `shasum`, or `openssl`;
- standard Unix tools including `od`, `ps`, `sed`, and `tee`; and
- `ss` (preferred) or `lsof` for early detection of an occupied local port
  and of a busy local control port (without `ss`, a start that forwards a
  local port runs one `lsof` listing for both, see below; reverse-only
  starts are unchanged), plus `perl` (or, without it, `python3`, except on
  macOS) where available.
  Either attempts the listener's actual loopback bind, which also catches a
  Linux TIME-WAIT left by an outgoing connection; socket tables list TIME-WAIT
  but cannot show whether it blocks a listener. A requested local port that
  refuses the bind while no visible process owns it and nothing accepts on it
  (checked with a one-second loopback connect through perl or `nc`, when
  either is available) fails with status 75 and a hint to retry shortly. A
  listener whose accept queue is full drops that connect too, so it also
  gets status 75: a known limitation.

The `VIA` host needs `/bin/sh`, `env`, `etserver`, `flock`, `base64`, `gzip`, a
SHA-256 implementation, and either `socat` or Nmap's `ncat` 7.50 or newer
(older Ncat connects only to the first address `localhost` resolves to, which
for a loopback target is usually `::1`). `socat` is preferred because its relay
preserves transparent half-close behavior. The `ncat` fallback is suitable for
long-lived full-duplex protocols such as RDP and VNC, but request/response
protocols that half-close before reading a reply should use `socat`.

Where the `VIA` host's `sleep` accepts fractional seconds, as most do, the
remote supervisor polls in tenths of a second while it starts and stops;
otherwise it keeps whole-second polls and the same time limits.

### Remote login shells

ET runs `--command` by typing it into the remote login shell after that shell
starts. A startup file that attaches to tmux or Herdr, or execs another
interactive program, receives the command instead. A pane's shell would be
replaced by the bootstrap, and any other program would just receive the
typed text. ettun therefore starts the ET session with `NO_TMUX=1`
in the login shell's environment, through ET's `--terminal-path`
(`env NO_TMUX=1 etterminal`). ettun owns that option: its value replaces one an
`ETTUN_ET` wrapper passes ahead of ettun's arguments, including
`--macserver`'s. `env` and `etterminal` must therefore be on the `PATH` of a
non-interactive SSH command on `VIA` (and on a `--jump-host`); a host that
needs another etterminal path needs a custom transport adapter. Startup files
that auto-attach should skip the attach when `NO_TMUX` is set, regardless of
which multiplexer they would use. Interactive `et` logins are unaffected.

As a best-effort fallback, a command that still lands at a tmux or Herdr pane's
shell prompt (`TMUX` or `HERDR_ENV` set) neither replaces nor exits that shell.
A full-screen program in that pane would still receive it as typed input.
Either way the tunnel does not start, and ettun keeps waiting for the remote
bootstrap until it is stopped. A startup file that starts a new session must
honor `NO_TMUX` too, because its pane cannot be distinguished from an attached
session's pane.

ettun passes ET only long options, which ET 7.0 and 7.1 clients parse the same
way, plus `--no-persist`, which stops a 7.1 client from saving a session record
that could not restore the forwards (7.0 ignores it). The test suite checks
this argv against a stub ET. ettun itself has also been run end to end, outside
the suite, on loopback with ET 7.0.0 and 7.1.1 clients and servers. A 7.1
client also forwards the remote shell's terminal output, with CRLF line
endings, so ettun's output then also shows the typed bootstrap line and the
remote prompt; a 7.0 client forwards none of it.

ET exits 0 when the remote command ends, whatever its status, so ettun cannot
tell from that why a tunnel did not start. The remote supervisor therefore also
reports its reason to ettun over the private control forward, which works with
every client. ettun retries with other ports when a port was busy, and otherwise
names the reason and exits with the supervisor's status. If no reason arrived,
ettun says so and exits with status 69. With an ET 7.0 client that happens when
another program holds the control port, or when the server lacks a tool that the
bootstrap needs: `base64`, `gzip`, a SHA-256 tool, or `socat` or `ncat`.

## Configuration

| Variable | Purpose |
| --- | --- |
| `ETTUN_ET` | ET client executable name or path. Defaults to `et`. |
| `ETTUN_TRANSPORT` | Executable adapter used instead of invoking `et` directly. |
| `ETTUN_CLIENT_ID` | Stable 32-character lowercase hexadecimal client identity. Normally generated automatically. |
| `ETTUN_REMOTE_PORT_SLOT_V1` | For orchestrators such as [fwdports](https://github.com/cgraf78/fwdports). Provider-assigned integer from 0 through 818 that selects one disjoint generated-port palette. |
| `ETTUN_TRANSPORT_SINGLE_INVOCATION_V1` | For orchestrators such as [fwdports](https://github.com/cgraf78/fwdports). Prevalidated provider assertion that the selected adapter must not be reinvoked. The only accepted value is `1`. |
| `ETTUN_SESSION_RESTART_V1` | For orchestrators such as [fwdports](https://github.com/cgraf78/fwdports). Absolute path of a status record in a private directory. Setting it turns on [session restarts](#session-restarts). |
| `ETTUN_SESSION_TRAFFIC_V1` | For orchestrators such as [fwdports](https://github.com/cgraf78/fwdports). Absolute path of a record in a private directory. Setting it turns on the [traffic record](#traffic-record). |

Without `ETTUN_CLIENT_ID`, ettun creates a private identity at
`${XDG_STATE_HOME:-$HOME/.local/state}/ettun/client-id`. The identity is not an
authentication secret. It gives one client a stable remote ownership key so a
later invocation can reclaim that client's interrupted relay for the same local
port without interfering with another client.

### Session restarts

An ET client reconnects after a network change or a sleep, but not after the ET
server restarts: the new server no longer knows the session, and the client
exits, usually with status 0. By default ettun then ends too.

With `ETTUN_SESSION_RESTART_V1` set, ettun starts a new session instead, with
the same local port and the next of its five sets of remote ports. It also does
so when the first session logged in but ended before the tunnel was ready.

With stock ET, the first session may also start before the network does, as on a
laptop that starts its tunnels at login. When ET reports that the ET server
could not be reached, ettun tries again without a limit. It cannot tell a
missing network from a mistyped host name or port, a firewall, or a host without
an ET server, so it keeps trying those too. It treats the same reports of the
SSH client alike, but ET 7.0 hides them, so with that version a first session
that passed ET's own check and that SSH could not start ends ettun at once. An
adapter's messages have no agreed form, so a first session of an adapter that
could not connect still ends ettun.

A refused login in the first session ends ettun at once. After a start without
a network, the first login runs unattended: ettun ends when it failed three
times in a row, and the tunnel must be started again to log in by hand. A
server that reports a missing tool also ends ettun. Before a first session was
ready, ettun gives up as well after five sessions that logged in and in which
the server then did not answer at all.

ettun waits 1 second before the first restart and doubles the wait up to 30
seconds, plus up to a second of jitter. A session that ran for a minute,
including its login, resets the wait. A restart that is not ready after about
two minutes is ended and tried again. ettun keeps trying until one of these ends
it:

- a stop request, such as Ctrl-C or TERM, which also ends a wait at once
- transport status 78, which means that a launch gate refused
- another launch of the same tunnel by the same client, which ettun notices
  before and after each wait

To notice that, every launch writes a random value to
`${XDG_STATE_HOME:-$HOME/.local/state}/ettun/active.TUNNEL`, and removes it at
the end. Two launches that share `ETTUN_CLIENT_ID` but not that directory
cannot see each other, and would keep replacing each other's sessions.

The variable names a status record. Its directory must belong to the user and
be writable by nobody else, and no other launch may use the same path. While
ettun waits or reconnects, the record holds one line, `restarting<TAB>N`, where
N counts the waits of this launch. ettun removes the record when the tunnel is
ready again and when it exits.

Nobody may be there to answer a prompt, so every restart runs the transport
with `ETTUN_UNATTENDED=1`. The transport must then fail instead of asking for a
password, a passphrase or a security key touch. ettun does not add SSH options
to stock ET for this: whoever turns restarts on must provide an `ssh` or an
adapter that respects the variable. That includes an adapter that declares
`single-invocation-v1`: each new session invokes it again. ettun removes both
variables from the first session's environment, and an inherited
`ETTUN_UNATTENDED` has no effect.

`ettun --help` prints `Provider contract: session-restart-v1` when this is
supported.

### Traffic record

A local ET client accepts connections even while it has no network, so a
successful connect to the local port does not show that a tunnel works. With
`ETTUN_SESSION_TRAFFIC_V1` set, ettun asks the far supervisor for a sign of life
through the ready tunnel, over the control connection that it holds anyway, 15
seconds after each answer.

The variable names a record. Its directory must belong to the user and be
writable by nobody else, and no other launch may use the same path. The record
is one line of fixed width, a word and a number:

- `answered 0`: the far side answered. The next question follows within 15
  seconds.
- `waiting N`: the last question has had no answer for N seconds. ettun writes
  this every five seconds. N starts again at 0 after the computer slept or its
  clock was set, because the network then needs a moment to return.

ettun writes the line in place, and removes the record when a session ends. No
record, or an empty one, means that no session is ready, or that its first
question is only a few seconds old. A line older than 30 seconds says nothing,
for example right after a sleep.

An answer proves that the ET connection works and that the far relay listens. It
does not prove that a service behind the relay runs. A missing answer is no proof
of a broken tunnel either: ET resumes after an outage, and the question then
arrives late, or it waits behind a large upload that ET has queued. ettun
therefore never ends a session because of it.

`ettun --help` prints `Provider contract: session-traffic-v1` when this is
supported.

### Transport adapter contract

`ETTUN_TRANSPORT` is one executable name or path, not a shell command string.
The original local-only form preserves the legacy three-argument invocation:

1. the `VIA` value;
2. the complete comma-separated ET tunnel specification; and
3. the bounded remote bootstrap command, written for ET's typed delivery (see
   below).

Before using a custom adapter for a reverse route, ettun invokes
`ADAPTER --ettun-capabilities` with standard input redirected from `/dev/null`
and standard error discarded. The query must be noninteractive, exit zero, and
print at most 4096 bytes: one to 32 distinct capability tokens, one per line,
each matching `^[a-z][a-z0-9-]{0,63}$`. Any other output fails discovery, and
the reverse route is refused. An adapter which prints `connect-v2` is invoked
as:

```text
ADAPTER --ettun-connect-v2 VIA TUNNEL_SPEC REVERSE_SPEC REMOTE_COMMAND
```

`TUNNEL_SPEC` contains the ordinary ET mappings, including ettun's private
control mapping. `REVERSE_SPEC` contains the explicit reverse ET mapping. A
legacy adapter remains supported for local-only routes, but reverse routes fail
before connection unless `connect-v2` is declared.

The adapter must provide ET-compatible forwarding and remote-command behavior,
remain in the foreground for the connection's lifetime, preserve its exit
status, and leave standard input attached when it needs interactive
authentication. Like ettun's stock ET invocation, it should start the remote
login shell with `NO_TMUX=1` in its environment (see
[Remote login shells](#remote-login-shells)); with ET, pass
`--terminal-path 'env NO_TMUX=1 etterminal'`. The command is written for ET's
typed delivery: it ends with a backslash that escapes the `;` of the `; exit`
ET types after it on the same line, so deliver it the same way. Followed by a
bare newline, the backslash joins the next line instead, and fish rejects it
when it is run as a plain remote command. It inherits `ETTUN_RETRY_MARKER`,
the exact per-attempt marker that makes a remote bind collision retryable.
Arbitrary adapter errors are not retried, even when their text happens to
mention a collision. The one local exception is decided by the kernel rather
than adapter output: when the adapter fails before control attachment and a
fresh bind probe finds that ettun's generated local control port is now taken
by a socket other than a listener, and ettun never reached the adapter's
control listener, that attempt counts as a collision. A listener there is more
likely a forward the adapter left behind, so ettun names it and keeps the
adapter's status. Stock ET 7.0 does not exit when a forward fails (ET 7.1 does
when ssh_config sets `ExitOnForwardFailure yes`): it binds every address
`localhost` resolves to (normally both families) and keeps whichever succeeds,
so ettun connects to its control forward on `127.0.0.1` and then `::1`.
An adapter that exits 0 before control attachment also ends ettun, with the
status that the remote supervisor reported or else with status 69, because no
tunnel was ever ready.

A `connect-v2` adapter which cannot safely be invoked again without repeating
authentication or rebuilding private session state should also print
`single-invocation-v1`. If that adapter reports an authenticated random relay
collision, ettun exits with status 75 and asks the operator to restart instead
of invoking it a second time. Adapters which omit this capability retain the
bounded five-attempt collision retry when ettun sees the remote marker; an
ET-backed adapter, like stock ET, shows it only with a 7.1 client.

An orchestrator which has already authenticated that capability may pass
`ETTUN_TRANSPORT_SINGLE_INVOCATION_V1=1`, including for a local-only route whose
legacy adapter cannot safely receive a capability probe. The assertion only
narrows retry behavior; ettun removes it before invoking the adapter.

[`examples/transport-et-wrapper`](examples/transport-et-wrapper) is a complete,
tested ET-backed adapter. It is intentionally thin so authentication, signal
handling, retry classification, and remote lifecycle ownership remain with ET
and ettun instead of being reimplemented in the wrapper.

## Lifecycle and security model

Each launch generates a random token and distinct remote loopback ports for
data, the held control stream, and authenticated pre-attachment cleanup. A
reverse route adds a random ET transport port; the remote supervisor owns the
stable requested loopback listener and proxies it into that random transport
port. This lets authenticated replacement reclaim the stable listener without
depending on a stale ET session reconnecting first.

Standalone launches seed generated ports from the operating system random
source. A provider managing concurrent legs can assign each one a distinct
`ETTUN_REMOTE_PORT_SLOT_V1`; the 819 version-one slots partition all generated
data, control, stop, reverse-transport, and local-control candidates across the
five attempts. A slot's odd ports come first, because plain outgoing connections
on a Linux server normally use even ones (see below). The value is consumed by
the engine and is not inherited by a transport adapter. Collisions with
unrelated processes remain authenticated and fail or retry under the same
adapter policy. Among the local-control candidates ettun prefers the parity that
Linux leaves to bind(0): plain outgoing connections get ephemeral ports with the
parity of `ip_local_port_range`'s start (even by default) while any remain, so
an unrelated health check or similar connection practically never holds a
preferred candidate by the time the transport binds it.

A client that vanishes, for example in a reboot, leaves its session on the ET
server: a ready one until a later launch of the same tunnel replaces it, one
that was cut off during its login for minutes or longer. A launch that asks for
the same reverse transport port fails, and with ET 7.0 other sessions on the
server can end too. Launches with the same slot share their ports. With a slot
and a reverse route ettun therefore records in
`${XDG_STATE_HOME:-$HOME/.local/state}/ettun/ports.TUNNEL.SLOT` which of the
five attempts' ports the last ready session used, and which belong to sessions
that never got ready. It prefers the others, and then the ones used longest ago.
Without that directory it keeps no record.

On a host without `ss`, each `lsof` run can take a second or more, so a
start that forwards a local port lists every TCP socket with `lsof` once, at
the local-port check, and the first local-control choice reuses that list
instead of running `lsof` again; a reverse-only start keeps the per-port
checks. If the list cannot be parsed (a here-string needs a temporary file,
so a full `/tmp` can prevent it), ettun falls back to the per-port checks.
The bind probe still runs fresh for each candidate, a retry checks the
sockets afresh, and the checks after a transport failure never use the list.
The list can be arbitrarily old by the time the choice reads it. A new
127.0.0.1 listener, or a TIME-WAIT that blocks the bind, still fails the
bind probe, but a `::1` or wildcard listener, or an outgoing connection's
source port, that appears on the chosen candidate in between goes
unnoticed; on BSD and macOS the transport can then bind beside such a
listener. This is the same exposure as the interval between any check and
the transport's bind, only longer, and candidates spread across 49152-65535
make it unlikely; it is accepted rather than guarded.

The supervisor records private state beneath
`${XDG_CACHE_HOME:-$HOME/.cache}/ettun`, serializes replacement with `flock`,
and removes only state whose token and process ownership match. A supervisor
that accepted its stop request but still runs after five seconds is replaced
together with its relays. Random relay bind collisions retry with a fresh token
and port set, up to five attempts, except for an adapter declaring
`single-invocation-v1` as described above. The supervisor prints its collision
marker and also hands it to the next connection on the control port, because an
ET 7.0 client shows no remote output. A generated local control port taken
between ettun's probe and the transport's bind follows the same policy, staying
within any provider-assigned slot. A collision on the requested fixed reverse
port fails immediately and actionably, as does losing the requested fixed local
port, which is named in the error.

The full supervisor is never placed directly in ET's command argument. A small
bootstrap listener accepts a size-bounded payload over the private control
forward, verifies its exact SHA-256 digest and attempt token, and enforces a
deadline before decoding it. All user-controlled host and port values are
validated against narrow grammars. Target values are then interpolated only
into fixed positions in the generated supervisor, while transport values are
passed as argv; no unvalidated user text is evaluated as shell source. Runtime
directories and identity files are created with private modes.

These controls protect ettun's relay protocol and cleanup boundaries. ET still
owns transport encryption, server authentication, and access to the remote
account. A custom transport adapter is trusted code and receives the generated
bootstrap command.

## Development

Run the complete suite with:

```bash
test/run
```

The suites exercise signal and process-tree cleanup, interactive terminal
handoff, collision retry policy, generated remote shell, bootstrap bounds,
state permissions, and both default and custom transports. Python 3 is needed
by the pseudo-terminal and socket fixtures. When ShellCheck is installed, the
runner also lints every program listed in `.github/shellcheck-files.txt`.

See [`test/README.md`](test/README.md) for the test architecture and
[`bin/README.md`](bin/README.md) for the executable's ownership boundaries.

## License

MIT. See [`LICENSE`](LICENSE).
