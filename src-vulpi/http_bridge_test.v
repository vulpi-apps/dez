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
