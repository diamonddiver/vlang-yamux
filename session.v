module yamux

import net
import sync
import time

// session.v — a Session multiplexes many logical Streams over one
// already-established net.TcpConn. One dedicated reader thread ("recv
// loop") demultiplexes incoming frames into per-stream state; writers
// (open_stream/Stream.write/close, the keepalive timer, control-frame
// replies) serialize onto the wire through send_frame's write_mu.
//
// Scaling note: this module does not build a general-purpose event loop.
// A high-performance TCP server gets its concurrency from running one
// Session (each with its own reader thread) per accepted connection, not
// from this module multiplexing many raw sockets itself — multiplexing
// many *logical streams over one already-open connection* is a different
// problem from multiplexing many raw sockets in an accept loop.

// session_wait_poll bounds how long accept_stream() waits on its channel
// before re-checking whether the session has been closed. See stream.v's
// stream_wait_poll doc comment for why polling is used instead of relying
// on channel-closed semantics for wakeups.
const session_wait_poll = 100 * time.millisecond

// session_recv_poll bounds how long the recv loop's per-read deadline is set
// to before it re-checks session shutdown state and retries. Kept short
// enough that close() is noticed promptly, long enough to avoid spinning the
// single reader thread in a busy loop.
const session_recv_poll = 200 * time.millisecond

// is_transient_read_err reports whether err represents a retryable,
// non-fatal condition from net's TcpConn.read* methods rather than a real
// I/O failure or EOF. This covers two distinct cases that both mean "no
// data yet / interrupted, keep polling": a configured read deadline
// elapsing (net.err_timed_out_code), and a transient EAGAIN/EWOULDBLOCK/
// EINTR that TcpConn.read_ptr's second recv() call can surface even after
// wait_for_read() reported the socket readable (see vlib net/tcp.c.v's
// read_ptr, which falls through to socket_error(res) in that case —
// socket_error's .code() is then the raw errno, not err_timed_out_code).
fn is_transient_read_err(err IError) bool {
	code := err.code()
	return code == net.err_timed_out_code || code == net.error_eagain
		|| code == net.error_ewouldblock || code == net.error_eintr
}

// C.setsockopt is already declared (identically) by vlib's own net module
// (net/aasocket.c.v) but not exported outside it, so it's redeclared here to
// call directly. See enable_tcp_nodelay's doc comment for why this is needed
// at all.
fn C.setsockopt(fd int, level int, optname int, optval voidptr, optlen u32) int

// enable_tcp_nodelay best-effort disables Nagle's algorithm on the socket at
// handle. This is belt-and-suspenders, not the primary mechanism: vlib
// already sets TCP_NODELAY on every usable conn via
// TcpSocket.set_default_options(), called from net.dial_tcp()/
// TcpListener.accept(). The one gap is TcpListener.accept_only(), which skips
// set_sock() (and therefore set_default_options()) entirely — a conn
// obtained that way would otherwise silently keep Nagle's algorithm enabled
// until (if ever) set_sock() runs, adding latency to yamux's small control
// frames (window updates, pings) in the meantime. Failure here is
// deliberately swallowed: a session must still function correctly (just
// with that added latency) if the underlying platform/socket doesn't
// support this option, so it must not be treated as fatal to session setup.
//
// Takes the socket handle explicitly (rather than a *net.TcpConn) because
// vlib's TcpConn stores the real fd in two different places depending on how
// the conn was constructed: dial_tcp()/accept() populate conn.sock.handle
// (every actual read/write goes through c.sock.handle, per tcp.c.v), while
// accept_only() instead populates the top-level conn.handle (until/unless
// set_sock() later backfills conn.sock) — callers should cover whichever
// field(s) are actually populated for their conn.
fn enable_tcp_nodelay(handle int) {
	value := 1
	unsafe {
		C.setsockopt(handle, C.IPPROTO_TCP, C.TCP_NODELAY, &value, sizeof(int))
	}
}

// socket_buffer_size is the SO_SNDBUF/SO_RCVBUF value best-effort requested
// on a session's socket. Linux's default (~208KB after the kernel's
// well-known doubling of the requested value) is often the limiting factor
// for throughput on anything but a low bandwidth-delay-product link, well
// below what a single yamux connection carrying multiple flow-controlled
// streams can usefully push. 1MB is a modest bump — enough to stop the
// socket buffer from being the bottleneck ahead of yamux's own per-stream
// windows — without requesting so much that many concurrent sessions on one
// host add up to significant kernel memory pressure.
const socket_buffer_size = 1024 * 1024

// tune_socket_buffers best-effort raises the socket's send/receive buffer
// sizes at handle. Same rationale and same swallow-failure contract as
// enable_tcp_nodelay: a session must still function correctly (just with
// the platform's default buffer sizes, possibly capping throughput) if the
// underlying platform refuses or clamps this option, so it must not be
// treated as fatal to session setup. The kernel only ever grows a socket
// buffer via SO_SNDBUF/SO_RCVBUF (never shrinks below its own minimum), so
// requesting a larger-than-default size here is always safe to attempt.
fn tune_socket_buffers(handle int) {
	value := socket_buffer_size
	unsafe {
		C.setsockopt(handle, C.SOL_SOCKET, C.SO_SNDBUF, &value, sizeof(int))
		C.setsockopt(handle, C.SOL_SOCKET, C.SO_RCVBUF, &value, sizeof(int))
	}
}

// max_safe_frame_length is the largest Data-frame Length value this
// implementation will accept off the wire. hdr.length is a full u32 as
// decoded from the wire, but V's `int` is 32-bit signed: casting any value
// >= 2^31 to `int` (as handle_data must, to size a []u8 allocation) silently
// overflows to a negative number, which `[]u8{len: negative}` does not
// panic on — it yields a slice whose reported .len is that negative number,
// and read_exact's `for off < buf.len` loop then does nothing, silently
// failing to consume the peer's real payload bytes and desyncing every
// subsequent frame parsed from the connection. No legitimate peer is ever
// granted anywhere near this much window, so any Length at or above this
// bound is rejected outright, before any allocation or read is attempted.
const max_safe_frame_length = u32(0x7fff_ffff)

@[heap]
pub struct Session {
mut:
	conn      net.TcpConn
	cfg       Config
	is_client bool

	next_id u32
	id_mu   &sync.Mutex = sync.new_mutex()

	streams    map[u32]&Stream
	streams_mu &sync.Mutex = sync.new_mutex()

	accept_ch chan &Stream

	write_mu &sync.Mutex = sync.new_mutex()
	// send_scratch is a reusable header+payload scratch buffer for
	// send_frame, avoiding a per-frame allocation and letting header+payload
	// go out in a single conn.write() call. Guarded by write_mu (grown, not
	// shrunk, if a larger payload is seen).
	send_scratch []u8 = []u8{len: header_size + int(max_frame_payload)}
	// recv_scratch is a reusable header-decode buffer for recv_loop. Safe to
	// reuse across iterations without a lock: recv_loop is the only reader.
	recv_scratch []u8 = []u8{len: header_size}

	state_mu  &sync.Mutex = sync.new_mutex()
	closed    bool
	close_err IError = none

	// recv_thread/keepalive_thread are the handles for new_session's
	// background threads, retained so close() can join them: without this,
	// close() returning gave no guarantee that recv_loop (still reading the
	// now-closed conn) or keepalive_loop had actually exited yet. Only
	// close() (the public, application-initiated shutdown path — never
	// called from recv_loop or keepalive_loop themselves) waits on them;
	// fail() and close_with() must stay non-blocking here since they can run
	// on recv_loop's own thread, and joining it from itself would deadlock.
	recv_thread      thread
	keepalive_thread thread
	// join_mu/threads_joined guard against a second concurrent close() call
	// double-joining recv_thread/keepalive_thread: close_with()'s "already
	// closed" early return gives every concurrent close() caller a success
	// result, not just the first, so without this guard two threads calling
	// close() at the same time would both call thread.wait() (pthread_join
	// under the hood) on the same handle — undefined behavior per POSIX.
	// Serializing on join_mu means only the first caller actually joins;
	// every other concurrent caller blocks on the mutex until that join has
	// completed, then sees threads_joined and returns — so all callers still
	// get close()'s documented "threads have exited" guarantee.
	join_mu       &sync.Mutex = sync.new_mutex()
	threads_joined bool

	ping_id  u32
	pings    map[u32]chan bool
	pings_mu &sync.Mutex = sync.new_mutex()
}

// new_session constructs a Session and starts its background reader
// (and, if enabled, keepalive) threads. Not public — use client()/server()
// in yamux.v.
fn new_session(conn net.TcpConn, cfg Config, is_client bool) !&Session {
	validate_config(cfg)!
	mut c := conn
	// Reads use a bounded session_recv_poll deadline rather than blocking
	// indefinitely: recv_loop/read_exact_polling re-check is_closed() between
	// polls, so a caller-initiated close() is noticed within one poll
	// interval (a closed conn also breaks a blocked read outright). Writes
	// are bounded by connection_write_timeout so a stalled peer can't hang a
	// writer forever.
	c.set_read_timeout(session_recv_poll)
	c.set_write_timeout(cfg.connection_write_timeout)
	// Belt-and-suspenders: see enable_tcp_nodelay's doc comment for why this
	// is needed even though vlib already sets TCP_NODELAY for free on every
	// usable conn from dial_tcp()/accept(). Cover both fd locations
	// best-effort: c.sock.handle is what dial_tcp()/accept() conns actually
	// read/write through, while accept_only() conns (before any later
	// set_sock()) instead only populate the top-level c.handle.
	enable_tcp_nodelay(c.sock.handle)
	tune_socket_buffers(c.sock.handle)
	if c.handle != 0 && c.handle != c.sock.handle {
		enable_tcp_nodelay(c.handle)
		tune_socket_buffers(c.handle)
	}
	mut start_id := u32(1)
	if !is_client {
		start_id = u32(2)
	}
	mut s := &Session{
		conn:      c
		cfg:       cfg
		is_client: is_client
		next_id:   start_id
		accept_ch: chan &Stream{cap: cfg.accept_backlog}
	}
	s.recv_thread = spawn s.recv_loop()
	if cfg.enable_keepalive {
		s.keepalive_thread = spawn s.keepalive_loop()
	}
	return s
}

// is_closed reports whether the session has been shut down (locally,
// by the peer via GoAway, or due to an underlying connection error).
pub fn (mut s Session) is_closed() bool {
	s.state_mu.@lock()
	defer {
		s.state_mu.unlock()
	}
	return s.closed
}

// close_error returns the specific cause the session was closed for (a
// peer GoAway, a keepalive timeout, an underlying connection error, or a
// local caller-initiated close). Only meaningful once is_closed() is true;
// returns the field's zero value (none) if the session is still open. Lets
// a caller distinguish "peer said goodbye" from "connection died" to decide
// whether e.g. reconnecting is sensible.
pub fn (mut s Session) close_error() IError {
	s.state_mu.@lock()
	defer {
		s.state_mu.unlock()
	}
	return s.close_err
}

fn (mut s Session) next_stream_id() u32 {
	s.id_mu.@lock()
	defer {
		s.id_mu.unlock()
	}
	id := s.next_id
	s.next_id += 2
	return id
}

// open_stream opens a new locally-initiated stream: registers it in the
// stream table and sends an initial SYN-flagged, zero-length WindowUpdate
// frame to announce it to the peer (mirrors go-yamux's OpenStream, which
// sends the SYN via a window-update frame rather than waiting for the
// first Write).
pub fn (mut s Session) open_stream() !&Stream {
	if s.is_closed() {
		return error_session_shutdown
	}
	id := s.next_stream_id()
	mut st := new_stream(id, s)
	s.streams_mu.@lock()
	if id in s.streams {
		s.streams_mu.unlock()
		return error_duplicate_stream
	}
	s.streams[id] = st
	s.streams_mu.unlock()
	s.send_frame(new_header(type_window_update, flag_syn, id, 0), []u8{}) or {
		s.remove_stream(id)
		return err
	}
	return st
}

// accept_stream blocks until the peer opens a stream (SYN observed by the
// reader loop) or the session is shut down.
pub fn (mut s Session) accept_stream() !&Stream {
	for {
		select {
			st := <-s.accept_ch {
				return st
			}
			session_wait_poll {
				if s.is_closed() {
					return error_session_shutdown
				}
			}
		}
	}
	return error_session_shutdown
}

// remove_stream deletes a stream from the session's stream table once it
// is fully closed (both directions FIN'd, or reset). Safe to call more
// than once for the same id.
fn (mut s Session) remove_stream(id u32) {
	s.streams_mu.@lock()
	s.streams.delete(id)
	s.streams_mu.unlock()
}

fn (mut s Session) get_stream(id u32) ?&Stream {
	s.streams_mu.@lock()
	defer {
		s.streams_mu.unlock()
	}
	if id in s.streams {
		return unsafe { s.streams[id] }
	}
	return none
}

// get_or_create_stream resolves the Stream a Data/WindowUpdate frame
// applies to: an existing entry, or (if the SYN flag is set) a newly
// accepted one pushed to accept_ch. Returns none if the frame should be
// silently ignored (e.g. a late frame for an id we've already torn down,
// or a non-SYN frame for an unknown id).
// Returns a nil &Stream (unsafe { nil }) — checked by callers via
// `if st == unsafe { nil }` — when the frame should be silently ignored.
fn (mut s Session) get_or_create_stream(hdr Header) !&Stream {
	if existing := s.get_stream(hdr.stream_id) {
		if hdr.has_flag(flag_syn) {
			return error_duplicate_stream
		}
		return existing
	}
	if !hdr.has_flag(flag_syn) {
		// Late frame for a stream we've already torn down, or a bogus
		// frame for an id we never allocated. Not fatal to the session.
		return unsafe { nil }
	}
	s.streams_mu.@lock()
	// Re-check is_closed() under streams_mu, right before inserting: close()
	// (via close_with()/fail()) sets closed=true (under state_mu) strictly
	// before it acquires streams_mu to snapshot-and-clear the stream table in
	// reset_all_streams(). So if we observe is_closed()==false here, either
	// reset_all_streams() hasn't run yet (in which case it will still see —
	// and reset — the stream we're about to insert, since it also needs
	// streams_mu next), or the session is genuinely still open. If we
	// observe is_closed()==true, reset_all_streams() may already have swept
	// the table, so we must refuse to insert — otherwise the new stream
	// would become a permanent orphan that nothing ever resets and that
	// accept_stream() could still hand to the application after close().
	if s.is_closed() {
		s.streams_mu.unlock()
		return error_session_shutdown
	}
	mut st := new_stream(hdr.stream_id, s)
	s.streams[hdr.stream_id] = st
	s.streams_mu.unlock()
	// Try to place the stream on the pending-accept queue *before*
	// acknowledging it to the peer: if accept_ch (capacity
	// cfg.accept_backlog) is full, the backlog of unaccepted inbound
	// streams is genuinely exhausted, so we reject this SYN with an RST
	// instead. Sending the ACK only in the success branch avoids a peer
	// ever observing an ACK immediately followed by an RST for the same
	// stream id. This is the sole backlog enforcement point — it bounds
	// pending-accept depth specifically, not total concurrent stream count
	// (s.streams also holds already-accepted, long-lived streams that must
	// not count against this limit).
	select {
		s.accept_ch <- st {
			// Acknowledge acceptance (any frame with ACK set counts, per
			// spec; we use a dedicated zero-delta WindowUpdate rather than
			// piggy-backing on the application's first write for
			// simplicity).
			s.send_frame(new_header(type_window_update, flag_ack, hdr.stream_id, 0), []u8{}) or {}
		}
		else {
			s.send_frame(new_header(type_window_update, flag_rst, hdr.stream_id, 0), []u8{}) or {}
			s.remove_stream(hdr.stream_id)
			return unsafe { nil }
		}
	}
	return st
}

// send_frame serializes hdr (and payload, if any) onto the wire, holding
// write_mu so concurrent writers (streams, keepalive, control-frame
// replies) don't interleave a header with someone else's payload. Any
// underlying connection error fails the whole session (see fail()) rather
// than being silently dropped.
fn (mut s Session) send_frame(hdr Header, payload []u8) ! {
	if s.is_closed() {
		return error_session_shutdown
	}
	s.write_mu.@lock()
	defer {
		s.write_mu.unlock()
	}
	// Re-check after acquiring write_mu: fail()/close_with() hold write_mu
	// while sending their GoAway and closing the connection (see
	// write_frame_raw), so a writer that passed the check above only to
	// block on write_mu could otherwise race a conn.write() against — or
	// immediately after — the unsynchronized conn.close() that used to
	// follow. The lock now serializes the two, and this re-check makes sure
	// a writer that was merely queued behind the close backs off instead of
	// writing to an already-closed connection.
	if s.is_closed() {
		return error_session_shutdown
	}
	total := header_size + payload.len
	if s.send_scratch.len < total {
		s.send_scratch = []u8{len: total}
	}
	hdr.encode_into(mut s.send_scratch)
	if payload.len > 0 {
		copy(mut s.send_scratch[header_size..total], payload)
	}
	s.conn.write(s.send_scratch[..total]) or {
		s.fail(err)
		return err
	}
}

// write_frame_raw serializes and writes a frame directly, bypassing
// send_frame's is_closed() guard, then closes the underlying connection —
// all while holding write_mu. Used only for the best-effort GoAway sent from
// close_with()/fail() while the session is in the middle of transitioning to
// closed — at that point send_frame would (correctly, for every other
// caller) refuse to put anything on the wire, but the GoAway itself must
// still go out. Errors from the write are intentionally ignored: this is a
// best-effort courtesy to the peer during shutdown, not a load-bearing
// operation, and the caller is already tearing the connection down.
//
// Closing the connection here, under write_mu, rather than separately and
// unsynchronized in the caller, is load-bearing: it ensures conn.close()
// happens-after this write and, combined with send_frame's post-lock
// is_closed() re-check, prevents a concurrent writer that was merely queued
// behind write_mu from writing to the connection after (or racing with) its
// close.
fn (mut s Session) write_frame_raw(hdr Header, payload []u8) {
	s.write_mu.@lock()
	defer {
		s.write_mu.unlock()
	}
	total := header_size + payload.len
	mut buf := []u8{len: total}
	hdr.encode_into(mut buf)
	for i in 0 .. payload.len {
		buf[header_size + i] = payload[i]
	}
	s.conn.write(buf) or {}
	s.conn.close() or {}
}

// read_exact fills buf starting at (and updating) `off`, so a caller that
// retries after a timeout error can resume from exactly where the previous
// call left off instead of re-issuing the read from position 0. Bytes
// already pulled off the socket before a timeout fires are real progress —
// re-reading from 0 on the next call would silently drop them and desync
// the frame stream (see recv_loop's doc comment). Callers that don't need
// to resume across calls (a single self-contained read) can just pass a
// fresh `mut off := 0` each time.
fn (mut s Session) read_exact(mut buf []u8, off &int) ! {
	for *off < buf.len {
		mut chunk := unsafe { buf[*off..] }
		n := s.conn.read(mut chunk) or {
			if is_transient_read_err(err) {
				// A per-read deadline elapsing (or a transient EAGAIN/
				// EWOULDBLOCK/EINTR) is routine (see session_recv_poll) — not
				// a connection failure. Report it back to the caller without
				// tearing the session down; read_exact_polling is what turns
				// this into a "retry unless closed" loop for every caller
				// that needs one. `off` has already been advanced past any
				// bytes consumed before the error, so the caller can resume
				// this exact read on its next call.
				return err
			}
			s.fail(err)
			return err
		}
		if n == 0 {
			s.fail(error_session_shutdown)
			return error_session_shutdown
		}
		unsafe {
			*off += n
		}
	}
}

// read_exact_polling wraps read_exact with a "bounded deadline is routine,
// not fatal" retry loop, used for every read of frame *content* (payload
// bytes, whether delivered to a stream or drained via discard_payload) and,
// via recv_loop, the frame header itself: otherwise a payload or header that
// simply trickles in with >200ms gaps between TCP segments looks identical,
// to the caller, to a genuine connection failure, and takes the whole
// session down with it (see handle_data's `!` propagation into recv_loop's
// s.fail(err)). Only a closed session turns a timeout into a real error
// here. Note that while the session stays open this retries a transient
// timeout indefinitely, so a peer that stalls mid-frame is bounded in
// practice only by keepalive — with enable_keepalive=false the single
// reader thread can block until the connection actually errors.
fn (mut s Session) read_exact_polling(mut buf []u8, off &int) ! {
	for {
		s.read_exact(mut buf, off) or {
			if is_transient_read_err(err) {
				if s.is_closed() {
					return err
				}
				continue
			}
			return err
		}
		return
	}
}

// recv_loop is the session's single dedicated reader thread: it decodes
// frames off the wire and demultiplexes them to the right stream (or
// handles them at the session level for stream id 0).
fn (mut s Session) recv_loop() {
	// hdr_off tracks progress into s.recv_scratch across read_exact_polling
	// calls for the in-flight header. It must live outside the loop body (not
	// be reset to 0 on every iteration) so that a timeout which fires after a
	// partial header has already been read off the socket doesn't lose those
	// bytes: read_exact_polling threads &hdr_off through to read_exact, which
	// resumes from hdr_off instead of re-reading from 0 (which would desync
	// every frame parsed afterwards). It's reset to 0 only once a full header
	// has actually been read.
	mut hdr_off := 0
	for {
		s.read_exact_polling(mut s.recv_scratch, &hdr_off) or { return }
		hdr_off = 0
		hdr := decode_header(s.recv_scratch) or {
			s.fail(err)
			return
		}
		if hdr.stream_id == 0 {
			s.handle_session_frame(hdr) or {
				s.fail(err)
				return
			}
			continue
		}
		match hdr.typ {
			type_data {
				s.handle_data(hdr) or {
					s.fail(err)
					return
				}
			}
			type_window_update {
				s.handle_window_update(hdr) or {
					s.fail(err)
					return
				}
			}
			else {
				s.fail(error_unexpected_frame_type)
				return
			}
		}
	}
}

fn (mut s Session) handle_session_frame(hdr Header) ! {
	match hdr.typ {
		type_ping {
			s.handle_ping(hdr)!
		}
		type_go_away {
			s.close_with(error_go_away) or {}
			return error_go_away
		}
		else {
			return error_unexpected_frame_type
		}
	}
}

fn (mut s Session) handle_ping(hdr Header) ! {
	if hdr.has_flag(flag_syn) {
		s.send_frame(new_header(type_ping, flag_ack, 0, hdr.length), []u8{})!
		return
	}
	if hdr.has_flag(flag_ack) {
		s.pings_mu.@lock()
		ch := s.pings[hdr.length] or {
			s.pings_mu.unlock()
			return
		}
		s.pings.delete(hdr.length)
		s.pings_mu.unlock()
		select {
			ch <- true {}
			else {}
		}
	}
}

// discard_payload drains `length` bytes off the wire without materializing
// them all in one allocation, used when a Data frame's payload must be kept
// in sync with the frame stream but isn't going to be delivered to any
// stream (stream unknown/torn down, or reset). Reads in small fixed-size
// chunks, so `length` (up to max_safe_frame_length, i.e. up to ~2GiB) never
// drives a single huge allocation.
fn (mut s Session) discard_payload(length u32) ! {
	mut remaining := length
	mut buf := []u8{len: 4096}
	for remaining > 0 {
		chunk := if remaining < u32(buf.len) { int(remaining) } else { buf.len }
		mut slice := unsafe { buf[..chunk] }
		mut off := 0
		s.read_exact_polling(mut slice, &off)!
		remaining -= u32(chunk)
	}
}

fn (mut s Session) handle_data(hdr Header) ! {
	if hdr.length > max_safe_frame_length {
		// See max_safe_frame_length's doc comment: reject before any
		// allocation/read is attempted, rather than let int(hdr.length)
		// silently overflow negative and desync the frame stream.
		return error_recv_window_exceeded
	}
	mut st := s.get_or_create_stream(hdr)!
	if st == unsafe { nil } {
		// Late frame for a torn-down/unknown stream: still must drain
		// hdr.length payload bytes off the wire to stay in sync with frame
		// boundaries for the next header read.
		if hdr.length > 0 {
			s.discard_payload(hdr.length)!
		}
		return
	}
	if hdr.has_flag(flag_rst) {
		if hdr.length > 0 {
			s.discard_payload(hdr.length)!
		}
		st.on_reset()
		return
	}
	// Check the actual granted recv_window *before* allocating or reading
	// the payload off the wire, so an oversized Data frame is rejected up
	// front (paying only the cost of draining it, via discard_payload, in
	// small bounded chunks) instead of first allocating and blocking on a
	// full read of however many bytes the peer claims to be sending.
	if hdr.length > st.recv_window_snapshot() {
		if hdr.length > 0 {
			s.discard_payload(hdr.length) or {}
		}
		return error_recv_window_exceeded
	}
	mut payload := []u8{}
	if hdr.length > 0 {
		payload = []u8{len: int(hdr.length)}
		mut off := 0
		s.read_exact_polling(mut payload, &off)!
	}
	st.on_data(payload, hdr.has_flag(flag_fin))!
}

fn (mut s Session) handle_window_update(hdr Header) ! {
	mut st := s.get_or_create_stream(hdr)!
	if st == unsafe { nil } {
		return
	}
	if hdr.has_flag(flag_rst) {
		st.on_reset()
		return
	}
	st.on_window_update(hdr.length, hdr.has_flag(flag_fin))!
}

// keepalive_loop periodically pings the peer and expects a timely pong;
// if none arrives in time the session is treated as dead.
//
// Sleeps in bounded session_wait_poll increments (like accept_stream()'s
// polling loop) rather than a single time.sleep(keepalive_interval), so a
// close() is noticed within one poll interval instead of potentially
// lingering for up to a full (and possibly very large, user-configured)
// keepalive_interval before this thread exits.
fn (mut s Session) keepalive_loop() {
	mut elapsed := time.Duration(0)
	for {
		if s.is_closed() {
			return
		}
		time.sleep(session_wait_poll)
		elapsed += session_wait_poll
		if elapsed < s.cfg.keepalive_interval {
			continue
		}
		elapsed = 0
		if s.is_closed() {
			return
		}
		s.ping_id_mu_next() or { continue }
	}
}

fn (mut s Session) ping_id_mu_next() ! {
	s.pings_mu.@lock()
	id := s.ping_id
	s.ping_id++
	ch := chan bool{cap: 1}
	s.pings[id] = ch
	s.pings_mu.unlock()
	s.send_frame(new_header(type_ping, flag_syn, 0, id), []u8{}) or {
		s.pings_mu.@lock()
		s.pings.delete(id)
		s.pings_mu.unlock()
		return err
	}
	// The `1 *` here is load-bearing, not decorative: V's select-branch
	// timeout check requires a primitive integer type, and a bare
	// `time.Duration`-typed variable (unlike a `<n> * time.<unit>`
	// literal expression) fails that check even though Duration is
	// itself an i64 alias — multiplying collapses it to the underlying
	// primitive type the checker accepts. See select_bad_key tests /
	// checker.v's select_expr for the exact rule.
	timeout := 1 * s.cfg.keepalive_timeout
	select {
		_ := <-ch {
			return
		}
		timeout {
			s.pings_mu.@lock()
			s.pings.delete(id)
			s.pings_mu.unlock()
			s.close_with(error_keepalive_timeout) or {}
			return error_keepalive_timeout
		}
	}
}

// protocol_error_codes lists the .code() of every error that represents a
// protocol violation by the peer, as opposed to a local I/O failure or an
// ordinary shutdown. Classification is by numeric code (see errors.v), not
// by comparing .msg() text: a message is for humans and isn't a stable
// identity to match on.
const protocol_error_codes = [
	error_short_header.code(),
	error_invalid_version.code(),
	error_recv_window_exceeded.code(),
	error_send_window_overflow.code(),
	error_duplicate_stream.code(),
	error_unexpected_frame_type.code(),
]!

// go_away_code_for classifies a failure cause for the GoAway frame's error
// code: protocol violations by the peer (bad header, window/id violations,
// unexpected frame type) get go_away_protocol_error; everything else
// (local I/O errors, session shutdown) gets go_away_internal_error.
fn go_away_code_for(cause IError) u32 {
	if cause.code() in protocol_error_codes {
		return go_away_protocol_error
	}
	return go_away_internal_error
}

// go_away_code_for_close classifies the GoAway error code for close_with()'s
// callers, which (unlike fail()) include the ordinary graceful
// caller-initiated close(): that case (error_session_shutdown) must still
// report go_away_normal on the wire, while every other cause close_with() is
// given (e.g. a keepalive timeout, or echoing a peer's own GoAway) should be
// classified the same way fail() would classify a comparable failure, rather
// than always claiming a normal shutdown regardless of cause.
fn go_away_code_for_close(cause IError) u32 {
	if cause.code() == error_session_shutdown.code() {
		return go_away_normal
	}
	return go_away_code_for(cause)
}

// fail marks the session closed due to an internal/connection error (not
// a caller-initiated close), best-effort sends a GoAway carrying a
// protocol/internal error code classifying the cause, and closes the
// underlying connection. The triggering error becomes every subsequent
// operation's error, so it is never silently dropped — only deferred to
// the next caller that observes is_closed()/gets this error back.
fn (mut s Session) fail(cause IError) {
	s.state_mu.@lock()
	if s.closed {
		s.state_mu.unlock()
		return
	}
	s.closed = true
	s.close_err = cause
	s.state_mu.unlock()
	// Sent via write_frame_raw (not send_frame): s.closed is already true
	// above, so send_frame's is_closed() guard would otherwise swallow this
	// unconditionally and the GoAway would never reach the wire.
	// write_frame_raw also closes the underlying connection (under write_mu)
	// as part of this same call.
	s.write_frame_raw(new_header(type_go_away, 0, 0, go_away_code_for(cause)), []u8{})
	s.reset_all_streams()
}

fn (mut s Session) reset_all_streams() {
	s.streams_mu.@lock()
	ids := s.streams.keys()
	mut victims := []&Stream{}
	for id in ids {
		victims << unsafe { s.streams[id] }
	}
	s.streams = map[u32]&Stream{}
	s.streams_mu.unlock()
	for mut st in victims {
		st.on_reset()
	}
}

// close_with is the shared implementation behind close() and internal
// failure paths that already know the reason.
fn (mut s Session) close_with(cause IError) ! {
	s.state_mu.@lock()
	if s.closed {
		s.state_mu.unlock()
		return
	}
	s.closed = true
	s.close_err = cause
	s.state_mu.unlock()
	// Best-effort GoAway, sent via write_frame_raw (not send_frame): s.closed
	// is already true above, so send_frame's is_closed() guard would
	// otherwise always refuse to send it — this was previously dead code.
	// write_frame_raw also closes the underlying connection (under write_mu)
	// as part of this same call. The GoAway code reflects the actual cause
	// (see go_away_code_for_close) rather than always claiming a normal
	// shutdown.
	s.write_frame_raw(new_header(type_go_away, 0, 0, go_away_code_for_close(cause)), []u8{})
	s.reset_all_streams()
}

// close gracefully shuts the session down: sends a best-effort GoAway,
// closes the underlying connection, resets every open stream, and causes
// any thread blocked in accept_stream()/Stream.read()/Stream.write() to
// unblock with error_session_shutdown. Does not return until the session's
// background recv_loop (and keepalive_loop, if enabled) have actually
// exited, so a caller that has close()'d a session can rely on nothing else
// touching its underlying connection afterwards.
pub fn (mut s Session) close() ! {
	s.close_with(error_session_shutdown)!
	s.join_mu.@lock()
	defer {
		s.join_mu.unlock()
	}
	if s.threads_joined {
		return
	}
	s.threads_joined = true
	s.recv_thread.wait()
	if s.cfg.enable_keepalive {
		s.keepalive_thread.wait()
	}
}
