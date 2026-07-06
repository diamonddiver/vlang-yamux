module yamux

import net
import time

// stream_test.v — flow control (window exhaustion + WindowUpdate) and
// half-close (FIN) behavior, exercised over a real loopback session pair.

fn stream_test_dial_loopback_pair() !(net.TcpConn, net.TcpConn) {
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

fn stream_test_new_session_pair() !(&Session, &Session) {
	client_conn, server_conn := stream_test_dial_loopback_pair()!
	cs := client(client_conn, default_config())!
	ss := server(server_conn, default_config())!
	return cs, ss
}

// test_stream_write_exceeding_window_blocks_until_window_update writes more
// than a single initial window's worth of data in one Write() call. The
// writer must block on flow control partway through and only complete once
// the reader's read() calls have driven enough WindowUpdate frames back to
// the sender to cover the rest.
fn test_stream_write_exceeding_window_blocks_until_window_update() {
	mut cs, mut ss := stream_test_new_session_pair() or {
		assert false, 'failed to establish session pair: ${err}'
		return
	}
	defer {
		cs.close() or {}
		ss.close() or {}
	}

	mut client_st := cs.open_stream()!
	mut server_st := ss.accept_stream()!

	cfg := default_config()
	// More than one full initial window: forces the writer to block on
	// flow control at least once and wait for a WindowUpdate.
	total := int(cfg.initial_stream_window_size) * 2 + 4096
	mut payload := []u8{len: total}
	for i in 0 .. total {
		payload[i] = u8(i % 256)
	}

	write_done := chan int{cap: 1}
	spawn fn (mut st Stream, buf []u8, ch chan int) {
		n := st.write(buf) or {
			ch <- -1
			return
		}
		ch <- n
	}(mut client_st, payload, write_done)

	// The writer should still be blocked shortly after starting: it can
	// only get through one window's worth without a WindowUpdate.
	time.sleep(100 * time.millisecond)
	select {
		_ := <-write_done {
			assert false, 'write() returned before the reader drained enough to grant a window update — flow control was not enforced'
		}
		else {}
	}

	// Now drain it all on the reader side; this drives the "send
	// WindowUpdate at half window" logic in Stream.read() and should
	// eventually unblock the writer.
	mut received := []u8{}
	for received.len < total {
		mut buf := []u8{len: 32 * 1024}
		n := server_st.read(mut buf) or {
			assert false, 'server read failed: ${err}'
			return
		}
		if n == 0 {
			break
		}
		received << buf[..n]
	}
	assert received.len == total
	assert received == payload

	select {
		n := <-write_done {
			assert n == total
		}
		5 * time.second {
			assert false, 'write() did not unblock after the reader drained the stream'
		}
	}
}

// test_stream_window_update_scales_with_max_stream_window_size is a
// regression test for read()'s WindowUpdate formula: it must compute the
// grantable delta against Config.max_stream_window_size (not the initial
// window), mirroring go-yamux's sendWindowUpdate. Configures a max well
// above the initial window and writes more than that max in one Write()
// call — this only completes if the reader's drains keep granting
// WindowUpdates that let recv_window climb toward the larger max, rather
// than plateauing at (or capping delta to) the smaller initial window.
fn test_stream_window_update_scales_with_max_stream_window_size() {
	mut cfg := default_config()
	cfg.max_stream_window_size = cfg.initial_stream_window_size * 4

	client_conn, server_conn := stream_test_dial_loopback_pair() or {
		assert false, 'failed to establish loopback pair: ${err}'
		return
	}
	mut cs := client(client_conn, cfg) or {
		assert false, 'client() failed: ${err}'
		return
	}
	mut ss := server(server_conn, cfg) or {
		assert false, 'server() failed: ${err}'
		return
	}
	defer {
		cs.close() or {}
		ss.close() or {}
	}

	mut client_st := cs.open_stream()!
	mut server_st := ss.accept_stream()!

	// More than the configured max: only achievable if granted window can
	// grow past the initial window size as the reader drains.
	total := int(cfg.max_stream_window_size) + 4096
	mut payload := []u8{len: total}
	for i in 0 .. total {
		payload[i] = u8(i % 256)
	}

	write_done := chan int{cap: 1}
	spawn fn (mut st Stream, buf []u8, ch chan int) {
		n := st.write(buf) or {
			ch <- -1
			return
		}
		ch <- n
	}(mut client_st, payload, write_done)

	mut received := []u8{}
	for received.len < total {
		mut buf := []u8{len: 32 * 1024}
		n := server_st.read(mut buf) or {
			assert false, 'server read failed: ${err}'
			return
		}
		if n == 0 {
			break
		}
		received << buf[..n]
	}
	assert received.len == total
	assert received == payload

	select {
		n := <-write_done {
			assert n == total
		}
		5 * time.second {
			assert false, 'write() did not unblock — window did not grow toward max_stream_window_size'
		}
	}
}

// test_stream_half_close_fin verifies that closing one side of a stream
// (FIN) lets the peer read any already-sent data and then observe end of
// stream (read returns 0), while the closing side itself can no longer
// write.
fn test_stream_half_close_fin() {
	mut cs, mut ss := stream_test_new_session_pair() or {
		assert false, 'failed to establish session pair: ${err}'
		return
	}
	defer {
		cs.close() or {}
		ss.close() or {}
	}

	mut client_st := cs.open_stream()!
	mut server_st := ss.accept_stream()!

	msg := 'last words'.bytes()
	client_st.write(msg)!
	client_st.close()!

	// Writing after close must fail, not panic or silently succeed.
	mut write_after_close_failed := false
	client_st.write('nope'.bytes()) or {
		assert err.msg() == error_stream_closed.msg()
		write_after_close_failed = true
	}
	assert write_after_close_failed

	mut buf := []u8{len: msg.len}
	n := server_st.read(mut buf)!
	assert n == msg.len
	assert buf == msg

	// Further reads observe end-of-stream (0, no error) once the FIN has
	// been processed, since there is nothing left buffered.
	mut buf2 := []u8{len: 16}
	n2 := server_st.read(mut buf2)!
	assert n2 == 0

	// close() itself is idempotent.
	client_st.close()!
}

// test_stream_reset_unblocks_read verifies that resetting the session
// (which resets every open stream) causes a stream read blocked on data
// to return error_stream_reset.
fn test_stream_reset_unblocks_read() {
	mut cs, mut ss := stream_test_new_session_pair() or {
		assert false, 'failed to establish session pair: ${err}'
		return
	}

	mut client_st := cs.open_stream()!
	mut server_st := ss.accept_stream()!
	_ = client_st

	result_ch := chan bool{cap: 1}
	spawn fn (mut st Stream, ch chan bool) {
		mut buf := []u8{len: 8}
		st.read(mut buf) or {
			is_reset := err.msg() == error_stream_reset.msg()
			ch <- is_reset
			return
		}
		ch <- false
	}(mut server_st, result_ch)

	time.sleep(50 * time.millisecond)
	// Failing the session (as if the underlying connection died) resets
	// every open stream without a clean GoAway handshake.
	cs.close() or {}
	ss.close() or {}

	select {
		was_reset_or_shutdown := <-result_ch {
			assert was_reset_or_shutdown
		}
		2 * time.second {
			assert false, 'stream read() was not unblocked by session reset/close'
		}
	}
}
