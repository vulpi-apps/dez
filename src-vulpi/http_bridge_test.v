module main

import net
import os
import sync
import time

fn setup_test_http_env(tag string) string {
	tmp := os.join_path(os.temp_dir(), 'dez_http_test_${tag}_${os.getpid()}')
	os.rmdir_all(tmp) or {}
	home := os.join_path(tmp, 'home')
	os.mkdir_all(home) or {}
	os.setenv('HOME', home, true)
	os.setenv('USERPROFILE', home, true)
	return tmp
}

fn test_url_validation_and_redaction() {
	assert validate_external_url('https://api.openai.com/v1/chat')!.scheme == 'https'
	assert validate_external_url('http://127.0.0.1:11434/api/tags')!.scheme == 'http'
	for bad in ['', 'file:///etc/passwd', 'dezapp://localhost/app/index.html', 'asset://localhost/a',
		'ftp://example.com/a'] {
		mut failed := false
		validate_external_url(bad) or { failed = true }
		assert failed, 'expected URL rejection for "${bad}"'
	}
	redacted := redact_url_for_error('https://generativelanguage.googleapis.com/v1beta/models?key=AIzaSecret123')
	assert !redacted.contains('AIzaSecret123')
	assert redacted == 'https://generativelanguage.googleapis.com/v1beta/models'
}

fn serve_http_once(mut listener net.TcpListener, resp_raw string) {
	mut conn := listener.accept() or { return }
	defer { conn.close() or {} }
	mut buf := []u8{len: 4096}
	_ = conn.read(mut buf) or { 0 }
	conn.write_string(resp_raw) or {}
}

fn test_http_request_and_max_bytes() {
	mut listener := net.listen_tcp(.ip, '127.0.0.1:0')!
	defer { listener.close() or {} }
	port := listener.addr()!.port()!
	url := 'http://127.0.0.1:${port}/hello'

	spawn serve_http_once(mut listener, 'HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 5\r\nConnection: close\r\n\r\nhello')
	resp := http_request(HttpRequestInput{
		url:    url
		method: 'GET'
	})!
	assert resp.status == 200
	assert resp.body.bytestr() == 'hello'

	spawn serve_http_once(mut listener, 'HTTP/1.1 200 OK\r\nContent-Length: 100\r\nConnection: close\r\n\r\n' +
		'x'.repeat(100))
	mut too_big := false
	http_request(HttpRequestInput{
		url:       url
		max_bytes: 10
	}) or { too_big = true }
	assert too_big
}

@[heap]
struct StreamCapture {
mut:
	mu     &sync.Mutex = sync.new_mutex()
	events []string
}

const g_test_stream_cap = &StreamCapture{}

fn capture_stream_ev(ev string) {
	mut cap := unsafe { g_test_stream_cap }
	cap.mu.@lock()
	cap.events << ev
	cap.mu.unlock()
}

fn test_http_stream_chunked_and_cancel() {
	mut listener := net.listen_tcp(.ip, '127.0.0.1:0')!
	defer { listener.close() or {} }
	port := listener.addr()!.port()!
	url := 'http://127.0.0.1:${port}/stream'

	mut cap := unsafe { g_test_stream_cap }
	cap.mu.@lock()
	cap.events.clear()
	cap.mu.unlock()

	chunked_resp := 'HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n'
	spawn serve_http_once(mut listener, chunked_resp)

	run_http_stream(HttpStreamInput{
		stream_id: 's1'
		url:       url
		method:    'POST'
		body:      '{"ping":1}'
	}, capture_stream_ev)

	cap.mu.@lock()
	evs := cap.events.clone()
	cap.mu.unlock()
	assert evs.len >= 4
	assert evs[0].contains('"kind":"Headers"')
	assert evs[1].contains('"kind":"Chunk"')
	assert evs[evs.len - 1] == '{"kind":"Done"}'

	assert !cancel_http_stream('missing-stream')
}

fn test_download_app_file_rules() {
	tmp := setup_test_http_env('dl')
	defer { os.rmdir_all(tmp) or {} }

	mut listener := net.listen_tcp(.ip, '127.0.0.1:0')!
	defer { listener.close() or {} }
	port := listener.addr()!.port()!
	url := 'http://127.0.0.1:${port}/file.bin'

	// Unsaved download enforces 64 KiB cap even if max_bytes requested larger
	big_payload := 'A'.repeat(int(http_max_unsaved_download_bytes) + 128)
	spawn serve_http_once(mut listener, 'HTTP/1.1 200 OK\r\nContent-Length: ${big_payload.len}\r\nConnection: close\r\n\r\n${big_payload}')
	mut capped := false
	download_app_file(HttpDownloadInput{
		url:       url
		save:      false
		max_bytes: 1024 * 1024
	}) or { capped = true }
	assert capped

	// Saved download writes atomically under apps/ when contentTypes matches
	spawn serve_http_once(mut listener, 'HTTP/1.1 200 OK\r\nContent-Type: video/mp4\r\nContent-Length: 9\r\nConnection: close\r\n\r\nsaveddata')
	res := download_app_file(HttpDownloadInput{
		request_id:    'dl-1'
		url:           url
		root:          'app'
		path:          'apps/dlapp/data.txt'
		save:          true
		content_types: ['video/']
	})!
	assert res.saved
	assert res.body.len == 0
	assert load_app_file_text(.app, 'apps/dlapp/data.txt')! == 'saveddata'

	// 200 OK with unmatched contentTypes returns saved=false and body without saving file
	spawn serve_http_once(mut listener, 'HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 20\r\nConnection: close\r\n\r\n{"status":"pending"}')
	unmatched := download_app_file(HttpDownloadInput{
		request_id:    'dl-2'
		url:           url
		root:          'app'
		path:          'apps/dlapp/should_not_exist.mp4'
		save:          true
		content_types: ['video/']
	})!
	assert !unmatched.saved
	assert unmatched.status == 200
	assert unmatched.body.bytestr() == '{"status":"pending"}'
	assert load_app_file_text(.app, 'apps/dlapp/should_not_exist.mp4')! == ''

	// Non-2xx returns saved=false and body without saving file
	spawn serve_http_once(mut listener, 'HTTP/1.1 410 Gone\r\nContent-Type: application/json\r\nContent-Length: 19\r\nConnection: close\r\n\r\n{"error":"expired"}')
	gone := download_app_file(HttpDownloadInput{
		request_id: 'dl-3'
		url:        url
		root:       'app'
		path:       'apps/dlapp/gone.mp4'
		save:       true
	})!
	assert !gone.saved
	assert gone.status == 410
	assert gone.body.bytestr() == '{"error":"expired"}'
	assert load_app_file_text(.app, 'apps/dlapp/gone.mp4')! == ''

	// Saving to resource root is rejected
	mut res_fail := false
	download_app_file(HttpDownloadInput{
		url:  url
		root: 'resource'
		path: 'libs/x.js'
		save: true
	}) or { res_fail = true }
	assert res_fail
}

fn test_download_no_default_user_agent_and_immediate_cancel() {
	tmp := setup_test_http_env('dlcancel')
	defer { os.rmdir_all(tmp) or {} }

	mut listener := net.listen_tcp(.ip, '127.0.0.1:0')!
	defer { listener.close() or {} }
	port := listener.addr()!.port()!
	url := 'http://127.0.0.1:${port}/slow.mp4'

	spawn fn (mut l net.TcpListener) {
		mut conn := l.accept() or { return }
		defer { conn.close() or {} }
		mut buf := []u8{len: 4096}
		n := conn.read(mut buf) or { return }
		req_str := buf[..n].bytestr().to_lower()
		assert !req_str.contains('user-agent:')
		conn.write_string('HTTP/1.1 200 OK\r\nContent-Type: video/mp4\r\nContent-Length: 1024\r\nConnection: close\r\n\r\npartial') or {}
		// Hold socket open until client cancels and closes it.
		for {
			mut tmp_buf := []u8{len: 64}
			rn := conn.read(mut tmp_buf) or { break }
			if rn <= 0 {
				break
			}
		}
	}(mut listener)

	spawn fn () {
		for i := 0; i < 100; i++ {
			if cancel_http_stream('dl-cancel-1') {
				return
			}
			time.sleep(10 * time.millisecond)
		}
	}()

	mut cancelled := false
	download_app_file(HttpDownloadInput{
		request_id: 'dl-cancel-1'
		url:        url
		root:       'cache'
		path:       'media/part.mp4'
		save:       true
		timeout:    5000
	}) or {
		cancelled = err.msg().contains('cancelled')
	}
	assert cancelled
}

fn test_http_stream_large_chunked_response() {
	mut listener := net.listen_tcp(.ip, '127.0.0.1:0')!
	defer { listener.close() or {} }
	port := listener.addr()!.port()!
	url := 'http://127.0.0.1:${port}/large-stream'

	mut cap := unsafe { g_test_stream_cap }
	cap.mu.@lock()
	cap.events.clear()
	cap.mu.unlock()

	// > 8192-byte SSE frame (~9.3 KiB), matching js-eval-sandbox first reply.
	big_body := 'data: {"text":"' + 'x'.repeat(9200) + '"}\n\n'
	chunk_hdr := '${big_body.len:x}\r\n'
	done_chunk := 'data: [DONE]\n\n'
	done_hdr := '${done_chunk.len:x}\r\n'

	spawn fn [mut listener, chunk_hdr, big_body, done_hdr, done_chunk] () {
		mut conn := listener.accept() or { return }
		defer { conn.close() or {} }
		mut buf := []u8{len: 4096}
		_ = conn.read(mut buf) or { 0 }
		conn.write_string('HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\nConnection: close\r\nTransfer-Encoding: chunked\r\n\r\n') or {}
		time.sleep(5 * time.millisecond)
		conn.write_string(chunk_hdr) or {}
		conn.write_string(big_body[..4000]) or {}
		time.sleep(5 * time.millisecond)
		conn.write_string(big_body[4000..]) or {}
		conn.write_string('\r\n') or {}
		conn.write_string('${done_hdr}${done_chunk}\r\n0\r\n\r\n') or {}
	}()

	run_http_stream(HttpStreamInput{
		stream_id: 's-large'
		url:       url
		method:    'POST'
		body:      '{}'
	}, capture_stream_ev)

	cap.mu.@lock()
	evs := cap.events.clone()
	cap.mu.unlock()
	assert evs.len >= 3
	assert !evs.any(it.contains('"kind":"Error"')), 'unexpected stream error: ${evs}'
	assert evs[evs.len - 1] == '{"kind":"Done"}'
}

fn test_stream_ssl_config_and_utf8_error_sanitization() {
	old_cert_file := os.getenv('SSL_CERT_FILE')
	defer {
		if old_cert_file.len > 0 {
			os.setenv('SSL_CERT_FILE', old_cert_file, true)
		} else {
			os.unsetenv('SSL_CERT_FILE')
		}
	}
	os.unsetenv('SSL_CERT_FILE')
	cfg := stream_ssl_connect_config()!
	assert cfg.validate

	os.setenv('SSL_CERT_FILE', '/tmp/dez_missing_ca_bundle_does_not_exist.pem', true)
	mut missing_failed := false
	_ := stream_ssl_connect_config() or {
		missing_failed = true
		cfg
	}
	assert missing_failed

	// Invalid UTF-8 bytes must be replaced with U+FFFD cleanly before JSON quoting.
	bad_msg := [u8(0x62), 0x61, 0x64, 0x20, 0xFF, 0xFE, 0x80, 0x21].bytestr()
	ev := http_stream_event_error(bad_msg)
	assert ev == '{"kind":"Error","data":"bad \uFFFD\uFFFD\uFFFD!"}'

	stripped := strip_sensitive_redirect_headers({
		'Authorization':       'Bearer secret'
		'Proxy-Authorization': 'Basic abc'
		'Cookie':              'sid=1'
		'x-api-key':           'k1'
		'X-Goog-Api-Key':      'k2'
		'Host':                'origin-a.example'
		'X-Keep':              'yes'
	})
	assert stripped.len == 1
	assert stripped['X-Keep'] == 'yes'
}

fn test_stream_and_download_strip_sensitive_headers_on_cross_origin_redirect() {
	tmp := setup_test_http_env('redir_headers')
	defer { os.rmdir_all(tmp) or {} }

	mut l1 := net.listen_tcp(.ip, '127.0.0.1:0')!
	defer { l1.close() or {} }
	p1 := l1.addr()!.port()!

	mut l2 := net.listen_tcp(.ip, '127.0.0.1:0')!
	defer { l2.close() or {} }
	p2 := l2.addr()!.port()!

	// 1. Cross-origin redirect in run_http_stream: l1 -> l2 (different port = different origin).
	req2_ch := chan string{cap: 1}
	spawn fn [mut l1, p2] () {
		mut c := l1.accept() or { return }
		defer { c.close() or {} }
		mut buf := []u8{len: 4096}
		_ = c.read(mut buf) or { 0 }
		c.write_string('HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:${p2}/dest\r\nContent-Length: 0\r\nConnection: close\r\n\r\n') or {}
	}()
	spawn fn [mut l2, req2_ch] () {
		mut c := l2.accept() or { return }
		defer { c.close() or {} }
		mut buf := []u8{len: 4096}
		n := c.read(mut buf) or { 0 }
		req2_ch <- buf[..n].bytestr()
		c.write_string('HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok') or {}
	}()

	mut cap := unsafe { g_test_stream_cap }
	cap.mu.@lock()
	cap.events.clear()
	cap.mu.unlock()

	run_http_stream(HttpStreamInput{
		stream_id: 's-xorigin'
		url:       'http://127.0.0.1:${p1}/start'
		method:    'GET'
		headers:   {
			'Authorization':  'Bearer top-secret'
			'Cookie':         'session=xyz'
			'X-Api-Key':      'api-123'
			'X-Goog-Api-Key': 'goog-456'
			'X-Safe-Header':  'keep-me'
		}
	}, capture_stream_ev)

	stream_req2 := (<-req2_ch).to_lower()
	assert !stream_req2.contains('authorization:'), 'cross-origin redirect leaked Authorization'
	assert !stream_req2.contains('cookie:'), 'cross-origin redirect leaked Cookie'
	assert !stream_req2.contains('x-api-key:'), 'cross-origin redirect leaked X-Api-Key'
	assert !stream_req2.contains('x-goog-api-key:'), 'cross-origin redirect leaked X-Goog-Api-Key'
	assert stream_req2.contains('x-safe-header: keep-me')

	// 2. Cross-origin redirect in download_app_file.
	dl_req2_ch := chan string{cap: 1}
	spawn fn [mut l1, p2] () {
		mut c := l1.accept() or { return }
		defer { c.close() or {} }
		mut buf := []u8{len: 4096}
		_ = c.read(mut buf) or { 0 }
		c.write_string('HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:${p2}/file\r\nContent-Length: 0\r\nConnection: close\r\n\r\n') or {}
	}()
	spawn fn [mut l2, dl_req2_ch] () {
		mut c := l2.accept() or { return }
		defer { c.close() or {} }
		mut buf := []u8{len: 4096}
		n := c.read(mut buf) or { 0 }
		dl_req2_ch <- buf[..n].bytestr()
		c.write_string('HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 4\r\nConnection: close\r\n\r\nbody') or {}
	}()

	dl := download_app_file(HttpDownloadInput{
		request_id: 'dl-xorigin'
		url:        'http://127.0.0.1:${p1}/dl'
		save:       false
		headers:    {
			'Authorization':  'Bearer dl-secret'
			'Cookie':         'dl=1'
			'X-Api-Key':      'dl-key'
			'X-Goog-Api-Key': 'dl-goog'
			'X-Safe-Header':  'dl-keep'
		}
	})!
	assert dl.status == 200
	assert dl.body.bytestr() == 'body'
	dl_req2 := (<-dl_req2_ch).to_lower()
	assert !dl_req2.contains('authorization:')
	assert !dl_req2.contains('cookie:')
	assert !dl_req2.contains('x-api-key:')
	assert !dl_req2.contains('x-goog-api-key:')
	assert dl_req2.contains('x-safe-header: dl-keep')

	// 3. Same-origin redirect preserves Authorization.
	same_req2_ch := chan string{cap: 1}
	spawn fn [mut l1, same_req2_ch] () {
		mut c1 := l1.accept() or { return }
		mut b1 := []u8{len: 4096}
		_ = c1.read(mut b1) or { 0 }
		c1.write_string('HTTP/1.1 302 Found\r\nLocation: /same-dest\r\nContent-Length: 0\r\nConnection: close\r\n\r\n') or {}
		c1.close() or {}

		mut c2 := l1.accept() or { return }
		defer { c2.close() or {} }
		mut b2 := []u8{len: 4096}
		n2 := c2.read(mut b2) or { 0 }
		same_req2_ch <- b2[..n2].bytestr()
		c2.write_string('HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok') or {}
	}()

	run_http_stream(HttpStreamInput{
		stream_id: 's-sameorigin'
		url:       'http://127.0.0.1:${p1}/same-start'
		method:    'GET'
		headers:   {
			'Authorization': 'Bearer same-origin-token'
		}
	}, capture_stream_ev)

	same_req2 := (<-same_req2_ch).to_lower()
	assert same_req2.contains('authorization: bearer same-origin-token')
}

fn test_cancel_stream_no_fd_double_close_under_file_writes() {
	tmp := setup_test_http_env('fd_race')
	defer { os.rmdir_all(tmp) or {} }

	mut listener := net.listen_tcp(.ip, '127.0.0.1:0')!
	defer { listener.close() or {} }
	port := listener.addr()!.port()!

	for iter in 0 .. 10 {
		stream_id := 's-fd-race-${iter}'
		url := 'http://127.0.0.1:${port}/stream-${iter}'

		// Server sends headers and first SSE chunk, then blocks open until shutdown/close.
		spawn fn [mut listener] () {
			mut c := listener.accept() or { return }
			defer { c.close() or {} }
			mut req := []u8{len: 4096}
			_ = c.read(mut req) or { 0 }
			c.write_string('HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\ndata: start\n\n') or {}
			for {
				mut tmp_buf := []u8{len: 64}
				rn := c.read(mut tmp_buf) or { break }
				if rn <= 0 {
					break
				}
			}
		}()

		mut cap := unsafe { g_test_stream_cap }
		cap.mu.@lock()
		cap.events.clear()
		cap.mu.unlock()

		done := chan bool{cap: 1}
		spawn fn [stream_id, url, done] () {
			run_http_stream(HttpStreamInput{
				stream_id: stream_id
				url:       url
				method:    'POST'
				body:      '{}'
				timeout:   5000
			}, capture_stream_ev)
			done <- true
		}()

		// Cancel right as the first chunk arrives while stream thread is blocked in conn.read(),
		// and concurrently save private conversation files that could otherwise reuse the socket fd.
		for _ in 0 .. 100 {
			cap.mu.@lock()
			n_ev := cap.events.len
			cap.mu.unlock()
			if n_ev >= 2 {
				break
			}
			time.sleep(5 * time.millisecond)
		}

		assert cancel_http_stream(stream_id)
		for f_idx in 0 .. 20 {
			save_conversation_file('conv_${iter}_${f_idx}', '{"iter":${iter},"idx":${f_idx}}')!
		}
		stream_done := <-done
		assert stream_done

		cap.mu.@lock()
		evs := cap.events.clone()
		cap.mu.unlock()
		assert evs.any(it.contains('"kind":"Error"') && it.to_lower().contains('cancelled')), 'expected cancelled event, got ${evs}'
	}
}
