# Implementation plan: perf hardening, Windows portability, Docker build, module ergonomics, security audit

Source design: `docs/design/perf-security-docker-design.md`. Each task below is scoped to
~2-5 minutes of focused work, independently testable/committable, in dependency order.

Toolchain invocation used in every verification step:
```
V=/home/user/.claude/jobs/759e3ff4/tmp/v-toolchain/v
$V -path "/home/user/Documents/projects|@vlib|@vmodules" test .
$V -path "/home/user/Documents/projects|@vlib|@vmodules" vet .
$V -path "/home/user/Documents/projects|@vlib|@vmodules" -shared .
```

---

## Area A — Docker build tooling

### A1. Add root `Dockerfile` (multi-stage, pinned V version)
- Files: `Dockerfile` (new)
- Spec: Create a multi-stage Dockerfile per the design doc:
  - `ARG V_VERSION=weekly.2026.27`
  - Stage `v-toolchain` (FROM `debian:bookworm-slim`): installs
    `git ca-certificates gcc make gcc-mingw-w64-x86-64 libgc-dev`, clones
    `https://github.com/vlang/v` at `--branch ${V_VERSION} --depth=1` into `/opt/v`, runs `make`,
    sets `ENV PATH="/opt/v:${PATH}"`.
  - Stage `test` (FROM `v-toolchain`): `WORKDIR /src`, `COPY . .`, `RUN v test .`, `RUN v vet .`.
  - Stage `build` (FROM `v-toolchain`): `WORKDIR /src`, `COPY . .`, builds
    `/out/yamux_linux.so` via `v -shared -o /out/yamux_linux.so .` and
    `/out/yamux_windows.dll` via `v -os windows -shared -o /out/yamux_windows.dll .`.
  - Stage `artifacts` (FROM `scratch`): `COPY --from=build /out /`.
  - Add a `# syntax=docker/dockerfile:1.7` pragma line at the top.
- Verification: `sudo docker build --target test .` completes with exit code 0 (runs `v test .`
  and `v vet .` inside the container). No local `v` invocation needed for this task.

### A2. Add `docker-build`/`docker-test`/`docker-vet` Makefile targets
- Files: `Makefile`
- Spec: Append, without touching existing `test/vet/fmt/build` targets:
  ```make
  DOCKER_IMAGE ?= vlang-yamux-builder
  V_VERSION    ?= weekly.2026.27

  .PHONY: docker-build docker-test docker-vet

  docker-test:
  	docker build --build-arg V_VERSION=$(V_VERSION) --target test .

  docker-vet: docker-test

  docker-build:
  	docker build --build-arg V_VERSION=$(V_VERSION) \
  		--target artifacts -o type=local,dest=./dist .
  ```
  Also update the `.PHONY:` line at the top of the Makefile to include the three new target
  names alongside the existing ones.
- Verification: `make -n docker-test`, `make -n docker-build`, `make -n docker-vet` (dry-run,
  confirms Makefile syntax parses); then `sudo make docker-test` actually runs the container
  build and passes.

### A3. Document the Docker targets and version-bump procedure in README
- Files: `README.md`
- Spec: In the `## Development` section, add lines documenting the new targets:
  ```
  make docker-test   # builds a pinned-V-version container and runs `v test .` + `v vet .` inside it
  make docker-build  # builds linux + windows artifacts into ./dist via the pinned toolchain
  ```
  Add one sentence: "To bump the pinned V compiler, change `V_VERSION` in the `Dockerfile`
  default `ARG` and the Makefile's `V_VERSION` variable together, then rerun `make docker-test`
  before committing the bump on its own."
- Verification: Manual read-through; no build step. `v vet .` is unaffected (README is not V
  source).

---

## Area B — Windows/Linux portability fix (recv_loop bounded timeout)

### B1. Add `session_recv_poll` constant and classify timeout errors
- Files: `session.v`
- Spec: Near `session_wait_poll` (top of `session.v`), add:
  ```v
  // session_recv_poll bounds how long recv_loop blocks in a single conn.read()
  // before re-checking is_closed(). Replaces an indefinite read timeout so
  // session teardown does not depend on another thread's conn.close() ever
  // unblocking a pending recv() — a real gap on Windows (see AGENTS.md /
  // README portability notes): Winsock's closesocket() does not reliably
  // interrupt a concurrent blocking recv() the way POSIX close() usually
  // does in practice.
  const session_recv_poll = 200 * time.millisecond
  ```
  Add a small private helper (next to `go_away_code_for`, or directly above `recv_loop`):
  ```v
  // is_read_timeout_err reports whether err is net's read-timeout error
  // (as opposed to a genuine connection failure), so recv_loop's poll loop
  // can distinguish "keep polling" from "the connection actually died."
  fn is_read_timeout_err(err IError) bool {
  	return err.code() == net.err_timed_out_code
  }
  ```
- Verification: `$V ... vet .` (no logic wired up yet, just new const/fn; confirm it compiles
  with `$V ... -shared .`).

### B2. Wire the bounded timeout into `new_session` and `recv_loop`
- Files: `session.v`
- Spec:
  1. In `new_session`, replace:
     ```v
     c.set_read_timeout(net.infinite_timeout)
     ```
     with:
     ```v
     c.set_read_timeout(session_recv_poll)
     ```
     Update the adjacent comment (currently says "Reads block indefinitely...") to explain the
     bounded-poll rationale instead.
  2. In `read_exact`, when `s.conn.read()` returns an error, distinguish a timeout from a real
     failure so the *caller* (recv_loop) can decide to retry vs. fail. Change `read_exact`'s
     signature/behavior minimally: keep it `!`-returning, but do **not** call `s.fail(err)` from
     inside `read_exact` for a timeout — only propagate. Concretely:
     ```v
     fn (mut s Session) read_exact(mut buf []u8) ! {
     	mut off := 0
     	for off < buf.len {
     		mut chunk := unsafe { buf[off..] }
     		n := s.conn.read(mut chunk) or {
     			if is_read_timeout_err(err) {
     				return err
     			}
     			s.fail(err)
     			return err
     		}
     		if n == 0 {
     			s.fail(error_session_shutdown)
     			return error_session_shutdown
     		}
     		off += n
     	}
     }
     ```
  3. In `recv_loop`, change the first line from:
     ```v
     s.read_exact(mut s.recv_scratch) or { return }
     ```
     to:
     ```v
     s.read_exact(mut s.recv_scratch) or {
     	if is_read_timeout_err(err) {
     		if s.is_closed() {
     			return
     		}
     		continue
     	}
     	return
     }
     ```
  Note: `read_exact` is also called mid-frame (header already read, now reading payload via
  `discard_payload`/`handle_data`). A timeout mid-frame there is a real desync risk (partial
  frame body) — leave those call sites' behavior as "propagate the error and let the caller's
  existing `or { s.fail(err); return }` tear the session down"; only the *first* read of a new
  frame header (top of `recv_loop`) should tolerate-and-retry a timeout. Confirm no other
  `read_exact` call site needs the retry-on-timeout treatment (it doesn't — mid-frame timeouts
  should still fail the session, since a peer that stalls mid-frame is functionally the same
  problem `stream_read_timeout`/keepalive already exist to catch at a higher level).
- Verification: `$V ... test .` (existing suite must still pass — this must not change observed
  behavior on Linux other than a bounded internal poll cadence); `$V ... -shared .`.

### B3. Add a regression test: close() racing a blocked recv_loop read
- Files: `session_test.v`
- Spec: Add a new test function, e.g. `fn test_session_close_unblocks_recv_loop_reader()`,
  using an in-process pipe/loopback TCP pair (mirror the existing test setup pattern already
  used elsewhere in `session_test.v` for `client()`/`server()`). Structure:
  1. Set up a connected client/server session pair.
  2. Do not send any frames after setup (so the server's `recv_loop` is sitting in its
     `conn.read()` with nothing arriving).
  3. From the test goroutine/thread, call `server_session.close()!`.
  4. Assert `server_session.is_closed()` becomes true within a short bound (e.g. poll up to
     `2 * session_recv_poll` i.e. ~400ms, failing the test if it's not closed by then) — this is
     the actual regression check: recv_loop's reader must have observed `is_closed()` and
     returned, not remained parked in an infinite read forever.
- Verification: `$V -path "..." test .` — run this test specifically:
  `$V -path "..." test session_test.v` and confirm the new test passes and completes quickly
  (well under a global test timeout), not just "eventually."

### B4. Cross-compile smoke check for Windows target
- Files: none (verification-only task; no source changes)
- Spec: No code change. Confirm the library still cross-compiles for Windows after B1/B2.
- Verification: `timeout 120 $V -path "/home/user/Documents/projects|@vlib|@vmodules" -os windows -shared .`
  must succeed (exit 0). If the pinned toolchain lacks a mingw cross-linker locally, run this
  check instead via the Docker `build` stage from A1 (`sudo docker build --target build .`),
  which installs `gcc-mingw-w64-x86-64`.

---

## Area C — Performance (buffer reuse, optional atomic counter)

### C1. Hoist `discard_payload`'s scratch buffer onto `Session`
- Files: `session.v`
- Spec:
  1. Add a new field to the `Session` struct (next to `recv_scratch`):
     ```v
     // discard_scratch is a reusable chunk buffer for discard_payload, avoiding
     // a fresh 4096-byte allocation on every discarded/oversized/reset Data
     // frame. Safe to reuse without a lock: only ever touched by the single
     // reader thread (recv_loop), same as recv_scratch.
     discard_scratch []u8 = []u8{len: 4096}
     ```
  2. In `discard_payload`, replace:
     ```v
     mut buf := []u8{len: 4096}
     ```
     with:
     ```v
     mut buf := s.discard_scratch
     ```
     (keep the rest of the function body unchanged — chunk slicing already operates on `buf`).
- Verification: `$V ... test .` (all existing tests, especially any exercising oversized/reset/
  unknown-stream Data frames, must still pass); `$V ... -shared .`.

### C2. Confirm no correctness regression from buffer reuse via targeted test
- Files: `session_test.v`
- Spec: If not already covered, add/confirm a test that sends two consecutive Data frames that
  each hit a `discard_payload` path (e.g. two RST-flagged Data frames with payload, back to
  back, for two different unknown stream ids) and asserts both are correctly drained (i.e. a
  subsequent legitimate frame parses correctly afterward, proving no stale bytes leaked between
  reuses of `discard_scratch`). Name it e.g. `test_discard_payload_reuse_does_not_leak_state`.
- Verification: `$V -path "..." test .` — new test passes.

### C3. (Optional, profile-gated) Document — do not yet implement — the atomic `next_stream_id` candidate
- Files: `session.v` (comment-only)
- Spec: Add a doc comment above `next_stream_id()` recording the decision explicitly, so it's
  not silently forgotten or later "fixed" by someone unaware of the tradeoff:
  ```v
  // next_stream_id is a pure fetch-and-add guarded by id_mu. It is a
  // candidate for sync.atomic if profiling on the pinned V toolchain shows
  // contention here; deliberately left as a mutex today (uncontended-mutex
  // cost is low, and this keeps the change surface minimal for this pass).
  // Do not apply the same treatment to Stream's window counters (stream.v):
  // those are read/written alongside other fields under the same lock, so
  // splitting them into atomics would not reduce critical-section count.
  ```
- Verification: `$V ... vet .` (comment-only change, must still compile/vet clean).

---

## Area D — Module ergonomics

### D1. Add `is_go_away` / `is_timeout` public helpers
- Files: `errors.v`
- Spec: Add two new exported functions at the end of the file:
  ```v
  // is_go_away reports whether err is (or wraps the same cause as) the
  // error a session's close_error() carries after receiving a peer GoAway
  // frame, letting callers branch on "peer said goodbye" without comparing
  // .msg() strings themselves.
  pub fn is_go_away(err IError) bool {
  	return err.msg() == error_go_away.msg()
  }

  // is_timeout reports whether err is (or wraps the same cause as) a
  // yamux-level timeout — a stream read/write timeout (error_timeout) or a
  // keepalive timeout (error_keepalive_timeout) — so callers can
  // distinguish "operation timed out" from other failure causes without
  // comparing .msg() strings themselves.
  pub fn is_timeout(err IError) bool {
  	return err.msg() == error_timeout.msg() || err.msg() == error_keepalive_timeout.msg()
  }
  ```
- Verification: Add a small unit test in a new/existing `errors_test.v` (or `session_test.v` if
  no `errors_test.v` exists) asserting `is_go_away(error_go_away) == true`,
  `is_go_away(error_stream_reset) == false`, `is_timeout(error_timeout) == true`,
  `is_timeout(error_keepalive_timeout) == true`, `is_timeout(error_stream_reset) == false`.
  Run `$V -path "..." test .`.

### D2. Document write-timeout/read-timeout stall interaction in `config.v`
- Files: `config.v`
- Spec: Extend the existing doc comments on `stream_read_timeout` and `stream_write_timeout`
  fields with an explicit cross-reference, e.g. append to `stream_read_timeout`'s comment:
  ```v
  // Note: a peer whose own *write* stalls (e.g. it stops reading and its
  // TCP receive buffer fills) does not by itself unblock a local read() —
  // if you want reads to fail fast when the peer goes quiet, set this to a
  // non-zero value rather than relying solely on connection_write_timeout
  // or keepalive_timeout (mirrors a real-world default-config footgun
  // raised, then withdrawn as "not quite a vuln," in Go's GO-2025-3408 for
  // hashicorp/yamux). Recommended for production: a non-zero override here.
  ```
- Verification: `$V ... vet .` (doc-comment only, must still compile clean).

### D3. Add README section: no-auth/no-encryption trust model
- Files: `README.md`
- Spec: Add a new `## Security model` section (after "Config knobs", before "Scaling pattern"):
  ```markdown
  ## Security model

  Like upstream hashicorp/yamux, this library performs **no authentication and no
  encryption** of its own. Once a `Session` is established over a `net.TcpConn`, every frame
  arriving on that connection is trusted. If you need confidentiality, integrity, or peer
  authentication, wrap the underlying connection in TLS (or authenticate it some other way)
  *before* calling `yamux.client()`/`yamux.server()` on it.
  ```
- Verification: Manual read-through; no build impact.

### D4. Add README "Install" note documenting the vmodules symlink pattern
- Files: `README.md`
- Spec: In the existing `## Install / import` section, add a concrete example right after the
  prose:
  ```markdown
  Concretely, one common way to make `import yamux` resolve during local development is a
  symlink into V's module path:

  ```sh
  ln -s /path/to/vlang-yamux ~/.vmodules/yamux
  ```

  For a versioned dependency instead, add this repository to your project's `v.mod`
  `dependencies` list per V's usual module-dependency mechanism.
  ```
- Verification: Manual read-through; no build impact.

### D5. Update Public API surface list in README with the new helpers
- Files: `README.md`
- Spec: In the "Public API surface" bullet list, add one line:
  ```
  - `yamux.is_go_away(err IError) bool`, `yamux.is_timeout(err IError) bool` — helpers for
    branching on `Session.close_error()`'s cause without string-comparing `.msg()`
  ```
- Verification: Manual read-through; `$V ... test .` still green (confirms D1's helpers this
  text documents actually exist and compile).

---

## Area E — Mandatory independent security audit (must run near end, per constraint #6)

### E1. Run the audit checklist and record findings (no code changes yet)
- Files: none (produces findings only — feed into E2+ tasks below)
- Spec: Using a fresh reading of `session.v`/`stream.v`/`frame.v`/`config.v`/`errors.v` as they
  stand *after* Areas A-D are applied, execute the 8-item checklist from
  `docs/design/perf-security-docker-design.md` section E verbatim:
  1. Unbounded total concurrent (already-accepted) stream count.
  2. Single duplicate-SYN frame kills the entire session — proportionality check.
  3. Re-verify every `int(...)`-cast site (discard_payload call sites, on_window_update delta
     overflow guard, GoAway length-as-error-code field).
  4. recv_buf growth bound vs. pathological `max_stream_window_size` config.
  5. Ping table growth (confirm peer-initiated pings never insert into `s.pings`).
  6. Lock-ordering / concurrent-close races (close() + incoming-GoAway + fail() race).
  7. Unauthenticated peer trust model documented (should already be satisfied by D3).
  8. New recv_loop timeout-classification logic (from Area B) cannot mask a truly dead peer
     from keepalive detection.
  Produce a short written finding per item: confirmed-safe / needs-fix, with a severity
  (critical/high/medium/low/informational) for each "needs-fix" item.
- Verification: This task's own output IS the verification artifact — a findings list. No
  command to run; downstream tasks E2+ are gated on what this task finds. Per constraint #6,
  any item rated critical/high must be turned into a fix task before the pipeline is
  considered done.

### E2. Fix: enforce `Config.max_streams` cap on total concurrent accepted streams
- Files: `config.v`, `session.v`, `errors.v`
- Spec (expected fix for checklist item 1, treat as required unless E1 finds a mitigating
  factor not visible from the current source read):
  1. `config.v`: add a new field to `Config`:
     ```v
     // max_streams caps the total number of concurrently open streams (both
     // locally-opened and peer-accepted) a session will allow. Distinct from
     // accept_backlog, which bounds only the pending-accept queue depth. Once
     // hit, new inbound SYNs are rejected with an RST instead of being
     // registered, and open_stream() returns an error rather than opening a
     // new one. Zero disables the cap (unbounded — not recommended for
     // Internet-facing peers).
     max_streams int = 4096
     ```
     Add validation in `validate_config`: reject `cfg.max_streams < 0`.
  2. `errors.v`: add `pub const error_too_many_streams = error('yamux: too many concurrent streams')`.
  3. `session.v`: in `open_stream()`, before creating the new stream, check
     `s.streams_mu`-guarded `s.streams.len >= s.cfg.max_streams` (when `cfg.max_streams > 0`) and
     return `error_too_many_streams` if so. In `get_or_create_stream()`, add the same cap check
     right before the `mut st := new_stream(hdr.stream_id, s)` insertion (still under
     `streams_mu`, alongside the existing `is_closed()` re-check) — if at cap, unlock and RST the
     SYN (same `select`/`else` RST-path pattern already used for a full `accept_ch`) rather than
     inserting.
- Verification: New test in `session_test.v`, e.g. `test_max_streams_rejects_new_stream_over_cap`:
  set `cfg.max_streams = 1`, open one stream successfully, assert a second `open_stream()` call
  returns `error_too_many_streams` (or that a peer SYN for a second stream id gets RST'd, mirrored
  from the server side). Run `$V -path "..." test .`.

### E3. Fix: bound single-duplicate-SYN blast radius (RST offending stream, don't kill session)
- Files: `session.v`
- Spec (expected fix for checklist item 2, treat as required unless E1 finds this already
  acceptable — document the reasoning either way): In `get_or_create_stream`, the branch:
  ```v
  if existing := s.get_stream(hdr.stream_id) {
  	if hdr.has_flag(flag_syn) {
  		return error_duplicate_stream
  	}
  	return existing
  }
  ```
  currently propagates `error_duplicate_stream` up through `handle_data`/`handle_window_update`
  into `recv_loop`'s `or { s.fail(err); return }`, tearing down the whole session for one
  malformed frame. Change this call site (only for the duplicate-SYN case specifically, not
  other protocol errors) to instead: send an RST WindowUpdate for `hdr.stream_id` and return
  `unsafe { nil }` (the existing "ignore this frame" sentinel already handled by
  `handle_data`/`handle_window_update` callers), rather than propagating an error that fails the
  session. Add a one-line comment explaining this is deliberately non-fatal (a single malformed
  SYN from a buggy/malicious peer should not be a whole-session DoS lever), distinguishing it
  from genuinely fatal frame types that legitimately still call `s.fail()`.
- Verification: New test in `session_test.v`, e.g.
  `test_duplicate_syn_does_not_kill_session`: open a stream, then craft/send a raw duplicate-SYN
  frame for the same stream id from the test's fake peer side, then assert (a) the session is
  still `!is_closed()` afterward, and (b) a subsequent legitimate new stream can still be opened
  successfully. Run `$V -path "..." test .`.

### E4. Re-verify `int(...)` cast sites beyond `max_safe_frame_length` (fix or confirm-safe)
- Files: `session.v`, `stream.v` (comment/assert additions; code fix only if a real gap is found)
- Spec: Walk each site named in checklist item 3:
  - `discard_payload`'s `int(remaining)` (session.v) — confirm every call site
    (`handle_data`'s unknown-stream branch, reset branch, recv-window-exceeded branch) only ever
    passes an `hdr.length` that was already checked against `max_safe_frame_length` earlier in
    `handle_data` before any `discard_payload` call is reached. If any call site is found to
    call `discard_payload` with an unchecked `hdr.length`, add the same
    `if hdr.length > max_safe_frame_length { return error_recv_window_exceeded }` guard at the
    top of `handle_data` (single guard already covers all branches below it, per current code —
    confirm this via re-reading, don't just assume) so it is structurally impossible to reach any
    branch with an unchecked length.
  - `on_window_update` in `stream.v`: confirm the `max_u32 - st.send_window` overflow guard
    (stream.v:155-172) is checked as `delta > max_u32 - st.send_window` (not
    `st.send_window + delta > max_u32`, which itself overflows) — fix the comparison form if it
    is not already written the overflow-safe way.
  - `go_away_code_for`/`handle_session_frame`: confirm no downstream code casts GoAway's
    `length`-as-error-code field to a narrower type or uses it in pointer/size arithmetic;
    document (comment) that it's treated purely as an opaque `u32` tag today.
- Verification: `$V -path "..." vet .` and `$V -path "..." test .` after any fix; if a fix to
  the overflow-check comparison form is made, add/confirm a targeted test in `stream_test.v`
  (e.g. `test_window_update_delta_at_max_u32_does_not_overflow`) sending a WindowUpdate delta of
  exactly `max_u32` against a nonzero `send_window` and asserting it's rejected with
  `error_send_window_overflow` rather than wrapping.

### E5. Re-verify recv_buf growth bound under pathological `max_stream_window_size`
- Files: none expected (verification task); `README.md` if a documentation caveat is warranted
- Spec: Confirm `on_data` in `stream.v` caps `recv_buf` growth strictly by the peer-granted
  window (already true per design doc's reading) and that `validate_config` does not allow
  `max_stream_window_size` to be set to an absurd value without at least a sanity ceiling. If
  `config.v`'s `validate_config` has no upper bound on `max_stream_window_size`, add a README
  note (in the Config knobs table's `max_stream_window_size` row) warning that this value,
  multiplied by `max_streams` (from E2), bounds a session's worst-case buffered memory, and
  operators should size it accordingly — informational/documentation fix only, since an
  explicit numeric ceiling would be an arbitrary API constraint the design doc does not call for.
- Verification: Manual re-read of `stream.v`'s `on_data`; `$V ... test .` remains green (no code
  changed unless E1 surfaces an actual bug here, in which case treat it as a new sub-task
  following this same file/spec/verify structure).

### E6. Re-verify ping-table growth and lock-ordering close races (confirm-only, fix if needed)
- Files: none expected (verification task); `session.v` only if E1 finds an actual bug
- Spec: Confirm checklist items 5 and 6:
  - `handle_ping`'s SYN branch replies immediately without inserting into `s.pings` (re-read
    session.v's `handle_ping`) — confirm still true after all Area B/C/E changes land.
  - Attempt to reason through / write a stress test that calls `session.close()` concurrently
    with an incoming GoAway and a simulated `fail()` trigger (e.g. force a read error) to confirm
    `state_mu`'s `if s.closed { return }` early-out in `close_with`/`fail` prevents a
    double-`reset_all_streams()` call or a double-write-after-close. If a race is found, fix it
    minimally (tighten the guard) and add a regression test; if not, note "confirmed safe" — no
    code change needed.
- Verification: If a stress test is added (e.g. `test_concurrent_close_paths_do_not_double_teardown`
  in `session_test.v`), run it repeatedly to catch flakiness:
  `for i in 1 2 3 4 5; do $V -path "..." test session_test.v || break; done`.

### E7. Confirm Area B's timeout-classification logic doesn't mask a dead peer from keepalive
- Files: none expected (verification task)
- Spec: Confirm checklist item 8: re-read `keepalive_loop` (session.v) and confirm it operates
  independently of `recv_loop`'s read-timeout poll cadence (separate goroutine/thread, separate
  timer, uses `send_frame`/ping round-trip, not gated on `recv_loop`'s timeout branch at all) —
  i.e. a peer that goes silent still gets detected and reaped via `keepalive_timeout` regardless
  of how often `recv_loop` polls `is_closed()`. This should already be true by construction
  since Area B only changed `read_exact`'s timeout-vs-fail classification, not
  `keepalive_loop` itself — confirm via re-read, not by inspection assumption.
- Verification: Existing keepalive test(s) in `session_test.v` (if present) still pass after
  Area B lands: `$V -path "..." test .`. If no existing keepalive-timeout test exists, add one
  asserting a session with `enable_keepalive: true` and a short `keepalive_timeout` is closed
  with `error_keepalive_timeout` when the peer stops responding to pings.

---

## Final integration and sign-off

### F1. Full verification sweep per AGENTS.md order
- Files: none
- Spec: Run the mandated verification order from AGENTS.md, in order, after all of Areas A-E
  are applied:
  1. `$V -path "/home/user/Documents/projects|@vlib|@vmodules" test .`
  2. Run `examples/echo/server.v` and `examples/echo/client.v` as two separate processes (per
     the header comments in those files) and confirm an echoed byte round-trip completes.
  3. `$V -path "/home/user/Documents/projects|@vlib|@vmodules" vet .`
  Also run the Docker-based equivalents (`make docker-test`) and the Windows cross-compile
  smoke check (`-os windows -shared .` or the Docker `build` stage) as a final cross-platform
  confirmation.
- Verification: All of the above exit 0 / produce the expected echoed output with no hangs
  (wrap each in `timeout <N>` per AGENTS.md's "Don't block indefinitely" rule).

### F2. Update `docs/` memory / README changelog note (optional but recommended)
- Files: `README.md`
- Spec: Bump the "Status" line at the top of the README from "v1 proof-of-concept" wording to
  note the additions from this pass, e.g. append one sentence: "This pass added Docker-based
  build tooling, a Windows-portability fix to the session reader loop, buffer-reuse and
  concurrent-stream-count hardening, and a fresh independent security audit — see
  `docs/design/perf-security-docker-design.md` for details." Keep it short per AGENTS.md's
  token-efficiency guidance (this is README, not AGENTS.md, so more latitude, but still terse).
- Verification: Manual read-through only.
