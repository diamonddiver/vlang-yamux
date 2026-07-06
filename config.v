module yamux

import time

// config.v — tunables for a Session, mirroring go-yamux's Config/VerifyConfig.

// floor below which a stream window is nonsensical (avoids pathological
// tiny windows that would cause constant WindowUpdate chatter).
const min_stream_window_size = u32(256 * 1024)

// Config controls the behavior of a Session. Use default_config() to get
// sane defaults, then override individual fields before passing it to
// client() / server().
pub struct Config {
pub mut:
	// accept_backlog is the maximum number of pending inbound streams
	// buffered before accept_stream() is called to drain them.
	accept_backlog int = 256
	// enable_keepalive, when true, causes the session to periodically send
	// a Ping and expect a timely Pong; if none arrives within
	// keepalive_timeout the session is treated as dead.
	enable_keepalive bool = true
	// keepalive_interval is how often a keepalive Ping is sent when
	// enable_keepalive is true.
	keepalive_interval time.Duration = 30 * time.second
	// keepalive_timeout is how long to wait for a Pong reply to a
	// keepalive Ping before treating the session as dead.
	keepalive_timeout time.Duration = 15 * time.second
	// connection_write_timeout bounds how long a single write to the
	// underlying connection (header + payload) may block.
	connection_write_timeout time.Duration = 10 * time.second
	// initial_stream_window_size is the receive window (in bytes) a new
	// stream starts with, on both sides.
	initial_stream_window_size u32 = u32(256 * 1024)
	// max_stream_window_size is the upper bound a stream's receive window
	// may grow to.
	max_stream_window_size u32 = u32(16 * 1024 * 1024)
	// stream_read_timeout bounds how long a single Stream.read() call may
	// block waiting for data/FIN/reset. Zero (the default) disables the
	// timeout entirely, preserving the historical block-forever behavior:
	// a stalled peer that keeps the underlying connection alive (so
	// keepalives keep getting answered) but never sends more data would
	// otherwise hang read() forever with no way to bound the wait.
	stream_read_timeout time.Duration
	// stream_write_timeout bounds how long a single Stream.write() call may
	// block waiting for send-window flow-control space to open up. Zero
	// (the default) disables the timeout entirely, preserving the
	// historical block-forever behavior: a stalled peer that stops issuing
	// WindowUpdate frames but keeps the connection alive would otherwise
	// hang write() forever with no way to bound the wait.
	stream_write_timeout time.Duration
}

// default_config returns a Config populated with yamux's standard defaults.
pub fn default_config() Config {
	return Config{}
}

// validate_config rejects nonsensical Config values, mirroring go-yamux's
// VerifyConfig intent. Returns error_invalid_config (wrapped with detail)
// on failure.
pub fn validate_config(cfg Config) ! {
	if cfg.accept_backlog <= 0 {
		return error('yamux: invalid configuration: accept_backlog must be positive, got ${cfg.accept_backlog}')
	}
	if cfg.enable_keepalive {
		if cfg.keepalive_interval <= 0 {
			return error('yamux: invalid configuration: keepalive_interval must be positive when enable_keepalive is true')
		}
		if cfg.keepalive_timeout <= 0 {
			return error('yamux: invalid configuration: keepalive_timeout must be positive when enable_keepalive is true')
		}
	}
	if cfg.connection_write_timeout <= 0 {
		return error('yamux: invalid configuration: connection_write_timeout must be positive')
	}
	if cfg.initial_stream_window_size < min_stream_window_size {
		return error('yamux: invalid configuration: initial_stream_window_size must be at least ${min_stream_window_size} bytes')
	}
	if cfg.max_stream_window_size < cfg.initial_stream_window_size {
		return error('yamux: invalid configuration: max_stream_window_size must be >= initial_stream_window_size')
	}
	return
}
