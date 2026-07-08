module yamux

import sync
import time

// stream.v — a single logical, flow-controlled stream multiplexed over a
// Session's underlying connection.
//
// A Stream is created either by Session.open_stream() (locally initiated,
// sends an initial SYN-flagged WindowUpdate frame) or by the session's
// reader thread when it observes a SYN-flagged frame for an unknown stream
// id (remotely initiated, surfaced to the application via
// Session.accept_stream()).
//
// Simplification vs go-yamux: rather than a shared buffer + condition
// variable, each Stream uses a small (cap 1) "doorbell" channel per
// direction (read_notify / write_notify) plus a bounded poll interval
// (stream_wait_poll) as a belt-and-braces wakeup. This avoids relying on
// V's channel-closed semantics for broadcast-style wakeups (V 0.4.8's
// channel-close behavior for this use case wasn't a good enough fit to
// depend on for a v1 POC) at the cost of up to one poll interval of extra
// latency when unblocking a reader/writer on session close or peer RST.

// stream_wait_poll bounds how long a blocked read()/write() waits on its
// notify channel before re-checking stream/session state. Purely a liveness
// backstop — the notify channel wakes it immediately in the common case.
const stream_wait_poll = 100 * time.millisecond

// max_frame_payload is the largest Data payload this implementation will
// put in a single frame when writing. Not part of the wire protocol (any
// length up to the peer's granted window is legal) — purely a local
// chunking choice trading off two costs: too small and a bulk Write()
// pays a write_mu acquisition + conn.write() syscall + frame header for
// every 64KB, dominating throughput on fast connections; too large and one
// stream can monopolize the shared connection for longer, delaying other
// streams' frames. 256KB keeps per-frame overhead low for bulk transfers
// while still bounding worst-case head-of-line delay to a single 256KB
// write at typical LAN/WAN bandwidths.
const max_frame_payload = u32(256 * 1024)

// max_u32 is the largest value a u32 can hold, used to bounds-check
// WindowUpdate deltas before adding them to send_window so a malformed or
// malicious peer can't silently wrap the counter.
const max_u32 = u32(4294967295)

@[heap]
pub struct Stream {
mut:
	id      u32
	session &Session
	mu      &sync.Mutex = sync.new_mutex()

	// send_window is how many more payload bytes we are currently allowed
	// to send to the peer without waiting for a WindowUpdate from them.
	send_window u32
	// recv_window is how many more payload bytes the peer is currently
	// allowed to send us without waiting for a WindowUpdate from us.
	recv_window u32
	// max is this stream's configured max window size (Config's
	// max_stream_window_size). Mirrors go-yamux's sendWindowUpdate, which
	// computes the WindowUpdate delta and "send at half" threshold against
	// the configured max, not the initial window — see read() below.
	max u32

	// recv_buf holds bytes decoded off the wire but not yet returned to
	// the application via read().
	recv_buf []u8
	// recv_off is a read cursor into recv_buf: bytes at indices
	// [0, recv_off) have already been copied out to the application. Using
	// a cursor instead of re-slicing+cloning recv_buf on every read() call
	// avoids an O(remaining bytes) copy per call; recv_buf is compacted
	// (or reset) only once recv_off passes half its length, or it fully
	// drains. See read() below.
	recv_off int

	local_fin  bool
	remote_fin bool
	reset      bool
	// finalized is set once the stream has been removed from the
	// session's stream table, so we only remove it once.
	finalized bool

	read_notify  chan bool = chan bool{cap: 1}
	write_notify chan bool = chan bool{cap: 1}
}

// id returns this stream's wire stream id.
pub fn (st Stream) id() u32 {
	return st.id
}

// new_stream constructs a Stream in its initial (not yet finalized) state.
// Not public — streams are only created via Session.open_stream() /
// the session's reader thread accepting an inbound SYN.
fn new_stream(id u32, session &Session) &Stream {
	return &Stream{
		id:          id
		session:     session
		send_window: session.cfg.initial_stream_window_size
		recv_window: session.cfg.initial_stream_window_size
		max:         session.cfg.max_stream_window_size
	}
}

// recv_window_snapshot returns the current recv_window under lock. Used by
// Session.handle_data to reject an oversized Data frame against this
// stream's actual granted window *before* allocating/reading its payload
// off the wire.
fn (mut st Stream) recv_window_snapshot() u32 {
	st.mu.@lock()
	defer {
		st.mu.unlock()
	}
	return st.recv_window
}

fn (mut st Stream) notify_read() {
	select {
		st.read_notify <- true {}
		else {}
	}
}

fn (mut st Stream) notify_write() {
	select {
		st.write_notify <- true {}
		else {}
	}
}

// on_data is called by the session's reader thread when a Data (or
// WindowUpdate — window updates carry no payload but may still set FIN)
// frame arrives for this stream.
fn (mut st Stream) on_data(payload []u8, fin bool) ! {
	st.mu.@lock()
	if payload.len > 0 {
		if u32(payload.len) > st.recv_window {
			st.mu.unlock()
			return error_recv_window_exceeded
		}
		st.recv_window -= u32(payload.len)
		st.recv_buf << payload
	}
	if fin {
		st.remote_fin = true
	}
	do_finalize := st.maybe_finalize_locked()
	st.mu.unlock()
	if do_finalize {
		st.session.remove_stream(st.id)
	}
	st.notify_read()
}

// on_window_update is called by the session's reader thread when a
// WindowUpdate frame increases our send window (and/or carries FIN). Returns
// error_send_window_overflow (a protocol violation by the peer) if delta
// would overflow send_window's u32 counter, rather than silently wrapping it.
fn (mut st Stream) on_window_update(delta u32, fin bool) ! {
	st.mu.@lock()
	if delta > max_u32 - st.send_window {
		st.mu.unlock()
		return error_send_window_overflow
	}
	st.send_window += delta
	if fin {
		st.remote_fin = true
	}
	do_finalize := st.maybe_finalize_locked()
	st.mu.unlock()
	if do_finalize {
		st.session.remove_stream(st.id)
	}
	st.notify_write()
	st.notify_read()
}

// on_reset is called by the session's reader thread when an RST frame
// arrives for this stream.
fn (mut st Stream) on_reset() {
	st.mu.@lock()
	st.reset = true
	st.mu.unlock()
	st.session.remove_stream(st.id)
	st.notify_read()
	st.notify_write()
}

// maybe_finalize_locked reports whether the stream is now fully closed
// (both directions FIN'd) and not yet removed from the session's stream
// table; callers must hold st.mu and, if this returns true, must call
// session.remove_stream(st.id) after unlocking.
fn (mut st Stream) maybe_finalize_locked() bool {
	if st.finalized {
		return false
	}
	if (st.local_fin && st.remote_fin) || st.reset {
		st.finalized = true
		return true
	}
	return false
}

// read reads up to buf.len bytes into buf, blocking until at least one
// byte is available, the stream's remote side has sent FIN (returns 0,
// none — end of stream), the stream was reset (error_stream_reset), or the
// session is shut down (error_session_shutdown).
pub fn (mut st Stream) read(mut buf []u8) !int {
	if buf.len == 0 {
		return 0
	}
	timeout := st.session.cfg.stream_read_timeout
	start := time.now()
	for {
		st.mu.@lock()
		avail := st.recv_buf.len - st.recv_off
		if avail > 0 {
			mut n := buf.len
			if avail < n {
				n = avail
			}
			for i in 0 .. n {
				buf[i] = st.recv_buf[st.recv_off + i]
			}
			st.recv_off += n
			if st.recv_off == st.recv_buf.len {
				// Fully drained: reset to an empty buffer rather than
				// carrying forward a fully-consumed backing array.
				st.recv_buf = []u8{}
				st.recv_off = 0
			} else if st.recv_off > st.recv_buf.len / 2 {
				// Consumed prefix has grown past half the buffer: compact
				// once here instead of paying an O(remaining) copy on every
				// single read() call.
				st.recv_buf = st.recv_buf[st.recv_off..].clone()
				st.recv_off = 0
			}
			// Mirrors go-yamux's sendWindowUpdate formula and ceiling:
			// delta = (max - buf_len) - recv_window, sent once it reaches
			// at least half of max, to avoid WindowUpdate chatter on every
			// small read(). Unlike go-yamux, `max` here is the statically
			// configured max_stream_window_size with no RTT/epoch
			// autotuning that grows it gradually — so with defaults
			// (initial 256KB, max 16MB) the very first read that drains
			// recv_buf can already compute a candidate >= max/2 and jump
			// recv_window straight to ~max. Net effect: a peer can buffer
			// up to max_stream_window_size unread bytes per stream (and
			// N * max across N concurrent streams) almost immediately, not
			// only after sustained throughput — size
			// max_stream_window_size with that per-stream and aggregate
			// memory footprint in mind.
			buf_len := u32(st.recv_buf.len - st.recv_off)
			max := st.max
			mut delta := u32(0)
			if buf_len <= max && st.recv_window <= max - buf_len {
				// Guards the subtraction below against underflow, which the
				// unguarded Go formula is theoretically exposed to (a
				// legitimate peer never drives buf_len/recv_window out of
				// range here, but a malformed/pathological one might): clamp
				// to "no window update" rather than wrap.
				candidate := (max - buf_len) - st.recv_window
				if candidate >= max / 2 {
					delta = candidate
					st.recv_window += delta
				}
			}
			st.mu.unlock()
			if delta > 0 {
				// Best-effort: a failure here means the underlying
				// connection is broken, which send_frame already surfaces
				// by marking the whole session shut down (see
				// Session.fail) — the error is not silently dropped, it
				// becomes the session's terminal error and will be
				// returned to every subsequent call.
				st.session.send_frame(new_header(type_window_update, 0, st.id, delta), []u8{}) or {}
			}
			return n
		}
		if st.reset {
			st.mu.unlock()
			return error_stream_reset
		}
		if st.remote_fin {
			st.mu.unlock()
			return 0
		}
		st.mu.unlock()
		if st.session.is_closed() {
			return error_session_shutdown
		}
		if timeout > 0 && time.since(start) >= timeout {
			return error_timeout
		}
		select {
			_ := <-st.read_notify {}
			stream_wait_poll {}
		}
	}
	return error_session_shutdown
}

// write sends buf to the peer, blocking as needed on flow control (the
// peer's granted receive window) until all of buf has been sent, the
// stream is reset, or the session is shut down.
pub fn (mut st Stream) write(buf []u8) !int {
	mut sent := 0
	timeout := st.session.cfg.stream_write_timeout
	start := time.now()
	for sent < buf.len {
		mut chunk_len := u32(0)
		for {
			st.mu.@lock()
			if st.reset {
				st.mu.unlock()
				return error_stream_reset
			}
			if st.local_fin {
				st.mu.unlock()
				return error_stream_closed
			}
			if st.send_window > 0 {
				remaining := u32(buf.len - sent)
				chunk_len = if remaining < st.send_window { remaining } else { st.send_window }
				if chunk_len > max_frame_payload {
					chunk_len = max_frame_payload
				}
				st.send_window -= chunk_len
				st.mu.unlock()
				break
			}
			st.mu.unlock()
			if st.session.is_closed() {
				return error_session_shutdown
			}
			if timeout > 0 && time.since(start) >= timeout {
				return error_timeout
			}
			select {
				_ := <-st.write_notify {}
				stream_wait_poll {}
			}
		}
		payload := buf[sent..sent + int(chunk_len)]
		st.session.send_frame(new_header(type_data, 0, st.id, chunk_len), payload)!
		sent += int(chunk_len)
	}
	return sent
}

// close half-closes the stream by sending a FIN-flagged WindowUpdate frame.
// Idempotent: closing an already-closed or reset stream is a no-op.
pub fn (mut st Stream) close() ! {
	st.mu.@lock()
	if st.local_fin || st.reset {
		st.mu.unlock()
		return
	}
	st.local_fin = true
	do_finalize := st.maybe_finalize_locked()
	st.mu.unlock()
	st.session.send_frame(new_header(type_window_update, flag_fin, st.id, 0), []u8{})!
	if do_finalize {
		st.session.remove_stream(st.id)
	}
}
