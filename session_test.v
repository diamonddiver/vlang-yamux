module yamux

import net
import time

// session_test.v — full client/server sessions established over a real
// loopback net.TcpConn pair, exercising open_stream/accept_stream, bidirectional
// data exchange, and session close unblocking pending calls.

// dial_loopback_pair spins up a listener on 127.0.0.1:0, dials it, and
// returns both ends of the resulting TCP connection once the peer has
// actually accepted — so callers get two already-connected net.TcpConn
// values without a race on which side calls accept() first.
fn dial_loopback_pair() !(net.TcpConn, net.TcpConn) {
	mut l := net.listen_tcp(.ip, '127.0.0.1:0')!
	addr := l.addr()!.str()
	accepted_ch := chan &net.TcpConn{cap: 1}
	spawn fn (mut l net.TcpListener, ch chan &net.TcpConn) {
		c := l.accept() or { return }
		ch <- c
	}(mut l, accepted_ch)
	client_conn := net.dial_tcp(addr)!
	mut server_conn := &net.TcpConn{}
	select {
		v := <-accepted_ch {
			server_conn = v
		}
		5 * time.second {
			assert false, 'timed out waiting for loopback accept'
		}
	}
	return *client_conn, *server_conn
}

// new_test_session_pair establishes a full yamux client/server session over
// a real loopback TCP connection using default_config().
fn new_test_session_pair() !(&Session, &Session) {
	client_conn, server_conn := dial_loopback_pair()!
	cs := client(client_conn, default_config())!
	ss := server(server_conn, default_config())!
	return cs, ss
}

// test_session_recv_poll_constant asserts session_recv_poll exists and is a
// sane, bounded polling interval (mirrors session_wait_poll's role but for
// the recv loop's read-timeout retry cadence).
fn test_session_recv_poll_constant() {
	assert session_recv_poll > 0
	assert session_recv_poll <= 1 * time.second
}

// test_is_transient_read_err_detects_transient_codes asserts the helper
// recognizes net's timed-out error code (returned when a per-read deadline
// elapses) as well as the EAGAIN/EWOULDBLOCK/EINTR codes read_ptr's second
// recv() can surface, and rejects unrelated errors (including other net
// error codes, like connection-refused, that are genuine failures).
fn test_is_transient_read_err_detects_transient_codes() {
	assert is_transient_read_err(net.err_timed_out)
	assert !is_transient_read_err(error('some other failure'))
	assert is_transient_read_err(error_with_code('x', net.error_eagain))
	assert is_transient_read_err(error_with_code('x', net.error_eintr))
	assert !is_transient_read_err(net.err_connection_refused)
}

// test_read_exact_timeout_returns_err_without_failing_session asserts that a
// read deadline elapsing inside read_exact is reported back to the caller as
// a plain error, but does NOT tear the session down the way a real I/O
// failure does (via Session.fail()) — timeouts are expected/routine when
// polling for shutdown, not a sign of a broken connection.
fn test_read_exact_timeout_returns_err_without_failing_session() {
	mut client_conn, server_conn := dial_loopback_pair()!
	mut s := &Session{
		conn:      server_conn
		cfg:       default_config()
		is_client: false
		next_id:   u32(2)
		accept_ch: chan &Stream{cap: 1}
	}
	s.conn.set_read_timeout(10 * time.millisecond)
	mut buf := []u8{len: 4}
	mut off := 0
	s.read_exact(mut buf, &off) or {
		assert is_transient_read_err(err)
		assert !s.is_closed()
		client_conn.close() or {}
		s.conn.close() or {}
		return
	}
	assert false, 'expected read_exact to time out'
	client_conn.close() or {}
	s.conn.close() or {}
}

// test_read_exact_resumes_after_partial_timeout asserts that a timeout which
// fires after some (but not all) bytes of a read have already been
// consumed off the socket does not lose those bytes: retrying read_exact
// with the same `off` variable must resume from where the previous call
// left off, not silently drop the partial progress and desync the stream.
fn test_read_exact_resumes_after_partial_timeout() {
	mut client_conn, server_conn := dial_loopback_pair()!
	mut s := &Session{
		conn:      server_conn
		cfg:       default_config()
		is_client: false
		next_id:   u32(2)
		accept_ch: chan &Stream{cap: 1}
	}
	s.conn.set_read_timeout(50 * time.millisecond)

	// Write only half of a 4-byte "header" now; the rest arrives later,
	// after the first read_exact call has already timed out waiting for it.
	client_conn.write([u8(0xde), 0xad]) or { assert false, 'write failed: ${err}' }

	mut buf := []u8{len: 4}
	mut off := 0
	s.read_exact(mut buf, &off) or {
		assert is_transient_read_err(err)
		// The 2 bytes already read off the socket must be preserved in both
		// the buffer and the resumable offset.
		assert off == 2
		assert buf[0] == 0xde
		assert buf[1] == 0xad
	}

	client_conn.write([u8(0xbe), 0xef]) or { assert false, 'write failed: ${err}' }
	s.read_exact(mut buf, &off) or {
		assert false, 'expected resumed read_exact to succeed, got: ${err}'
	}
	assert off == 4
	assert buf == [u8(0xde), 0xad, 0xbe, 0xef]

	client_conn.close() or {}
	s.conn.close() or {}
}

// test_idle_session_survives_multiple_recv_polls asserts that a session with
// no traffic stays open (and is still fully usable afterwards) across
// several multiples of session_recv_poll, proving the recv loop's bounded
// per-read deadline is retried rather than treated as a fatal error.
fn test_idle_session_survives_multiple_recv_polls() {
	mut cs, mut ss := new_test_session_pair()!
	time.sleep(3 * session_recv_poll)
	assert !cs.is_closed()
	assert !ss.is_closed()

	mut send_stream := cs.open_stream() or {
		assert false, 'open_stream failed after idle period: ${err}'
		return
	}
	mut recv_stream := ss.accept_stream() or {
		assert false, 'accept_stream failed after idle period: ${err}'
		return
	}
	send_stream.write('hi'.bytes()) or { assert false, 'write failed: ${err}' }
	mut buf := []u8{len: 2}
	send_stream.close() or {}
	recv_stream.read(mut buf) or { assert false, 'read failed: ${err}' }
	assert buf == 'hi'.bytes()
}

// test_data_payload_straddling_recv_poll_does_not_fail_session asserts that a
// Data frame whose payload trickles in with a gap longer than
// session_recv_poll between the two halves does NOT tear the session down.
// Regression test for handle_data's payload read (and discard_payload)
// propagating net.err_timed_out straight through `!` into recv_loop's
// s.fail(err) instead of retrying like the header read does — which used to
// misreport a routine mid-payload gap as a fatal connection error.
fn test_data_payload_straddling_recv_poll_does_not_fail_session() {
	mut cs, mut ss := new_test_session_pair()!
	defer {
		cs.close() or {}
		ss.close() or {}
	}

	mut send_stream := cs.open_stream() or {
		assert false, 'open_stream failed: ${err}'
		return
	}
	mut recv_stream := ss.accept_stream() or {
		assert false, 'accept_stream failed: ${err}'
		return
	}

	payload := [u8(0xde), 0xad, 0xbe, 0xef]
	hdr := new_header(type_data, 0, send_stream.id(), u32(payload.len))
	mut hdr_buf := []u8{len: header_size}
	hdr.encode_into(mut hdr_buf)

	// Write the full header plus only the first half of the payload, then
	// wait longer than session_recv_poll before writing the rest — forcing
	// the server's handle_data payload read to hit at least one bounded
	// timeout mid-frame.
	mut framed := hdr_buf.clone()
	framed << payload[..2]
	cs.conn.write(framed) or { assert false, 'write failed: ${err}' }

	time.sleep(3 * session_recv_poll)
	assert !ss.is_closed()
	assert !cs.is_closed()

	cs.conn.write(payload[2..]) or { assert false, 'write failed: ${err}' }

	mut buf := []u8{len: payload.len}
	recv_stream.read(mut buf) or { assert false, 'read failed: ${err}' }
	assert buf == payload
	assert !ss.is_closed()
	assert !cs.is_closed()
}

fn test_session_open_and_accept_stream() {
	mut cs, mut ss := new_test_session_pair() or {
		assert false, 'failed to establish session pair: ${err}'
		return
	}
	defer {
		cs.close() or {}
		ss.close() or {}
	}

	mut client_st := cs.open_stream() or {
		assert false, 'open_stream failed: ${err}'
		return
	}
	mut server_st := ss.accept_stream() or {
		assert false, 'accept_stream failed: ${err}'
		return
	}
	// The client always allocates odd stream ids; the server observes the
	// very same id on the peer-opened stream it accepts.
	assert client_st.id() % 2 == 1
	assert client_st.id() == server_st.id()

	// A server-opened stream, by contrast, gets an even id.
	mut server_opened := ss.open_stream()!
	mut client_accepted := cs.accept_stream()!
	assert server_opened.id() % 2 == 0
	assert server_opened.id() == client_accepted.id()
}

fn test_session_bidirectional_data_exchange() {
	mut cs, mut ss := new_test_session_pair() or {
		assert false, 'failed to establish session pair: ${err}'
		return
	}
	defer {
		cs.close() or {}
		ss.close() or {}
	}

	mut client_st := cs.open_stream()!
	mut server_st := ss.accept_stream()!

	client_msg := 'hello from client'.bytes()
	n := client_st.write(client_msg)!
	assert n == client_msg.len

	mut server_read_buf := []u8{len: client_msg.len}
	nr := server_st.read(mut server_read_buf)!
	assert nr == client_msg.len
	assert server_read_buf == client_msg

	server_msg := 'hello from server'.bytes()
	n2 := server_st.write(server_msg)!
	assert n2 == server_msg.len

	mut client_read_buf := []u8{len: server_msg.len}
	nr2 := client_st.read(mut client_read_buf)!
	assert nr2 == server_msg.len
	assert client_read_buf == server_msg
}

fn test_session_close_unblocks_pending_accept_stream() {
	mut cs, mut ss := new_test_session_pair() or {
		assert false, 'failed to establish session pair: ${err}'
		return
	}

	result_ch := chan bool{cap: 1}
	spawn fn (mut s Session, ch chan bool) {
		s.accept_stream() or {
			ch <- true
			return
		}
		ch <- false
	}(mut ss, result_ch)

	// Give the spawned thread a moment to actually enter accept_stream()'s
	// blocking select before we close, so this test can't pass by accident
	// (i.e. close happening before accept_stream is even called).
	time.sleep(50 * time.millisecond)
	cs.close() or {}
	ss.close() or {}

	select {
		got_err := <-result_ch {
			assert got_err
		}
		2 * time.second {
			assert false, 'accept_stream() was not unblocked by session close'
		}
	}
	assert ss.is_closed()
	assert cs.is_closed()
}

fn test_session_close_unblocks_pending_stream_read() {
	mut cs, mut ss := new_test_session_pair() or {
		assert false, 'failed to establish session pair: ${err}'
		return
	}

	mut client_st := cs.open_stream()!
	mut server_st := ss.accept_stream()!

	result_ch := chan bool{cap: 1}
	spawn fn (mut st Stream, ch chan bool) {
		mut buf := []u8{len: 16}
		st.read(mut buf) or {
			ch <- true
			return
		}
		ch <- false
	}(mut server_st, result_ch)

	time.sleep(50 * time.millisecond)
	cs.close() or {}

	select {
		got_err := <-result_ch {
			assert got_err
		}
		2 * time.second {
			assert false, 'stream read() was not unblocked by session close'
		}
	}
	ss.close() or {}
}

// C.getsockopt mirrors vlib's own net/aasocket.c.v declaration; redeclared
// here (test-only) purely to read back the socket option enable_tcp_nodelay
// sets, so the regression test below observes actual kernel state rather
// than just "the call didn't panic."
fn C.getsockopt(fd int, level int, optname int, optval voidptr, optlen &u32) int

// test_new_session_enables_tcp_nodelay asserts that new_session's
// enable_tcp_nodelay call actually results in TCP_NODELAY being set on the
// underlying socket — defense-in-depth for connections that reach
// new_session() via a path (e.g. TcpListener.accept_only()) that bypasses
// vlib's own TcpSocket.set_default_options().
fn test_new_session_enables_tcp_nodelay() {
	mut cs, mut ss := new_test_session_pair() or {
		assert false, 'failed to establish session pair: ${err}'
		return
	}
	defer {
		cs.close() or {}
		ss.close() or {}
	}
	mut value := 0
	mut len := u32(sizeof(int))
	C.getsockopt(cs.conn.sock.handle, C.IPPROTO_TCP, C.TCP_NODELAY, &value, &len)
	assert value != 0
}

// test_session_close_unblocks_recv_loop_reader asserts that calling close()
// on a session whose recv_loop is currently blocked in a read (no frames in
// flight) causes is_closed() to flip to true promptly — within a couple of
// session_recv_poll intervals — rather than close() hanging or leaving the
// session in a half-torn-down state while recv_loop is stuck waiting on the
// socket.
fn test_session_close_unblocks_recv_loop_reader() {
	mut cs, mut ss := new_test_session_pair() or {
		assert false, 'failed to establish session pair: ${err}'
		return
	}

	// Give recv_loop a moment to actually enter its blocking read before we
	// close, so this test can't pass by accident.
	time.sleep(50 * time.millisecond)

	ss.close() or { assert false, 'close() returned an error: ${err}' }

	deadline := time.now().add(2 * session_recv_poll)
	for !ss.is_closed() {
		if time.now() > deadline {
			assert false, 'is_closed() did not become true within 2*session_recv_poll'
			break
		}
		time.sleep(5 * time.millisecond)
	}
	assert ss.is_closed()

	cs.close() or {}
}

// test_recv_loop_rejects_oversized_frame_length asserts that a Data frame
// header whose length exceeds max_safe_frame_length is rejected before any
// allocation or read is attempted (see max_safe_frame_length's doc comment
// for the int-overflow this guards against), rather than desyncing the
// frame stream or hanging trying to read a payload that was never sent.
fn test_recv_loop_rejects_oversized_frame_length() {
	mut cs, mut ss := new_test_session_pair() or {
		assert false, 'failed to establish session pair: ${err}'
		return
	}
	defer {
		cs.close() or {}
	}

	send_stream := cs.open_stream() or {
		assert false, 'open_stream failed: ${err}'
		return
	}
	ss.accept_stream() or {
		assert false, 'accept_stream failed: ${err}'
		return
	}

	hdr := new_header(type_data, 0, send_stream.id(), max_safe_frame_length + 1)
	cs.conn.write(hdr.encode()) or { assert false, 'write failed: ${err}' }

	deadline := time.now().add(2 * time.second)
	for !ss.is_closed() {
		if time.now() > deadline {
			assert false, 'receiving session did not fail on oversized frame length'
			break
		}
		time.sleep(5 * time.millisecond)
	}
	assert ss.close_error().code() == error_recv_window_exceeded.code()
}

// test_recv_loop_rejects_data_exceeding_recv_window asserts that a Data
// frame carrying more payload bytes than the stream's granted recv_window
// allows is rejected as error_recv_window_exceeded, a flow-control protocol
// violation by the peer.
fn test_recv_loop_rejects_data_exceeding_recv_window() {
	mut cs, mut ss := new_test_session_pair() or {
		assert false, 'failed to establish session pair: ${err}'
		return
	}
	defer {
		cs.close() or {}
	}

	send_stream := cs.open_stream() or {
		assert false, 'open_stream failed: ${err}'
		return
	}
	mut recv_stream := ss.accept_stream() or {
		assert false, 'accept_stream failed: ${err}'
		return
	}

	// Shrink the granted window directly (bypassing validate_config's floor,
	// which exists to protect real peers from negotiating a pathologically
	// tiny window) so this test can send a small, fast Data frame that still
	// legitimately exceeds it.
	recv_stream.recv_window = 4

	payload := []u8{len: 10}
	hdr := new_header(type_data, 0, send_stream.id(), u32(payload.len))
	mut framed := hdr.encode()
	framed << payload
	cs.conn.write(framed) or { assert false, 'write failed: ${err}' }

	deadline := time.now().add(2 * time.second)
	for !ss.is_closed() {
		if time.now() > deadline {
			assert false, 'receiving session did not fail on over-window Data frame'
			break
		}
		time.sleep(5 * time.millisecond)
	}
	assert ss.close_error().code() == error_recv_window_exceeded.code()
}

// test_recv_loop_rejects_send_window_overflow asserts that a WindowUpdate
// delta which would overflow the stream's send_window u32 counter is
// rejected as error_send_window_overflow instead of silently wrapping.
fn test_recv_loop_rejects_send_window_overflow() {
	mut cs, mut ss := new_test_session_pair() or {
		assert false, 'failed to establish session pair: ${err}'
		return
	}
	defer {
		ss.close() or {}
	}

	mut send_stream := cs.open_stream() or {
		assert false, 'open_stream failed: ${err}'
		return
	}
	ss.accept_stream() or {
		assert false, 'accept_stream failed: ${err}'
		return
	}

	// Push the client-side stream's send_window to the top of its u32 range
	// so even the smallest legal WindowUpdate delta (1) overflows it.
	send_stream.send_window = max_u32

	hdr := new_header(type_window_update, 0, send_stream.id(), 1)
	ss.conn.write(hdr.encode()) or { assert false, 'write failed: ${err}' }

	deadline := time.now().add(2 * time.second)
	for !cs.is_closed() {
		if time.now() > deadline {
			assert false, 'sending session did not fail on send-window overflow'
			break
		}
		time.sleep(5 * time.millisecond)
	}
	assert cs.close_error().code() == error_send_window_overflow.code()
}

// test_recv_loop_rejects_duplicate_stream_syn asserts that a second SYN for
// a stream id already present in the session's stream table is rejected as
// error_duplicate_stream rather than silently clobbering the existing entry.
fn test_recv_loop_rejects_duplicate_stream_syn() {
	mut cs, mut ss := new_test_session_pair() or {
		assert false, 'failed to establish session pair: ${err}'
		return
	}
	defer {
		cs.close() or {}
	}

	send_stream := cs.open_stream() or {
		assert false, 'open_stream failed: ${err}'
		return
	}
	ss.accept_stream() or {
		assert false, 'accept_stream failed: ${err}'
		return
	}

	hdr := new_header(type_window_update, flag_syn, send_stream.id(), 0)
	cs.conn.write(hdr.encode()) or { assert false, 'write failed: ${err}' }

	deadline := time.now().add(2 * time.second)
	for !ss.is_closed() {
		if time.now() > deadline {
			assert false, 'receiving session did not fail on duplicate stream SYN'
			break
		}
		time.sleep(5 * time.millisecond)
	}
	assert ss.close_error().code() == error_duplicate_stream.code()
}

// test_recv_loop_handles_peer_go_away asserts that receiving a GoAway frame
// closes the session with close_error() reporting error_go_away, so callers
// can distinguish "peer said goodbye" from a local/connection failure.
fn test_recv_loop_handles_peer_go_away() {
	mut cs, mut ss := new_test_session_pair() or {
		assert false, 'failed to establish session pair: ${err}'
		return
	}
	defer {
		cs.close() or {}
	}

	hdr := new_header(type_go_away, 0, 0, go_away_normal)
	cs.conn.write(hdr.encode()) or { assert false, 'write failed: ${err}' }

	deadline := time.now().add(2 * time.second)
	for !ss.is_closed() {
		if time.now() > deadline {
			assert false, 'receiving session did not close on peer GoAway'
			break
		}
		time.sleep(5 * time.millisecond)
	}
	assert ss.close_error().code() == error_go_away.code()
}

// test_go_away_code_classification locks in go_away_code_for/
// go_away_code_for_close's mapping from cause to wire GoAway error code,
// guarding the .code()-based classification (see errors.v) against a future
// change accidentally reintroducing fragile .msg()-based comparison.
fn test_go_away_code_classification() {
	assert go_away_code_for(error_short_header) == go_away_protocol_error
	assert go_away_code_for(error_invalid_version) == go_away_protocol_error
	assert go_away_code_for(error_recv_window_exceeded) == go_away_protocol_error
	assert go_away_code_for(error_send_window_overflow) == go_away_protocol_error
	assert go_away_code_for(error_duplicate_stream) == go_away_protocol_error
	assert go_away_code_for(error_unexpected_frame_type) == go_away_protocol_error
	assert go_away_code_for(error_session_shutdown) == go_away_internal_error
	assert go_away_code_for(error_go_away) == go_away_internal_error

	assert go_away_code_for_close(error_session_shutdown) == go_away_normal
	assert go_away_code_for_close(error_keepalive_timeout) == go_away_internal_error
	assert go_away_code_for_close(error_recv_window_exceeded) == go_away_protocol_error
}

// test_session_keepalive_timeout_closes_session asserts that a session with
// keepalive enabled treats a peer that never acks Ping frames as dead once
// keepalive_timeout elapses, closing itself with error_keepalive_timeout.
fn test_session_keepalive_timeout_closes_session() {
	mut client_conn, server_conn := dial_loopback_pair()!
	mut cfg := default_config()
	cfg.enable_keepalive = true
	cfg.keepalive_interval = 20 * time.millisecond
	cfg.keepalive_timeout = 20 * time.millisecond
	mut ss := server(server_conn, cfg)!
	defer {
		ss.close() or {}
		client_conn.close() or {}
	}

	deadline := time.now().add(2 * time.second)
	for !ss.is_closed() {
		if time.now() > deadline {
			assert false, 'session did not close on missing keepalive pong'
			break
		}
		time.sleep(10 * time.millisecond)
	}
	assert ss.close_error().code() == error_keepalive_timeout.code()
}

// test_session_close_joins_background_threads asserts that close() itself
// returns in bounded time (rather than hanging) once it joins recv_loop
// (and keepalive_loop, if enabled) via thread.wait() — a regression guard
// against close() ever joining the wrong thread (e.g. itself) and
// deadlocking, since close() is only ever invoked from the application's own
// calling thread, never from recv_loop/keepalive_loop themselves.
fn test_session_close_joins_background_threads() {
	mut cs, mut ss := new_test_session_pair() or {
		assert false, 'failed to establish session pair: ${err}'
		return
	}
	defer {
		cs.close() or {}
	}

	// Give recv_loop and keepalive_loop a moment to actually start before we
	// close, so this test can't pass by accident.
	time.sleep(50 * time.millisecond)

	start := time.now()
	ss.close() or { assert false, 'close() returned an error: ${err}' }
	elapsed := time.since(start)

	assert ss.is_closed()
	assert elapsed < 2 * time.second, 'close() took ${elapsed} to return — recv_thread.wait()/keepalive_thread.wait() may be hanging'
}

// test_session_concurrent_close_does_not_double_join asserts that calling
// close() from multiple threads at the same time is safe: only the first
// caller may actually join recv_thread/keepalive_thread (thread.wait()
// compiles to pthread_join, and POSIX leaves concurrent joins of the same
// thread undefined), while every other concurrent caller still blocks until
// that join has completed and returns without error, so all callers
// observe close()'s documented "threads have exited" guarantee.
fn test_session_concurrent_close_does_not_double_join() {
	mut cs, mut ss := new_test_session_pair() or {
		assert false, 'failed to establish session pair: ${err}'
		return
	}
	defer {
		cs.close() or {}
	}

	// Give recv_loop and keepalive_loop a moment to actually start before we
	// close, so this test can't pass by accident.
	time.sleep(50 * time.millisecond)

	done_ch := chan bool{cap: 4}
	for _ in 0 .. 4 {
		spawn fn (mut s Session, done_ch chan bool) {
			s.close() or { assert false, 'concurrent close() returned an error: ${err}' }
			done_ch <- true
		}(mut ss, done_ch)
	}

	for i in 0 .. 4 {
		select {
			_ := <-done_ch {}
			5 * time.second {
				assert false, 'concurrent close() call ${i} did not return in time — possible double-join hang'
			}
		}
	}

	assert ss.is_closed()
}
