## Project
vlang-yamux — a V language port of HashiCorp's yamux (Yet Another Multiplexer), a library for
multiplexing multiple logical streams over a single network connection.

## Stack
- Language: V (vlang)
- No CLI/HTTP framework — this is a connection-multiplexing library, consumed by other code via
  `import yamux`
- Distributed via [package manager/module path]

## Structure
- [source files] — session/stream multiplexing core logic
- [*_test.v files] — unit tests colocated per V convention

## Commands
- Build: `v -shared .` (this is a library module with no `main` — plain `v build .` /
  `v .` fail on purpose since there's no executable target; `-shared` is the way to confirm
  the package compiles standalone)
- Test: `v test .`
- Vet/format: `v vet .` / `v fmt .`

## Verification
After every change, run in this order:
1. `v test .` — fix failing tests
2. Run a minimal example exercising open/accept/close of a stream over a real or piped connection
3. `v vet .` — fix vet warnings

## Conventions
- Treat the public session/stream API (Open, Accept, Close, Read, Write) as a stable contract —
  breaking changes ripple to every consumer
- Return errors explicitly (V's `!`/`?` result types) — don't panic in library code, only in
  example/test binaries
- Mirror the original Go yamux's framing and flow-control semantics unless there's a documented
  reason to diverge — this is a port, not a redesign
- Docker is available via `sudo docker` — always use it to pull/build the toolchain, don't install
  build tools on host
- Wrap long-running commands (tests, servers) in `timeout <N> <command>` so they can't hang the
  session

## Don't
- Don't block indefinitely on stream reads/writes without respecting configured timeouts
- Don't introduce a CLI or server entrypoint into the library package itself — keep it importable
  with no side effects on import
- Don't silently drop a non-nil error from the underlying connection

## Memory
Project knowledge lives in `docs/` (separate knowledge base). This file stays static; regenerate
via `/init-super` on demand rather than hand-editing as things drift.

## Token Efficiency
- Keep this file lean — every line here loads into every session's context
- Short, direct sentences. No filler, no preamble, no restating the obvious
- Prefer bullets and tables over prose paragraphs
- If a rule can be enforced by a linter/formatter instead, remove it from here and add a hook instead
