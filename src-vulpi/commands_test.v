module main

import encoding.base64
import json2
import os
import vulpi.ipc

fn test_native_error_json() {
	raw := native_error('E_BAD_PATH', 'Invalid path')
	assert raw == '{"code":"E_BAD_PATH","message":"Invalid path"}'
}

fn test_latest_release_parsing() {
	rel := parse_latest_release_json('{"tag_name":"v0.70.0","html_url":"https://github.com/vulpi-apps/dez/releases/tag/v0.70.0"}')!
	assert rel.version == '0.70.0'
	assert rel.url == 'https://github.com/vulpi-apps/dez/releases/tag/v0.70.0'

	// Untrusted release URL falls back to official vulpi-apps/dez releases page, including boundary-bypass lookalikes.
	rel2 := parse_latest_release_json('{"tag_name":"v0.71.0","html_url":"https://evil.example.com/phish"}')!
	assert rel2.url == dez_releases_page
	rel3 := parse_latest_release_json('{"tag_name":"v0.71.0","html_url":"https://github.com/vulpi-apps/dez/releases.evil.com/tag/v0.71.0"}')!
	assert rel3.url == dez_releases_page
	rel4 := parse_latest_release_json('{"tag_name":"v0.71.0","html_url":"https://github.com/vulpi-apps/dez/releases"}')!
	assert rel4.url == dez_releases_page

	// get_latest_release_from propagates transport/status errors rather than returning null.
	mut err_caught := false
	_ := get_latest_release_from('http://127.0.0.1:1/unreachable-release') or {
		err_caught = true
		ReleaseInfo{}
	}
	assert err_caught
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
		'canonical_path', 'dragged_file_paths', 'home_dir', 'resource_path', 'is_window_fullscreen',
		'is_window_visible', 'gdk_backend', 'open_devtools', 'show_notification', 'user_idle_ms',
		'run_bundled_tool', 'cancel_bundled_tool', 'write_bundled_tool_input', 'open_url', 'open_path',
		'reveal_path', 'dialog.save', 'menu.set', 'menu.popup', 'menu.set_accelerator', 'window.show',
		'window.focus'] {
		assert required in cmds, 'missing command ${required}'
	}
	assert dez_app_version == '0.70.0'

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

fn test_picked_targets_and_export_text() {
	clear_picked_targets_for_test()
	tmp := os.join_path(os.temp_dir(), 'dez_picked_test_${os.getpid()}')
	os.rmdir_all(tmp) or {}
	os.mkdir_all(tmp)!
	defer {
		clear_picked_targets_for_test()
		os.rmdir_all(tmp) or {}
	}

	target := os.join_path(tmp, 'conversation.md')
	other := os.join_path(tmp, 'other.md')
	assert !is_picked_target(target)

	record_picked_target(target)
	assert is_picked_target(target)
	assert !is_picked_target(other)

	export_text_file('# Exported\nhello', target)!
	assert os.read_file(target)! == '# Exported\nhello'
}

fn test_resolve_resource_path_guards() {
	tmp := os.join_path(os.temp_dir(), 'dez_res_test_${os.getpid()}')
	os.rmdir_all(tmp) or {}
	res := os.join_path(tmp, 'res')
	os.mkdir_all(os.join_path(res, 'icons'))!
	os.write_file(os.join_path(res, 'icons', '128x128.png'), 'png')!
	set_resource_dir(res)
	defer {
		set_resource_dir('')
		os.rmdir_all(tmp) or {}
	}

	got := resolve_resource_path('icons/128x128.png')!
	assert got == os.join_path(res, 'icons', '128x128.png')

	for bad in ['', '../secret', '/etc/passwd', 'icons/missing.png'] {
		mut failed := false
		resolve_resource_path(bad) or { failed = true }
		assert failed, 'expected resolve_resource_path to reject "${bad}"'
	}
}
