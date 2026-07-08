# Contributing

## Quick Start

1. **Clone & build:** `git clone https://github.com/diamonddiver/vlang-yamux && cd vlang-yamux`
2. **Run tests:** `make test` (or `make docker-test` for reproducible pinned V toolchain)
3. **Format/lint:** `make fmt && make vet`

## Before submitting

- Add tests for new behavior
- Run `make test` and `make vet` — all must pass
- Keep the public API (`Open`, `Accept`, `Close`, `Read`, `Write`) stable; breaking changes require discussion
- Mirror hashicorp/yamux semantics unless you have a documented reason to diverge

## Reporting bugs

Open a GitHub issue. Include:
- What you were doing
- What happened (error message, unexpected behavior)
- What you expected
- V version, OS, reproducible example if possible

## Questions?

Open a GitHub discussion or issue. We're friendly.
