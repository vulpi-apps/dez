module main

import net
import os

fn setup_test_copilot_env(tag string) string {
	tmp := os.join_path(os.temp_dir(), 'dez_copilot_test_${tag}_${os.getpid()}')
	os.rmdir_all(tmp) or {}
	home := os.join_path(tmp, 'home')
	os.mkdir_all(home) or {}
	os.setenv('HOME', home, true)
	os.setenv('USERPROFILE', home, true)
	return tmp
}

fn test_copilot_formatting_and_parse_variants() {
	dc := parse_device_code_response('{"device_code":"dc1","user_code":"ABCD-1234","verification_uri":"https://github.com/login/device","expires_in":900,"interval":5}')!
	dc_json := dc.to_json()
	assert dc_json.contains('"deviceCode":"dc1"')
	assert dc_json.contains('"userCode":"ABCD-1234"')
	assert dc_json.contains('"verificationUri":"https://github.com/login/device"')
	assert dc_json.contains('"expiresIn":900')
	assert dc_json.contains('"interval":5')

	tmp := setup_test_copilot_env('parse')
	defer { os.rmdir_all(tmp) or {} }

	pend := parse_poll_response('{"error":"authorization_pending"}')!
	assert pend.status == 'pending'
	assert pend.to_json() == '{"status":"pending","interval":null,"error":null}'

	slow := parse_poll_response('{"error":"slow_down","interval":10}')!
	assert slow.status == 'slow_down'
	assert (slow.interval or { u64(0) }) == u64(10)

	exp := parse_poll_response('{"error":"expired_token"}')!
	assert exp.status == 'expired'

	den := parse_poll_response('{"error":"access_denied"}')!
	assert den.status == 'denied'

	done := parse_poll_response('{"access_token":"ghu_oauth_tok"}')!
	assert done.status == 'complete'
	assert get_provider_secret('copilot')! == 'ghu_oauth_tok'
}

fn serve_once_json(mut listener net.TcpListener, body string) {
	mut conn := listener.accept() or { return }
	defer { conn.close() or {} }
	mut buf := []u8{len: 4096}
	_ = conn.read(mut buf) or { 0 }
	resp := 'HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: ${body.len}\r\nConnection: close\r\n\r\n${body}'
	conn.write_string(resp) or {}
}

fn test_copilot_http_flows_and_token_cache() {
	tmp := setup_test_copilot_env('http')
	defer { os.rmdir_all(tmp) or {} }

	mut listener := net.listen_tcp(.ip, '127.0.0.1:0')!
	defer { listener.close() or {} }
	addr := listener.addr()!
	port := addr.port()!
	base := 'http://127.0.0.1:${port}'

	// 1. Device flow start
	spawn serve_once_json(mut listener, '{"device_code":"dev-99","user_code":"EFGH-5678","verification_uri":"https://github.com/login/device","expires_in":600,"interval":5}')
	started := copilot_start_device_flow_with_url('${base}/device')!
	assert started.device_code == 'dev-99'
	assert started.user_code == 'EFGH-5678'

	// 2. Poll completion saves github_token
	spawn serve_once_json(mut listener, '{"access_token":"ghu_live_token"}')
	polled := copilot_poll_device_flow_with_url('${base}/token', 'dev-99')!
	assert polled.status == 'complete'

	// 3. Exchange for copilot chat token with far-future expiry
	future_exp := now_unix_secs() + 3600
	spawn serve_once_json(mut listener, '{"token":"cop_fresh_1","expires_at":${future_exp}}')
	tok1 := get_copilot_chat_token_with_url('${base}/copilot')!
	assert tok1.token == 'cop_fresh_1'
	assert tok1.expires_at == future_exp
	assert tok1.to_json() == '{"token":"cop_fresh_1","expires_at":${future_exp}}'

	// 4. Subsequent call returns cached token without hitting server
	tok2 := get_copilot_chat_token_with_url('${base}/unreachable')!
	assert tok2.token == 'cop_fresh_1'
}
