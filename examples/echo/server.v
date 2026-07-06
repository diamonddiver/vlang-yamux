module main

// echo/server.v — minimal runnable example: a TCP listener that wraps every
// accepted connection in a yamux.Session (server side, even stream ids),
// accepts streams in a loop, and echoes back whatever bytes it reads on
// each stream.
//
// This is a standalone `main` module, NOT part of the `yamux` package — it
// imports yamux the same way an external consumer would.
//
// V resolves `import yamux` by looking for a directory literally named
// `yamux` somewhere on its module search path (-path) — it does NOT read
// v.mod's `name` field for this. Since this repo's directory is named
// `vlang-yamux`, not `yamux`, you must first make a `yamux`-named entry
// available on the search path; the simplest way is a symlink next to the
// repo:
//
//   ln -sfn /home/user/Documents/projects/vlang-yamux /home/user/Documents/projects/yamux
//
// Then run each example as an individual *file* target (not the directory —
// server.v and client.v both define `fn main()`, so compiling the whole
// examples/echo/ directory as one target fails with a duplicate-main error;
// each file must be its own compile target):
//
//   V=/home/user/.claude/jobs/759e3ff4/tmp/v-toolchain/v
//   PATH_ARG="/home/user/Documents/projects|@vlib|@vmodules"
//   $V -path "$PATH_ARG" run /home/user/Documents/projects/vlang-yamux/examples/echo/server.v 127.0.0.1:7777
//
// (client.v is run the same way, pointed at the same address, after the
// server has started listening — see client.v's header for its exact
// command.) Verified working end-to-end: `echoed: <message>` printed by the
// client after a real server round-trip.

import net
import yamux
import os

fn handle_session(mut sess yamux.Session) {
	for {
		mut st := sess.accept_stream() or { return }
		spawn handle_stream(mut st)
	}
}

fn handle_stream(mut st yamux.Stream) {
	defer {
		st.close() or {}
	}
	for {
		mut buf := []u8{len: 4096}
		n := st.read(mut buf) or { return }
		if n == 0 {
			return
		}
		st.write(buf[..n]) or { return }
	}
}

fn main() {
	addr := if os.args.len > 1 { os.args[1] } else { '127.0.0.1:7777' }
	mut ln := net.listen_tcp(.ip, addr) or {
		eprintln('listen failed: ${err}')
		exit(1)
	}
	println('echo server listening on ${addr}')
	for {
		mut conn := ln.accept() or { continue }
		cfg := yamux.default_config()
		mut sess := yamux.server(conn, cfg) or {
			eprintln('yamux.server failed: ${err}')
			continue
		}
		spawn handle_session(mut sess)
	}
}
