# Design: Performance hardening, Windows portability, Docker build tooling, module ergonomics, and security audit scope

Status: proposed (design synthesis for branch `improve/perf-security-docker`)
Author: design-synthesis agent
Date: 2026-07-06

## 0. Grounding: current state actually read from source

- `session.v` (651 lines): single reader thread (`recv_loop`, spawned once in
  `new_session`), optional `keepalive_loop` thread (also one per session, bounded
  100ms-poll loop). Writers serialize through `write_mu`; state through `state_mu`;
  stream table through `streams_mu`; ping table through `pings_mu`. Already has
  reusable `send_scratch`/`recv_scratch` buffers, `max_safe_frame_length` overflow
  guard, `discard_payload` chunked draining, GoAway cause classification
  (`go_away_code_for` / `go_away_code_for_close`), per-stream read/write timeouts,
  a `close_error()` accessor. This is the "prior review pass" state — it is good
  and is the baseline, not something to redo.
- `stream.v` (341 lines): per-stream `sync.Mutex`, cap-1 doorbell channels
  (`read_notify`/`write_notify`) plus a 100ms poll backstop
  (`stream_wait_poll`), `recv_buf` with a read-cursor (`recv_off`) that only
  compacts past half-full rather than copying every `read()` call, half-window
  WindowUpdate ack batching, `max_frame_payload` = 64KiB chunking on write.
- `config.v` (84 lines): `accept_backlog` bounds *pending-accept* depth only
  (not total concurrent streams); no `max_streams`-style knob exists today.
- `frame.v` (122 lines): fixed 12-byte big-endian header, `encode_into` avoids
  a fresh allocation per frame already.
- `Makefile`: only `test`/`vet`/`fmt`/`build` (native, no Docker, no Windows
  target, no version pin of any kind).
- `v.mod`: module `yamux`, zero dependencies — good, nothing to lock.
- No `$if windows`/`$if linux` anywhere in the module; no `C.` calls; only
  `net`, `sync`, `time` imported by the library core. `examples/echo` uses
  `os.args`, which is portable.
- No existing Dockerfile.

This confirms the researchers' shared conclusion: the architecture (single
reader thread per session, no thread-per-stream) is already correct and
should be preserved and extended, not redesigned. Work here is targeted
hardening + tooling, not a rewrite.

---

## A. Docker build option for the Makefile

### Decision

Add a **pinned-version, multi-stage `Dockerfile`** at the repo root plus
additive `docker-build` / `docker-test` / `docker-vet` Makefile targets,
leaving the existing native targets untouched.

### Why (research-grounded)

- The official `vlang/docker` project publishes `thevlang/vlang` images
  tagged by OS base (`alpine`, `ubuntu-build`, ...), not by V version — so
  relying on the tag alone does not pin the compiler. The pattern used by
  real downstream consumers (e.g. `vlang/vsl`'s `docker/vsl-clone-and-build.sh`)
  is: use an official image as the OS base, then `git clone` V pinned to an
  explicit tag/commit and build it inside, rather than trusting a floating
  Docker Hub tag to mean a fixed V version.
- V has first-class, tool-free cross-compilation (`v -os windows file.v`,
  `docs.vlang.io/cross-compilation.html`); the only extra requirement for
  Linux→Windows is a C cross-toolchain (`gcc-mingw-w64`), which is V's own
  required C backend, not a new external-language dependency — this does
  not violate constraint #4. Upstream `vlang/v` itself ships
  `Dockerfile.cross` using exactly this mingw-w64 + `-os windows` recipe,
  confirming it's the sanctioned approach, not something bespoke.
- General 2025/2026 Docker-reproducibility guidance converges on: pin the
  base image (tag, and ideally digest), pin the toolchain to an exact
  commit/tag (not `master`), and treat pin bumps as a deliberate, reviewed
  change. Applied here: a `V_VERSION` build-arg defaults to a specific
  vlang/v tag, overridable but never silently drifting.

### Concrete design

`Dockerfile` (repo root):

```dockerfile
# syntax=docker/dockerfile:1.7
ARG V_VERSION=weekly.2026.27

FROM debian:bookworm-slim AS v-toolchain
ARG V_VERSION
RUN apt-get update && apt-get install -y --no-install-recommends \
      git ca-certificates gcc make gcc-mingw-w64-x86-64 libgc-dev \
    && rm -rf /var/lib/apt/lists/*
RUN git clone --depth=1 --branch ${V_VERSION} https://github.com/vlang/v /opt/v \
    && cd /opt/v && make
ENV PATH="/opt/v:${PATH}"

FROM v-toolchain AS test
WORKDIR /src
COPY . .
RUN v test .
RUN v vet .

FROM v-toolchain AS build
WORKDIR /src
COPY . .
RUN mkdir -p /out \
    && v -shared -o /out/yamux_linux.so . \
    && v -os windows -shared -o /out/yamux_windows.dll .

FROM scratch AS artifacts
COPY --from=build /out /
```

Makefile additions (additive only — existing `test/vet/fmt/build` unchanged):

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

Notes:
- `V_VERSION` pin is a real vlang/v tag chosen and bumped deliberately;
  document the bump procedure in the Makefile comment (bump tag, rerun
  `docker-test`/`docker-build`, commit the Dockerfile change alone).
- The Dockerfile lives at repo root and is never imported by `import
  yamux` — it has zero effect on the module's importability/no-side-effects
  contract (constraint #5, "Don't introduce a CLI/server entrypoint into
  the library package").
- `docker-build` produces artifacts only (`-o type=local`), it does not run
  a long-lived container — keeps with "library, not a service."
- This satisfies hard constraint #1 exactly: a Docker-based build target
  alongside existing native ones, using a pinned toolchain.

---

## B. Windows/Linux portability fixes

### Decision

No blanket `$if windows` wrapping of working code (confirmed portable by
grep: zero POSIX-only calls in `session.v`/`stream.v`/`frame.v`/`config.v`
today). One concrete, real gap found by reading the code, to be fixed;
everything else is CI verification, not source rewriting.

### The one real gap: `recv_loop`'s infinite read timeout + cross-thread close

`session.v:83` sets `c.set_read_timeout(net.infinite_timeout)` and
`recv_loop` (session.v:353) blocks in `s.conn.read()` inside `read_exact`
forever, relying on some *other* thread's `s.conn.close()` (from
`write_frame_raw`, called by `fail()`/`close_with()`) to unblock it.

Research finding (Microsoft's own documented Winsock semantics): on
Windows, `closesocket()` on a handle that another thread is blocked on in
`recv()`/`select()` does **not** reliably unblock that thread the way a
Linux `close()` on an fd usually does in practice — Microsoft explicitly
warns the handle "may immediately be reused by the system" once
`closesocket` is issued, and recommends `shutdown()` before `closesocket()`
specifically to avoid this race. V's current toolchain (0.4.8) does not
expose a `shutdown()`-equivalent on `net.TcpConn`, only `close()`. This
means the existing "close from another thread to unblock the reader" idiom
— which already appears elsewhere in this codebase's *own* design notes
(`stream.v:15-22` explicitly documents avoiding reliance on cross-thread
channel-close semantics for the very same class of problem, i.e. the
project itself already recognizes this pattern as unreliable and designed
around it for streams) — is a real, undocumented risk specifically for
`recv_loop` on Windows.

### Fix

Replace the reader thread's infinite read timeout with a finite, bounded
one, and poll `is_closed()` between reads — the same bounded-poll pattern
already used by `accept_stream()`, `keepalive_loop()`, `Stream.read()`, and
`Stream.write()` in this codebase. This is a consistency fix, not a new
pattern:

```v
// session.v — new_session()
c.set_read_timeout(session_recv_poll)   // e.g. 200ms, instead of net.infinite_timeout
```

```v
// recv_loop, adapted:
fn (mut s Session) recv_loop() {
	for {
		if s.is_closed() {
			return
		}
		s.read_exact(mut s.recv_scratch) or {
			// distinguish "timed out, keep polling" from "real I/O error"
			if is_timeout_err(err) {
				continue
			}
			return
		}
		... // unchanged dispatch
	}
}
```

`read_exact`/`s.conn.read()` errors on a read-timeout need to be
distinguishable from a genuine connection failure so the loop doesn't
`fail()` the session on every poll timeout — V's `net` module returns a
distinct error for this (verify exact error value/type against the pinned
toolchain during implementation; fall back to matching on the error
message if no typed error is exposed, mirroring how `go_away_code_for`
already does string-based classification elsewhere in this codebase).

This removes the reliance on `conn.close()` from another thread ever
unblocking a pending `recv()`/`select()` call — the actual portability gap
— while keeping the single-reader-thread model fully intact (no new
threads, just a shorter timeout value already used as a pattern elsewhere).

### Everything else: verification, not rewriting

- Add a Windows leg to whatever CI/verification is run (at minimum,
  `v -os windows -shared .` build parity, and ideally `v -os windows test .`
  if the toolchain supports cross-running tests, otherwise document that
  Windows test execution requires the Docker Windows-artifact target run
  under an actual Windows host/CI runner).
- Add a manual/CI regression case that specifically exercises
  `session.close()` racing a blocked `recv_loop` read, per AGENTS.md's
  "minimal example over a real connection" verification step — this is the
  regression test for the fix above.
- Document (README/AGENTS.md, not code comments only) that the module
  performs no OS-specific socket tuning and relies entirely on
  `net.TcpConn`'s cross-platform abstraction; any future direct socket
  tuning must follow the established V community pattern of
  `$if windows { ioctlsocket(...) } $else { fcntl(...) }` rather than
  assuming POSIX.

---

## C. Performance improvements (no thread-per-stream)

Architecture is validated by cross-implementation comparison (Go
hashicorp/yamux, Rust libp2p/rust-yamux, tokio-yamux all converge on single
reader loop + shared per-stream buffers, not task-per-stream) and is a
stronger argument in V specifically, since V's `go`/`spawn` compiles to real
OS threads (pthreads on POSIX, native Windows threads), unlike goroutines
or tokio tasks — so avoiding thread-per-stream/connection matters more here
than in the reference implementations. **No change to the threading model.**

Concrete, additive perf work, in priority order:

1. **Bounded read timeout for `recv_loop` (item B above)** doubles as a
   perf-relevant change: it replaces an indefinite blocking `select()`
   with a short-poll one, which is a small, deliberate latency/CPU
   trade-off (bounded by the same poll cadence already used elsewhere,
   ~100-200ms) in exchange for portability and faster session teardown
   detection. Keep the poll interval a named constant so it can be tuned
   without touching logic.

2. **Confirm/extend buffer reuse patterns already in place** rather than
   introduce new allocation sites:
   - `send_scratch`/`recv_scratch` (session.v) and `recv_buf`/`recv_off`
     compaction (stream.v) already avoid per-frame/per-read allocations —
     preserve exactly as-is.
   - `discard_payload`'s 4096-byte reusable chunk buffer is allocated fresh
     per call (`session.v:431`); since `discard_payload` is called from
     `handle_data`, which runs once per unknown/oversized/reset Data frame
     inside the single reader thread, hoist this 4096-byte buffer to a
     `Session` field (like `recv_scratch`) reused across calls instead of
     allocating on every discard — a small, safe win with no concurrency
     implications (only ever touched by the single reader thread).

3. **Avoid mutex overhead on simple counters where profiling justifies it**
   (research: uncontended `sync.Mutex` overhead is non-trivial relative to
   atomics for pure integer read-modify-write). Candidate: `Session.next_id`
   guarded by `id_mu` (session.v:46-47, `next_stream_id()`) is a pure
   fetch-and-add — a good candidate to replace with `sync.atomic` primitives
   if/when V's `sync` atomics API is confirmed stable in the pinned
   toolchain. Treat this as **optional, profile-gated** — do not
   speculatively rewrite `Stream`'s window counters (which are read
   alongside multiple other fields under the same lock, so splitting them
   into atomics would not reduce critical-section count, only add
   complexity) unless profiling on the actual pinned V version shows a
   measurable win. This directly addresses the perf researcher's atomics
   recommendation while scoping it to the one call site where it's a clean,
   low-risk fit.

4. **Do not add a `max_stream_window_size`-driven eager allocation**: keep
   `handle_data`'s existing pattern of allocating the payload buffer only
   after the flow-control check (already fixed in the prior review pass —
   preserved here, not re-litigated).

5. **Explicitly out of scope for this phase**: replacing the notify-channel
   + poll backstop in `stream.v` with a lower-latency primitive. The
   100ms `stream_wait_poll`/`session_wait_poll` backstop is a deliberate,
   documented v1 simplification (stream.v:14-22) working around V 0.4.8
   channel-close semantics; changing it is a bigger, riskier redesign than
   this pipeline's scope. Flag it in the design doc as a candidate for a
   future pass once V's channel semantics are revisited, but do not touch
   it now.

---

## D. Module ergonomics for downstream V consumers

1. **Document the write-timeout-can-stall-read-side interaction
   explicitly** (README + doc-comment on `Config.connection_write_timeout`
   and `Config.stream_read_timeout`): mirrors the real footgun raised (then
   withdrawn as "not quite a vuln, but a real default-config trap") in
   Go's GO-2025-3408 for hashicorp/yamux — a peer whose *write* times out
   can leave the *local* `Stream.read()` hanging if the local session isn't
   independently torn down. Since this project already added per-stream
   read/write timeouts in the prior pass, the fix here is purely
   documentation/defaults sanity, confirming `stream_read_timeout` /
   `stream_write_timeout` defaulting to `0` (block forever) is called out
   loudly in `default_config()`'s doc comment and the README's Quick Usage
   section, with a recommended non-zero override for production use.

2. **Expose `close_error()`'s cause more ergonomically for common
   branching**: `close_error()` already exists and returns the raw
   `IError`; add small exported helper predicates (e.g.
   `is_go_away(err) bool`, `is_timeout(err) bool` in `errors.v`) so
   downstream consumers don't have to compare `.msg()` strings themselves
   (the internal code already does this via `go_away_code_for`, which is
   private — surface an equivalent public affordance). This is additive,
   does not change the existing public API signatures, and satisfies
   "stable contract" (constraint #5) while improving ergonomics.

3. **README addition**: explicitly state (per security research finding)
   that this library, like upstream go-yamux, performs **no
   authentication or encryption** of its own — callers must
   TLS/authenticate the underlying `net.TcpConn` themselves before calling
   `client()`/`server()`. This is a documentation-only change but is
   important module-ergonomics/security-posture information for anyone
   consuming this as a dependency.

4. **`v.mod` / README installation instructions**: confirm/document the
   `vmodules` symlink or `v.mod` dependency path consumers should use
   (already implicit via the existing sibling-symlink pattern used in this
   very environment) — add a short "Install" note showing the
   `~/.vmodules/yamux -> /path/to/vlang-yamux` symlink pattern explicitly,
   since it's the actual mechanism, not just "consumed via v.mod
   dependencies" as currently vaguely stated.

5. **No public API signature changes** — Open/Accept/Close/Read/Write and
   `client()`/`server()`/`default_config()` remain exactly as they are, per
   AGENTS.md and hard constraint #5.

---

## E. Mandatory security-audit phase — specific checklist

This phase must run independently near the end of the pipeline (hard
constraint #6) and re-verify, not re-litigate, the prior pass's fixes. Below
is the concrete, code-grounded checklist the auditor should execute against
the current `session.v`/`stream.v`/`frame.v`/`config.v`:

1. **Unbounded total concurrent (already-accepted) stream count.**
   `get_or_create_stream` (session.v:207-263) bounds only the
   *pending-accept* backlog via `accept_ch`'s capacity
   (`cfg.accept_backlog`); once accepted, a stream lives in `s.streams`
   indefinitely if the peer never sends FIN/RST on either side. There is
   currently **no** `max_concurrent_streams`-style cap. This is the same
   class of bug as CVE-2024-32984 (Rust yamux: unbounded pending-frames
   buffer, remote memory exhaustion, fixed in 0.13.2) and the accounting
   lesson from CVE-2023-44487 (HTTP/2 Rapid Reset: count by resource
   lifecycle, not just protocol-open state). **Action**: audit should
   determine whether to add a `Config.max_streams` enforcement point in
   `get_or_create_stream` (reject/RST new SYNs once `s.streams.len` hits the
   cap, distinct from the existing accept-backlog check) as a
   high/critical-severity fix if left unbounded.

2. **Single duplicate-SYN frame kills the entire session.**
   `get_or_create_stream` returns `error_duplicate_stream` for a SYN on an
   already-live id; `go_away_code_for` classifies this
   `go_away_protocol_error`, and the reader loop's `or { s.fail(err); return
   }` (session.v:369-373 style, via `handle_data`/`handle_window_update`)
   tears down the **whole session** for one malformed frame. Audit should
   assess whether this is proportionate vs. RSTing only the offending
   stream id and continuing the session — a cheap single-frame DoS lever
   otherwise (one crafted duplicate-SYN frame vs. an entire session/all its
   streams).

3. **Re-verify every `int(...)`-cast site against the same overflow class
   `max_safe_frame_length` was introduced to fix**, not just `handle_data`:
   - `discard_payload`'s `int(remaining)` (session.v:433) — derived from an
     already-`max_safe_frame_length`-checked `hdr.length` in the one caller
     that checks it (`handle_data`), but `discard_payload` is also called
     directly from other `handle_data` branches with `hdr.length` values
     that were checked at different points (compare the reset-branch call
     at session.v:459 vs. the recv-window-exceeded branch at
     session.v:471) — confirm all call sites pass an already-bounded value,
     not just the primary one.
   - `on_window_update`'s delta handling (stream.v:155-172) — already
     guarded by `max_u32 - st.send_window` overflow check; confirm this is
     airtight against a delta of exactly `max_u32` combined with a nonzero
     `send_window`.
   - GoAway's `length`-as-error-code field (`go_away_code_for`/
     `handle_session_frame`) — confirm no arithmetic/cast on this value
     assumes a small range.

4. **recv_buf growth bound**: confirm `st.recv_window` capping in `on_data`
   (stream.v:130-149) actually prevents unbounded `recv_buf` growth if the
   application never calls `read()` — bounded by the peer's granted window
   today (good), but re-verify `max_stream_window_size` can't be configured
   pathologically large by a downstream consumer in a way that, multiplied
   across many concurrent streams (see finding #1), reintroduces
   exhaustion at scale.

5. **Ping table growth**: confirm `s.pings` (session.v:69) only grows via
   locally-initiated `ping_id_mu_next()` (session.v:522) and that
   `handle_ping`'s peer-initiated SYN branch (session.v:404-407) never
   inserts into `s.pings` — currently true (it replies immediately with no
   stored state) — flag as a regression risk if a future change adds
   peer-keyed state here without a bound.

6. **Lock-ordering / concurrent-close races**: `write_frame_raw` holds
   `write_mu` across both the GoAway write and `conn.close()`
   (session.v:319-332); `send_frame` re-checks `is_closed()` after
   acquiring `write_mu` (session.v:286-288). Audit should attempt to
   construct a concurrent `close()` + incoming-GoAway + `fail()` race
   (three independent triggers to `close_with`/`fail`, each guarded by
   `state_mu`'s `if s.closed { return }` early-out) to confirm no
   double-write-after-close and no double-`reset_all_streams()` execution
   is possible despite the documented invariants.

7. **Unauthenticated peer trust model**: confirm README/AGENTS.md state
   explicitly (see D.3 above) that this library trusts anything arriving
   on the wire once a session exists and performs no
   authentication/encryption — flag as a documentation gap if not already
   present at audit time, not a code defect.

8. **Windows-specific fix from section B**: once implemented, the audit
   should confirm the new bounded-read-timeout error-classification logic
   in `recv_loop` (distinguishing "timeout, keep polling" from "real I/O
   error") cannot itself be tricked by a malicious peer into looking like a
   never-ending stream of harmless timeouts that mask a real half-open
   connection (i.e., confirm the keepalive mechanism still independently
   detects and reaps a truly dead peer within `keepalive_timeout`,
   regardless of the read-loop's own poll cadence).

Any finding rated critical/high under this checklist must be fixed before
the pipeline is finalized, per hard constraint #6.

---

## Summary of concrete deliverables by area

| Area | Deliverable | File(s) |
|---|---|---|
| Docker | `Dockerfile` (multi-stage, pinned `V_VERSION`), `docker-build`/`docker-test`/`docker-vet` Makefile targets | `Dockerfile`, `Makefile` |
| Windows portability | Bounded read timeout + poll in `recv_loop`, replacing `net.infinite_timeout` | `session.v` |
| Windows portability | CI/manual regression: close() racing a blocked recv_loop read | test suite / manual verification step |
| Performance | Hoist `discard_payload`'s scratch buffer to a reused `Session` field | `session.v` |
| Performance | (optional, profile-gated) atomic `next_stream_id` counter | `session.v` |
| Ergonomics | Document write-timeout/read-timeout interaction; add `is_go_away`/`is_timeout` helpers | `errors.v`, README |
| Ergonomics | Document no-auth/no-encryption trust model; document vmodules symlink install | README |
| Security audit | Execute checklist items 1-8 above; fix any critical/high finding before finalizing | (audit phase deliverable) |

## Constraints addressed

- #1 Docker build target added additively (section A).
- #2 Windows/Linux compatibility: one concrete portability fix identified
  and specified (section B); rest of codebase already compliant, verified
  by direct source reading, not assumed.
- #3 No thread-per-stream/connection introduced anywhere in this design;
  single-reader-thread-per-session model explicitly preserved and reasoned
  about using V's `spawn`-is-a-real-OS-thread cost model (section C).
- #4 No non-V/cgo dependencies introduced; mingw-w64 is V's own required C
  backend for Windows cross-compilation, not a new external-language
  dependency (section A).
- #5 Public API (`client`/`server`/`Session.open_stream`/`accept_stream`/
  `close`/`Stream.read`/`write`/`close`/`id`) unchanged; only additive
  helpers proposed (section D).
- #6 Dedicated security-audit checklist specified with 8 concrete,
  code-grounded items, independent of and building on (not re-litigating)
  the prior review pass (section E).
- #7 Every design choice in sections A-E is tied to a specific
  researcher-cited source (vlang/docker, vlang/v Dockerfile.cross,
  Microsoft Winsock closesocket() docs, CVE-2024-32984, CVE-2023-44487,
  GO-2025-3408) rather than unstated assumptions.
