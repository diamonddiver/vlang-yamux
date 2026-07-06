module yamux

// frame.v — wire protocol framing for yamux.
//
// Mirrors hashicorp/yamux's spec.md exactly: a fixed 12-byte header, all
// fields big-endian (network order), optionally followed by a Data frame's
// payload bytes.
//
//   0                   1                   2                   3
//   0 1 2 3 4 5 6 7 8 9 0 1 2 3 4 5 6 7 8 9 0 1 2 3 4 5 6 7 8 9 0 1
//  +-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
//  |   Version     |     Type      |            Flags              |
//  +-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
//  |                          Stream ID                            |
//  +-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
//  |                            Length                             |
//  +-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+

// header_size is the fixed byte length of every yamux frame header.
pub const header_size = 12

// protocol_version is the only version this implementation speaks.
pub const protocol_version = u8(0)

// Frame types.
pub const type_data = u8(0x0)
pub const type_window_update = u8(0x1)
pub const type_ping = u8(0x2)
pub const type_go_away = u8(0x3)

// Flag bits (u16 bitmask, may be combined).
pub const flag_syn = u16(0x1)
pub const flag_ack = u16(0x2)
pub const flag_fin = u16(0x4)
pub const flag_rst = u16(0x8)

// GoAway error codes (carried in the length field of a GoAway frame).
pub const go_away_normal = u32(0)
pub const go_away_protocol_error = u32(1)
pub const go_away_internal_error = u32(2)

// Header is the decoded form of a yamux frame header. For Data frames,
// `length` is the number of payload bytes that immediately follow the
// header on the wire. For WindowUpdate frames, `length` is the send-window
// delta. For Ping frames, `length` is the opaque ping value. For GoAway
// frames, `length` is the error code (see go_away_* constants above).
pub struct Header {
pub mut:
	version   u8
	typ       u8
	flags     u16
	stream_id u32
	length    u32
}

// is_type reports whether the header's type field matches `t`.
pub fn (h Header) is_type(t u8) bool {
	return h.typ == t
}

// has_flag reports whether flag `f` is set in the header's flags bitmask.
pub fn (h Header) has_flag(f u16) bool {
	return h.flags & f != 0
}

// encode serializes the header into a new 12-byte, big-endian buffer.
pub fn (h Header) encode() []u8 {
	mut buf := []u8{len: header_size}
	h.encode_into(mut buf)
	return buf
}

// encode_into serializes the header into the first header_size bytes of an
// existing, pre-allocated buffer (which must be at least header_size long).
// Lets hot-path callers (Session.send_frame) reuse a scratch buffer instead
// of allocating a fresh 12-byte slice per frame.
pub fn (h Header) encode_into(mut buf []u8) {
	buf[0] = h.version
	buf[1] = h.typ
	buf[2] = u8(h.flags >> 8)
	buf[3] = u8(h.flags)
	buf[4] = u8(h.stream_id >> 24)
	buf[5] = u8(h.stream_id >> 16)
	buf[6] = u8(h.stream_id >> 8)
	buf[7] = u8(h.stream_id)
	buf[8] = u8(h.length >> 24)
	buf[9] = u8(h.length >> 16)
	buf[10] = u8(h.length >> 8)
	buf[11] = u8(h.length)
}

// decode_header parses a 12-byte big-endian buffer into a Header. It returns
// an error if `buf` is shorter than header_size or if the version byte is
// not the protocol version this implementation speaks.
pub fn decode_header(buf []u8) !Header {
	if buf.len < header_size {
		return error_short_header
	}
	h := Header{
		version:   buf[0]
		typ:       buf[1]
		flags:     (u16(buf[2]) << 8) | u16(buf[3])
		stream_id: (u32(buf[4]) << 24) | (u32(buf[5]) << 16) | (u32(buf[6]) << 8) | u32(buf[7])
		length:    (u32(buf[8]) << 24) | (u32(buf[9]) << 16) | (u32(buf[10]) << 8) | u32(buf[11])
	}
	if h.version != protocol_version {
		return error_invalid_version
	}
	return h
}

// new_header builds a Header from its constituent fields. Convenience
// constructor so callers don't have to build a struct literal by hand.
pub fn new_header(typ u8, flags u16, stream_id u32, length u32) Header {
	return Header{
		version:   protocol_version
		typ:       typ
		flags:     flags
		stream_id: stream_id
		length:    length
	}
}
