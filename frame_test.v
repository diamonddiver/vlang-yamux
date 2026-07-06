module yamux

// frame_test.v — header encode/decode round-trip coverage.

fn test_header_encode_decode_round_trip() {
	h := new_header(type_data, flag_syn | flag_ack, u32(12345), u32(6789))
	buf := h.encode()
	assert buf.len == header_size
	decoded := decode_header(buf) or {
		assert false, 'decode failed: ${err}'
		return
	}
	assert decoded.version == protocol_version
	assert decoded.typ == type_data
	assert decoded.flags == flag_syn | flag_ack
	assert decoded.stream_id == u32(12345)
	assert decoded.length == u32(6789)
	assert decoded.is_type(type_data)
	assert decoded.has_flag(flag_syn)
	assert decoded.has_flag(flag_ack)
	assert !decoded.has_flag(flag_fin)
	assert !decoded.has_flag(flag_rst)
}

fn test_header_encode_decode_zero_values() {
	h := new_header(type_window_update, 0, 0, 0)
	buf := h.encode()
	decoded := decode_header(buf)!
	assert decoded.typ == type_window_update
	assert decoded.flags == 0
	assert decoded.stream_id == 0
	assert decoded.length == 0
}

fn test_header_encode_decode_max_values() {
	h := new_header(type_go_away, u16(0xffff), u32(0xffffffff), u32(0xffffffff))
	buf := h.encode()
	decoded := decode_header(buf)!
	assert decoded.typ == type_go_away
	assert decoded.flags == u16(0xffff)
	assert decoded.stream_id == u32(0xffffffff)
	assert decoded.length == u32(0xffffffff)
}

fn test_header_wire_byte_layout_is_big_endian() {
	h := new_header(type_ping, flag_syn, u32(0x01020304), u32(0x05060708))
	buf := h.encode()
	assert buf == [u8(0), u8(type_ping), 0x00, 0x01, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06,
		0x07, 0x08]
}

fn test_decode_header_rejects_short_buffer() {
	buf := []u8{len: header_size - 1}
	decode_header(buf) or {
		assert err.msg() == error_short_header.msg()
		return
	}
	assert false, 'expected error_short_header'
}

fn test_decode_header_rejects_bad_version() {
	mut buf := new_header(type_data, 0, 1, 0).encode()
	buf[0] = 7 // bogus version
	decode_header(buf) or {
		assert err.msg() == error_invalid_version.msg()
		return
	}
	assert false, 'expected error_invalid_version'
}
