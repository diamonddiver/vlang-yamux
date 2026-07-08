# vlang-yamux

[![test](https://github.com/diamonddiver/vlang-yamux/actions/workflows/test.yml/badge.svg)](https://github.com/diamonddiver/vlang-yamux/actions)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)

A V language port of HashiCorp's [yamux](https://github.com/hashicorp/yamux) — Yet Another
Multiplexer. It lets you run many independent, flow-controlled logical streams over a single
already-established connection (e.g. one TCP connection), each with its own `Open`/`Accept`/
`Close`/`Read`/`Write`.

**Status: v0.1.0 proof-of-concept.** It mirrors hashicorp/yamux's wire protocol (frame layout,
flags, flow control, keepalive) closely enough to be a faithful port, not a redesign, but it
hasn't seen production hardening. Treat it as a starting point. [See CHANGELOG](CHANGELOG.md) for version history.

## Why V

This project exists to see whether yamux's core design — one goroutine reading the wire,
per-stream buffered channels for readers to block on, mutex/condition-guarded window
accounting — translates cleanly into V's concurrency primitives (`spawn`, `chan`,
`sync.Mutex`) without an event loop or async runtime. It does: a dedicated reader thread
demuxes incoming frames into per-stream channels, and stream reads/writes block (with
configurable timeouts) rather than polling.

## Install / import

```
git clone https://github.com/diamonddiver/vlang-yamux
```

This repo is the `yamux` module (see `v.mod`). Consume it the same way any V module is
consumed — via `v.mod` dependencies or by putting this directory (or a symlink named `yamux`)
on V's module search path — then:

```v
import yamux
```

## Quick usage

```v
import net
import yamux

// server side: wrap each accepted connection in its own Session
mut listener := net.listen_tcp(.ip, '127.0.0.1:7777')!
mut conn := listener.accept()!
mut session := yamux.server(conn, yamux.default_config())!

mut stream := session.accept_stream()! // blocks until the peer opens one
mut buf := []u8{len: 4096}
n := stream.read(mut buf)!
stream.write(buf[..n])!
stream.close()!
session.close()!
```

```v
import net
import yamux

// client side: dial, then open as many streams as you like over one conn
mut conn := net.dial_tcp('127.0.0.1:7777')!
mut session := yamux.client(conn, yamux.default_config())!

mut stream := session.open_stream()!
stream.write('hello yamux'.bytes())!

mut buf := []u8{len: 4096}
n := stream.read(mut buf)!
println(buf[..n].bytestr())

stream.close()!
session.close()!
```

Public API surface (treated as a stable contract — see `AGENTS.md`):

- `yamux.client(conn net.TcpConn, cfg Config) !&Session` — client side, locally opened streams
  get odd ids
- `yamux.server(conn net.TcpConn, cfg Config) !&Session` — server side, locally opened streams
  get even ids
- `Session.open_stream() !&Stream`, `Session.accept_stream() !&Stream`, `Session.close() !`,
  `Session.is_closed() bool`
- `Stream.read(mut buf []u8) !int`, `Stream.write(buf []u8) !int`, `Stream.close() !`,
  `Stream.id() u32`

A full runnable example (dial/listen, open/accept a stream, echo bytes back) lives under
`examples/echo/` — see the header comments in `examples/echo/client.v` and
`examples/echo/server.v` for the exact commands to run it.

**Note:** `AGENTS.md` and `CLAUDE.md` are AI coding assistant configuration files for developers
using Claude Code, Cursor, or similar tools. Ignore them if you're not using one of these.

## Config knobs (`config.v`)

`yamux.default_config()` returns:

| Field | Default | Meaning |
|---|---|---|
| `accept_backlog` | `256` | max pending inbound streams buffered before `accept_stream()` drains them |
| `enable_keepalive` | `true` | periodically Ping the peer and expect a Pong |
| `keepalive_interval` | `30s` | how often a keepalive Ping is sent |
| `keepalive_timeout` | `15s` | how long to wait for a Pong before treating the session as dead |
| `connection_write_timeout` | `10s` | bound on a single write to the underlying connection |
| `initial_stream_window_size` | `256 * 1024` bytes | starting receive window per stream |
| `max_stream_window_size` | `16 * 1024 * 1024` bytes | cap a stream's receive window may grow to |

Call `yamux.validate_config(cfg)!` to reject nonsensical overrides (e.g. non-positive
timeouts, windows below the sane floor) before passing a custom `Config` to `client()`/
`server()`.

## Scaling pattern for high-performance TCP servers

This module multiplexes *logical streams over one already-open connection* — it deliberately
does not reimplement an event loop or multiplex many raw sockets (that's a different problem,
solved by an accept loop). The intended embedding pattern, on both Linux and Windows:

- Run **one `yamux.Session` per accepted TCP connection**, each with its own internal reader
  thread demuxing frames into per-stream channels.
- Throughput scales by running **many sessions concurrently** (one per connection, `spawn`ned
  independently), not by making a single session's internal loop faster.
- Within a session, streams share the one underlying connection but are otherwise independent:
  each has its own flow-control window and can be read/written concurrently from different
  threads.

See `examples/echo/server.v` for this pattern: it `spawn`s a handler per accepted connection
(each wrapping the conn in its own `Session`), and within that, `spawn`s a handler per accepted
stream.

## Performance

Build consumers with **`v -prod`** — V's default (debug) build keeps bounds-checking on,
which is a real throughput tax on the hot copy paths. A single stream sustains **~1.3 GB/s**
on loopback in a `-prod` build (~1.2 GB/s even in a debug build). Measure it yourself with
`v -prod test bench_test.v`, which also acts as a regression guard against the copy hot paths.

## Development

```
make test         # v test .
make vet          # v vet .
make fmt          # v fmt -w .
make build        # v -shared . (this is a library with no `main` — plain `v build .` fails on purpose)
make docker-test  # v test . + v vet . inside the pinned V toolchain container (no local V install needed)
make docker-build # cross-builds yamux_linux.so + yamux_windows.dll via Docker, exported into ./dist
```

The Docker targets pin an exact `v` toolchain commit so builds are reproducible regardless of
what (if any) V version is installed on the host. If you bump that pin, update `V_VERSION` in
both the `Dockerfile`'s `ARG V_VERSION` default and the Makefile's `V_VERSION` variable together
— they must stay in sync since `make docker-test`/`make docker-build` pass the Makefile's value
in as the Dockerfile's build arg.

## Architecture

For details on the design rationale, concurrency model, and frame protocol, see
[docs/design/](docs/design/) — it explains why V's concurrency primitives (`spawn`, `chan`,
`sync.Mutex`) map cleanly to the original Go yamux.

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md) for how to report bugs, run tests, and submit PRs.

## License

MIT — see [LICENSE](LICENSE). This is an independent port; it is not affiliated with or
endorsed by HashiCorp.

💎
