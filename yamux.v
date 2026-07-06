module yamux

import net

// yamux.v — top-level public entry points. Mirrors go-yamux's Client()/
// Server() naming: the only difference between the two sides is which
// half of the stream-id space each allocates from (client: odd, starting
// at 1; server: even, starting at 2) — the framing and flow-control logic
// is identical otherwise.

// client wraps an already-established net.TcpConn as the client side of a
// yamux session (locally opened streams get odd ids).
pub fn client(conn net.TcpConn, cfg Config) !&Session {
	return new_session(conn, cfg, true)
}

// server wraps an already-established net.TcpConn as the server side of a
// yamux session (locally opened streams get even ids).
pub fn server(conn net.TcpConn, cfg Config) !&Session {
	return new_session(conn, cfg, false)
}
