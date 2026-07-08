module yamux

// errors.v — distinct, named error values for yamux. Library code must
// return these explicitly (via `!`) rather than panicking, and must never
// silently swallow a non-nil error from the underlying connection.
//
// Every error below carries a unique .code() (via error_with_code) rather
// than relying on go_away_code_for/go_away_code_for_close matching on
// .msg() text: a plain error('...') string is meant for humans and isn't a
// stable identity — two errors could coincidentally share a message, or a
// message could be edited later without the classification logic being
// updated to match. The numeric code is the actual identity check.

// error_stream_reset is returned to a caller blocked on a stream's read or
// write when the peer (or we) sent an RST for that stream.
pub const error_stream_reset = error_with_code('yamux: stream reset', 1)

// error_session_shutdown is returned by Session/Stream operations once the
// session has been closed, including to any goroutine/thread that was
// blocked in Accept()/Open()/a stream read or write at the time of close.
pub const error_session_shutdown = error_with_code('yamux: session shut down', 2)

// error_connection_write_timeout is returned when a write to the underlying
// connection does not complete within the configured
// connection_write_timeout.
pub const error_connection_write_timeout = error_with_code('yamux: connection write timed out', 3)

// error_invalid_version is returned when a decoded frame header carries a
// protocol version byte other than the one this implementation speaks.
pub const error_invalid_version = error_with_code('yamux: invalid protocol version', 4)

// error_unexpected_frame_type is returned when a decoded frame header's
// type field does not match any known frame type.
pub const error_unexpected_frame_type = error_with_code('yamux: unexpected frame type', 5)

// error_duplicate_stream is returned when a peer attempts to open (SYN) a
// stream ID that already exists in the session's stream table.
pub const error_duplicate_stream = error_with_code('yamux: duplicate stream id, already exists', 6)

// error_recv_window_exceeded is returned when a peer sends Data payload
// bytes beyond what the receive window it was granted allows — a flow
// control protocol violation by the peer.
pub const error_recv_window_exceeded = error_with_code('yamux: receive window exceeded', 7)

// error_short_header is returned when decode_header is given fewer than
// header_size bytes.
pub const error_short_header = error_with_code('yamux: short frame header', 8)

// error_stream_closed is returned by operations on a stream that has
// already been fully closed (both directions FIN'd, or RST).
pub const error_stream_closed = error_with_code('yamux: stream closed', 9)

// error_timeout is returned when a blocking operation exceeds its
// configured timeout (e.g. a stream write blocked on flow control).
pub const error_timeout = error_with_code('yamux: timeout', 10)

// error_invalid_config is returned by validate_config when a Config value
// fails sanity checks.
pub const error_invalid_config = error_with_code('yamux: invalid configuration', 11)

// error_go_away is returned when the session receives a GoAway frame from
// the peer, indicating the peer is terminating the session.
pub const error_go_away = error_with_code('yamux: received go away', 12)

// error_keepalive_timeout is returned/used internally when a keepalive
// Ping does not receive a matching Pong within the configured timeout,
// causing the session to be treated as dead.
pub const error_keepalive_timeout = error_with_code('yamux: keepalive timeout, session considered dead',
	13)

// error_send_window_overflow is returned when a peer's WindowUpdate delta
// would overflow the stream's send_window counter (u32) — a flow control
// protocol violation by the peer, treated the same as error_recv_window_exceeded
// for GoAway classification purposes.
pub const error_send_window_overflow = error_with_code('yamux: send window update would overflow',
	14)
