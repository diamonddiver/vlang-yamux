module yamux

import net
import time

// bench_test.v — single-stream bulk throughput regression guard. The hot-path
// copy loops that once capped throughput at ~20 MiB/s (see git history: the
// byte-by-byte copies replaced with copy()) are exactly the kind of regression
// this catches. Run with `v -prod test bench_test.v` for a representative
// number; the assert floor below is deliberately conservative so it passes
// even on a slow debug build / loaded CI box — it guards against a
// catastrophic (order-of-magnitude) regression, not small fluctuations.

fn bench_dial_pair() !(net.TcpConn, net.TcpConn) {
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
			assert false, 'accept timeout'
		}
	}
	return *client_conn, *server_conn
}

fn bench_drain(mut sess Session, counted chan int) {
	for {
		mut st := sess.accept_stream() or { break }
		spawn fn (mut st Stream, counted chan int) {
			mut buf := []u8{len: 256 * 1024}
			mut total := 0
			for {
				n := st.read(mut buf) or { break }
				if n == 0 {
					break
				}
				total += n
			}
			counted <- total
		}(mut st, counted)
	}
}

fn test_bulk_throughput() {
	client_conn, server_conn := bench_dial_pair()!
	mut cfg := default_config()
	cfg.enable_keepalive = false
	mut cs := client(client_conn, cfg)!
	mut ss := server(server_conn, cfg)!
	counted := chan int{cap: 1}
	spawn bench_drain(mut ss, counted)

	total := 128 * 1024 * 1024
	iters := total / (256 * 1024)
	chunk := []u8{len: 256 * 1024, init: u8(0x41)}
	mut bulk := cs.open_stream()!
	start := time.now()
	for _ in 0 .. iters {
		bulk.write(chunk)!
	}
	bulk.close()!
	got := <-counted
	secs := f64(time.since(start)) / f64(time.second)
	mb := f64(got) / (1024.0 * 1024.0)
	println('bulk single-stream throughput: ${mb / secs:.0} MiB/s (${mb:.0} MiB in ${secs:.3}s)')

	assert got == total, 'byte count mismatch: got ${got}, want ${total}'
	// Regression floor: pre-fix throughput was ~20 MiB/s. A healthy build is
	// 1000+ MiB/s (prod) / ~1200 (debug). 200 MiB/s leaves wide margin for a
	// loaded CI machine while still failing loudly if the copy hot paths
	// regress to byte-by-byte behavior.
	assert mb / secs > 200.0, 'throughput regressed to ${mb / secs:.0} MiB/s (floor 200)'

	cs.close()!
	ss.close()!
}
