module main

import os
import vulpi.webview

fn setup_test_frames_env(tag string) string {
	tmp := os.join_path(os.temp_dir(), 'dez_frames_test_${tag}_${os.getpid()}')
	os.rmdir_all(tmp) or {}
	home := os.join_path(tmp, 'home')
	res := os.join_path(tmp, 'res')
	os.mkdir_all(home) or {}
	os.mkdir_all(os.join_path(res, 'builtin-apps', 'dez-cuts')) or {}
	os.mkdir_all(os.join_path(res, 'libs', 'chart')) or {}
	os.write_file(os.join_path(res, 'builtin-apps', 'dez-cuts', 'index.html'), '<h1>Cuts</h1>') or {}
	os.write_file(os.join_path(res, 'libs', 'chart', 'mod.js'), 'export const v = 1;') or {}
	os.setenv('HOME', home, true)
	os.setenv('USERPROFILE', home, true)
	set_resource_dir(res)
	return tmp
}

fn cleanup_test_frames_env(tmp string) {
	set_resource_dir('')
	os.rmdir_all(tmp) or {}
}

fn test_parse_dezapp_uri_and_navigation() {
	app1, rel1 := parse_dezapp_uri('dezapp://localhost/dez-cuts/index.html')!
	assert app1 == 'dez-cuts'
	assert rel1 == 'index.html'

	if _, _ := parse_dezapp_uri('dezapp://localhost/dez-cuts/') {
		assert false, 'directory slash route must be refused'
	}
	if _, _ := parse_dezapp_uri('dezapp://localhost/dez-cuts') {
		assert false, 'bare app route must be refused'
	}
	if _, _ := parse_dezapp_uri('dezapp://localhost:80/dez-cuts/index.html') {
		assert false, 'port route must be refused'
	}

	app2, rel2 := parse_dezapp_uri('dezapp://localhost/dez-cuts/~dez.js')!
	assert app2 == 'dez-cuts'
	assert rel2 == '~dez.js'

	app3, rel3 := parse_dezapp_uri('dezapp://localhost/dez-cuts/~libs/chart/mod.js')!
	assert app3 == 'dez-cuts'
	assert rel3 == '~libs/chart/mod.js'

	assert allows_navigation('vulpi://app/index.html')
	assert allows_navigation('dezapp://localhost/dez-cuts/index.html')
	assert allows_navigation('about:blank')
	assert allows_navigation_with_dev('http://localhost:1420/index.html', 'http://localhost:1420')
	assert !allows_navigation_with_dev('http://localhost:1420/index.html', '')
	assert !allows_navigation_with_dev('http://localhost:1421/index.html', 'http://localhost:1420')
	assert !allows_navigation('https://evil.example.com')
	assert !allows_navigation('http://169.254.169.254/latest/meta-data/')
}

fn test_content_rules_parse() {
	parsed := webview.parse_content_rules(dez_rule_list)!
	assert parsed.len == 2
}

fn test_scheme_gate_csp_and_routes() {
	tmp := setup_test_frames_env('routes')
	defer { cleanup_test_frames_env(tmp) }

	mut reg := webview.new_protocol_registry()
	gate := register_dez_schemes(mut reg)!
	assert !gate.is_ready()

	// Fails closed with 503 + no-store before SchemeGate is ready
	blocked := reg.resolve_uri('dezapp://localhost/dez-cuts/index.html')!
	assert blocked.status == 503
	assert blocked.headers['Cache-Control'] or { '' } == 'no-store'

	reg.mark_scheme_ready('dezapp')
	assert gate.is_ready()

	// ~dez.js returns embedded app_client.js with strict per-app CSP
	client_resp := reg.resolve_uri('dezapp://localhost/dez-cuts/~dez.js')!
	assert client_resp.status == 200
	assert client_resp.body.len > 100
	assert client_resp.headers['X-Content-Type-Options'] or { '' } == 'nosniff'
	assert client_resp.headers['Access-Control-Allow-Origin'] or { '' } == '*'
	assert client_resp.headers['Cache-Control'] or { '' } == 'no-store'
	assert client_resp.headers['Content-Security-Policy'] or { '' }.contains("default-src 'none'")

	// ~libs/ serves resource libs
	lib_resp := reg.resolve_uri('dezapp://localhost/dez-cuts/~libs/chart/mod.js')!
	assert lib_resp.status == 200
	assert lib_resp.file_path.ends_with('mod.js')

	// Built-in app file serves index.html
	app_resp := reg.resolve_uri('dezapp://localhost/dez-cuts/index.html')!
	assert app_resp.status == 200
	assert app_resp.file_path.ends_with('index.html')

	// Directory, bare app, missing file, and non-GET all match locked refusal contract
	dir_resp := reg.resolve_uri('dezapp://localhost/dez-cuts/')!
	assert dir_resp.status == 404
	assert dir_resp.headers['Content-Type'] or { '' } == 'text/plain; charset=utf-8'
	assert dir_resp.body.bytestr() == no_such_app_file_msg

	missing := reg.resolve_uri('dezapp://localhost/dez-cuts/missing.js')!
	assert missing.status == 404
	assert missing.headers['Content-Type'] or { '' } == 'text/plain; charset=utf-8'
	assert missing.headers['Content-Security-Policy'] or { '' } == locked_policy
	assert missing.body.bytestr() == no_such_app_file_msg

	post_resp := reg.resolve_request(webview.ProtocolRequest{
		uri:    'dezapp://localhost/dez-cuts/index.html'
		method: 'POST'
	})!
	assert post_resp.status == 405
	assert post_resp.headers['Content-Type'] or { '' } == 'text/plain; charset=utf-8'
	assert post_resp.headers['Allow'] or { '' } == 'GET'
	assert post_resp.body.bytestr() == 'The files of an app can only be read.'

	// Range 206 on ~dez.js
	ranged := reg.resolve_request(webview.ProtocolRequest{
		uri:    'dezapp://localhost/dez-cuts/~dez.js'
		method: 'GET'
		range:  'bytes=0-15'
	})!
	assert ranged.status == 206
	assert ranged.body.len == 16
	assert ranged.headers['Content-Range'] or { '' }.starts_with('bytes 0-15/')

	// asset://localhost/<path> supports HEAD & 206 Range
	media := os.join_path(tmp, 'clip.bin')
	os.write_file(media, '0123456789ABCDEF')!
	media_uri_path := if media.starts_with('/') { media } else { '/${media.replace('\\', '/')}' }
	asset_uri := 'asset://localhost${media_uri_path}'
	asset_head := reg.resolve_request(webview.ProtocolRequest{
		uri:    asset_uri
		method: 'HEAD'
	})!
	assert asset_head.status == 200
	assert asset_head.body.len == 0
	assert asset_head.headers['Content-Length'] or { '' } == '16'

	asset_slice := reg.resolve_request(webview.ProtocolRequest{
		uri:    asset_uri
		method: 'GET'
		range:  'bytes=4-7'
	})!
	assert asset_slice.status == 206
	assert asset_slice.headers['Content-Range'] or { '' } == 'bytes 4-7/16'

	// Traversal rejected either by ProtocolRegistry error or 400 + locked policy
	mut trav_rejected := false
	if trav := reg.resolve_uri('asset://localhost/../etc/passwd') {
		assert trav.status == 400
		assert trav.headers['Content-Security-Policy'] or { '' } == locked_policy
		trav_rejected = true
	} else {
		assert err.msg().contains('traversal')
		trav_rejected = true
	}
	assert trav_rejected

	trav_direct := handle_asset_request(webview.ProtocolRequest{
		uri:    'asset://localhost/../etc/passwd'
		method: 'GET'
	})!
	assert trav_direct.status == 400
	assert trav_direct.headers['Content-Security-Policy'] or { '' } == locked_policy

	assert request_range_header(webview.ProtocolRequest{
		raw_range: 'bytes=1-3'
		range:     'bytes=0-0'
	}) == 'bytes=1-3'
	assert request_range_header(webview.ProtocolRequest{
		range: 'bytes=2-5'
	}) == 'bytes=2-5'
}
