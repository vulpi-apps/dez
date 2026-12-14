module main

import encoding.base64
import json2
import vulpi.ipc

fn test_native_error_json() {
	raw := native_error('E_BAD_PATH', 'Invalid path')
	assert raw == '{"code":"E_BAD_PATH","message":"Invalid path"}'
}

fn test_latest_release_parsing() {
	rel := parse_latest_release_json('{"tag_name":"v0.62.0","html_url":"https://github.com/vulpi-apps/dez/releases/tag/v0.62.0"}')!
	assert rel.version == '0.62.0'
	assert rel.url == 'https://github.com/vulpi-apps/dez/releases/tag/v0.62.0'

	// Untrusted release URL falls back to official vulpi-apps/dez releases page
	rel2 := parse_latest_release_json('{"tag_name":"v0.63.0","html_url":"https://evil.example.com/phish"}')!
	assert rel2.url == dez_releases_page
}

fn test_binary_store_and_save_payload_variants() {
	mut store := ipc.new_binary_store(1024)
	uri := store.put(ipc.BinaryPayload{
		id:        'test-bin-1'
		mime_type: 'application/octet-stream'
		data:      [u8(1), 2, 3, 4]
	})!
	assert uri == 'vulpi://ipc-bin/test-bin-1'

	m1 := json2.decode[json2.Any]('{"root":"app","path":"apps/a/b.bin","binaryUri":"vulpi://ipc-bin/test-bin-1"}')!.as_map()
	b1 := resolve_save_app_bytes(m1, mut store, '')!
	assert b1 == [u8(1), 2, 3, 4]
	assert store.total_bytes_used() == 0

	b64 := base64.encode('hello-b64'.bytes())
	m2 := json2.decode[json2.Any]('{"root":"app","path":"apps/a/c.bin","data_b64":"${b64}"}')!.as_map()
	b2 := resolve_save_app_bytes(m2, mut store, '')!
	assert b2.bytestr() == 'hello-b64'

	m3 := json2.decode[json2.Any]('{"root":"app","path":"apps/a/d.bin","bytes":[65,66,67]}')!.as_map()
	b3 := resolve_save_app_bytes(m3, mut store, '')!
	assert b3.bytestr() == 'ABC'
}

fn test_command_surface_and_drag_drop_os() {
	cmds := dez_all_command_names()
	for required in ['get_provider_secret', 'get_copilot_chat_token', 'http_request', 'stream_http',
		'cancel_http_stream', 'download_app_file', 'get_latest_release', 'save_conversation_file',
		'load_conversation_file', 'list_conversation_files', 'delete_conversation_file', 'save_app_file',
		'load_app_file', 'load_app_file_bytes', 'delete_app_file', 'create_folder', 'move_app_file',
		'list_app_files', 'list_file_tree', 'get_app_dir', 'export_file', 'temp_folders',
		'canonical_path', 'dragged_file_paths', 'is_window_fullscreen', 'is_window_visible',
		'gdk_backend', 'open_devtools', 'show_notification', 'user_idle_ms', 'run_bundled_tool',
		'cancel_bundled_tool', 'write_bundled_tool_input'] {
		assert required in cmds, 'missing command ${required}'
	}

	$if linux {
		assert dez_window_drag_drop_enabled()
	} $else {
		assert !dez_window_drag_drop_enabled()
	}
}

fn test_decode_http_body_binary_base64() {
	raw := [u8(0x89), 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0xE4, 0xFF]
	b64 := base64.encode(raw)
	m := json2.decode[json2.Any]('{"body":{"base64":"${b64}"}}')!.as_map()
	decoded := decode_http_body_opt(m) or {
		assert false, 'expected decoded binary body'
		return
	}
	assert decoded.bytes() == raw
}

fn test_opener_open_path_rejects_open_with() {
	mut err_msg := ''
	dez_open_allowed_path('/tmp', '/bin/sh') or { err_msg = err.msg() }
	assert err_msg == 'Custom open_with executable is not allowed.'

	for payload in ['{"path":"/tmp","open_with":"/bin/sh"}', '{"path":"/tmp","openWith":"/usr/bin/env"}'] {
		mut msg := ''
		_ := handle_opener_open_path(payload) or {
			msg = err.msg()
			''
		}
		assert msg == 'Custom open_with executable is not allowed.'
	}
}
