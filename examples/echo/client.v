module main

// echo/client.v — minimal runnable example: dials a TCP server, wraps the
// connection in a yamux.Session (client side, odd stream ids), opens a
// single stream, writes a message, reads the echo back, and prints it.
//
// This is a standalone `main` module, NOT part of the `yamux` package — it
// imports yamux the same way an external consumer would.
//
// V resolves `import yamux` by looking for a directory literally named
// `yamux` on its module search path (-path) — it does NOT read v.mod's
// `name` field for this. Since this repo's directory is named
// `vlang-yamux`, not `yamux`, first make a `yamux`-named entry available on
// the search path (a symlink is the simplest option):
//
//   ln -sfn /home/user/Documents/projects/vlang-yamux /home/user/Documents/projects/yamux
//
// Then, after server.v (see its header for the identical -path setup) is
// already listening, run this file directly (not the examples/echo/
// directory — both files define `fn main()`):
//
//   V=/home/user/.claude/jobs/759e3ff4/tmp/v-toolchain/v
//   PATH_ARG="/home/user/Documents/projects|@vlib|@vmodules"
//   $V -path "$PATH_ARG" run /home/user/Documents/projects/vlang-yamux/examples/echo/client.v 127.0.0.1:7777 "hello yamux"
//
// Verified working end-to-end: prints `echoed: hello yamux`.

import net
import yamux
import os

fn main() {
	addr := if os.args.len > 1 { os.args[1] } else { '127.0.0.1:7777' }
	msg := if os.args.len > 2 { os.args[2] } else { 'hello yamux' }

	conn := net.dial_tcp(addr) or {
		eprintln('dial failed: ${err}')
		exit(1)
	}
	cfg := yamux.default_config()
	mut sess := yamux.client(conn, cfg) or {
		eprintln('yamux.client failed: ${err}')
		exit(1)
	}
	mut st := sess.open_stream() or {
		eprintln('open_stream failed: ${err}')
		exit(1)
	}

	st.write(msg.bytes()) or {
		eprintln('write failed: ${err}')
		exit(1)
	}

	mut buf := []u8{len: 4096}
	n := st.read(mut buf) or {
		eprintln('read failed: ${err}')
		exit(1)
	}
	echoed := buf[..n].bytestr()
	println('echoed: ${echoed}')

	st.close() or {}
	sess.close() or {}
}
