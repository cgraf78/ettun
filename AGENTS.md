# AGENTS.md

## About

`ettun` is one self-contained Bash program (`bin/ettun`) that relays TCP over
Eternal Terminal. Its launcher, ET transport lifecycle, generated remote
supervisor, and cleanup protocol change together; `bin/README.md` explains
why they stay in one file. The README documents the public contract: usage,
configuration variables, and the adapter protocol.

## Layout

- `bin/ettun`: the command.
- `examples/transport-et-wrapper`: the tested reference `ETTUN_TRANSPORT`
  adapter.
- `install.sh`: generated; see below.
- `test/`: `run`, `install-test`, `ettun-{collision,custom,default}-test`,
  `ettun-fixture.sh` (sourced stubs), `lib/test.sh` (harness). See
  `test/README.md` for suite scope.

## Invariants

- User host and port values pass narrow validators; no user text is
  evaluated as shell. Targets are interpolated only into fixed positions of
  the generated supervisor; transport values are passed as argv.
- Fixtures use reserved example names (`gateway.example`,
  `service.internal`) and synthetic tokens.
- fwdports' `ettun` driver depends on this interface: it matches the
  `Usage: ettun VIA LOCAL_PORT TARGET TARGET_PORT`,
  `ettun VIA [--jump-host JUMP_HOST]`, and `Provider contract:
  remote-port-slot-v1` lines of `ettun --help`; it sets `ETTUN_TRANSPORT`,
  `ETTUN_REMOTE_PORT_SLOT_V1`, and `ETTUN_TRANSPORT_SINGLE_INVOCATION_V1`;
  and it queries its own transport adapter with the README's
  `ADAPTER --ettun-capabilities` protocol, requiring `connect-v2` for
  reverse routes. Keep all of these compatible. fwdports' stock-ET gate
  also pins the exact ET argv shape that `bin/ettun` builds, so a change to
  that argv needs a matching fwdports gate change landed first.
- On Bash 5 the local side waits with builtin naps: a timed read on fd 6,
  which the launcher opens on a private `nap.fifo` in its runtime directory.
  Nothing may write to fd 6 or that FIFO (a static check in
  `ettun-collision-test` enforces it). The adapter never inherits it, so on
  that path a caller's own fd 6 does not reach the adapter either. The
  launcher opens it after starting an attempt's tee drains, but a retry
  starts its drains while the previous attempt's fd 6 is still open, so
  they close it explicitly. Older Bashes and `ETTUN_INTERNAL_NAP=sleep` (a
  hidden test switch) keep the `sleep` fallback.
- Without `ss`, the local-port check takes one full-table
  `lsof -nP -iTCP -Fn` snapshot, and only that check and the first
  local-control-port choice read it, through `startup_port_has_owner`
  (called directly and from `control_port_in_use`). The launcher clears it
  right after that choice, so retries and the checks after a transport
  failure probe afresh. A parse that never ran (no here-string temporary
  file) leaves it unready, so the per-port checks run. The bind probe is
  never cached, and hosts with `ss` (working or not) never take one.
  `ETTUN_INTERNAL_PORT_SNAPSHOT=off` (a hidden test switch, which the
  fixture unsets) keeps the per-port `lsof` checks. `endpoints_own_port` is
  the only owner matcher. Static checks in `ettun-default-test` pin the
  single full-table argv, the matcher, the lookups' callers, and the
  snapshot's lifetime.
- The README names Bash 3.2 as the minimum, but CI hardly tests it: there is
  no `macos-bash32` job and the macOS leg runs Homebrew Bash. The second-INT
  loop in `ettun-collision-test` also runs `bin/ettun` with a Bash before 5.1
  (`/bin/bash` on macOS, or `ETTUN_TEST_OLD_BASH`), because `stop_transport`
  works differently there. It uses no terminal: with one, `bin/ettun` refuses
  stock macOS Bash 3.2. In a script, that Bash's `fg` and `wait` do not return
  when a job is stopped, so the handoff after login would hang. The terminal
  cases in the suites therefore fail under it. `/bin/bash test/run` runs only
  the runner under 3.2: the suites and `bin/ettun` find `bash` on PATH.

## Testing

- Local: `test/run`. It lints the inventory's `program` rows when
  `shellcheck` is installed (skipping silently otherwise), then runs the
  suites hard-coded in `test/run`, in order. A new suite must be added to
  that list or it never runs, locally or in CI. Never parallelize them:
  they own process groups, pseudo-terminals, and loopback listeners.
- CI: `ETTUN_SKIP_SHELLCHECK=1 test/run`, on the full shared matrix
  (Linux, macOS, Termux) for every PR.
- Slow host: `ETTUN_TEST_TIME_SCALE=3 test/run`.
- Needs `python3` for the pseudo-terminal and socket fixtures. With `ncat` or
  `socat` installed, the real loopback cases run; otherwise they report a
  skip.
- `ettun-collision-test` statically rejects literal deadlines in the test
  tree (`monotonic() + N`, `timeout=N`, `read -t N`, `SECONDS + N`, sleeps of
  0.5 s or more, counted polls) and any bare `wait`. Derive every
  wait from `ETTUN_TEST_WAIT_SECONDS` or `ETTUN_TEST_TIME_SCALE`, and reap
  background jobs with the fixture's `_reap`, which kills and reports a job
  that outlives the bound instead of stalling the suite.

## Test isolation

- Each `*-test` file loads `test/lib/clean-env.sh` as its first command. It
  starts the suite once more with listed variables only, a `HOME` below which
  nothing can exist, no live tmux or Herdr server and, on Linux, no way to
  become root. The file comes from `test-start/` of cgraf78/actions by
  `consumer-ci/sync.sh`; never edit the copy. A variable that the tests need
  belongs into `test/lib/clean-env.conf`. CI refuses a changed copy and a suite
  that does not load it first.
- No suite needs a real ET server; ET, relays, and process boundaries are
  stubbed by `ettun-fixture.sh`.
- `bin/ettun` writes a client identity under `XDG_STATE_HOME`, and its
  generated remote supervisor keeps relay state under `XDG_CACHE_HOME`. Run
  them in tests only with a scratch `HOME` and `XDG_STATE_HOME` (plus
  `XDG_CACHE_HOME` for supervisor cases), as the existing cases do.
- Temporary files stay under the guarded per-suite root from `lib/test.sh`.

## CI and generated files

- CI's ShellCheck job fails on any shell program missing from
  `.github/shellcheck-files.txt` (untracked files included) and on stale
  rows; local `test/run` does not detect this, and neither does the awk/xargs
  recipe in `test/README.md`. Before pushing, run
  `bash <actions@lock>/.github/actions/shellcheck-inventory/run.sh "$PWD" .github/shellcheck-files.txt`,
  where `<actions@lock>` is a cgraf78/actions checkout at the SHA in
  `.github/cgraf78-actions.lock`.
- `install.sh` is generated by cgraf78/actions checkout-installer and
  byte-checked by `actions-sync`; never edit it. Install logic lives in
  `support/install-checkout.sh`. After editing
  `scripts/checkout-installer.conf`, run `consumer-ci/sync.sh <this checkout>`
  from `<actions@lock>`.
- `.github/cgraf78-actions.lock` and every `uses: cgraf78/actions/...@sha`
  move together, only via `consumer-ci/sync.sh`.
- `retry-infrastructure.yml` keys on the workflow name `Tests`; don't rename it.

## Release

None; installs track `main`.
