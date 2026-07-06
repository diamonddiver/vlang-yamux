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

// test_is_read_timeout_err_detects_net_timeout asserts the helper recognizes
// net's timed-out error code (returned when a per-read deadline elapses)
// and rejects unrelated errors.
fn test_is_read_timeout_err_detects_net_timeout() {
	assert is_read_timeout_err(net.err_timed_out)
	assert !is_read_timeout_err(error('some other failure'))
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
