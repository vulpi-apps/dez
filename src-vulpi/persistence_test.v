module main

import os

fn setup_test_persistence_env(tag string) string {
	tmp := os.join_path(os.temp_dir(), 'dez_persist_test_${tag}_${os.getpid()}')
	os.rmdir_all(tmp) or {}
	os.mkdir_all(tmp) or {}
	home := os.join_path(tmp, 'home')
	cache := os.join_path(tmp, 'cache')
	res := os.join_path(tmp, 'res')
	os.mkdir_all(home) or {}
	os.mkdir_all(cache) or {}
	os.mkdir_all(res) or {}
	os.setenv('HOME', home, true)
	os.setenv('USERPROFILE', home, true)
	os.setenv('XDG_CACHE_HOME', cache, true)
	os.setenv('LOCALAPPDATA', cache, true)
	set_resource_dir(res)
	return tmp
}

fn cleanup_test_persistence_env(tmp string) {
	set_resource_dir('')
	os.rmdir_all(tmp) or {}
}

fn test_sanitize_and_segment_validation() {
	assert sanitize_id('conv_123-ABC')! == 'conv_123-ABC'
	for bad in ['', '.', '..', 'a/b', 'a\\b', 'a.b', 'a b'] {
		mut failed := false
		sanitize_id(bad) or { failed = true }
		assert failed, 'expected sanitize_id to reject "${bad}"'
	}

	assert is_app_file_segment('index.html')
	assert is_app_file_segment('my-app_v1.2')
	assert !is_app_file_segment('')
	assert !is_app_file_segment('.')
	assert !is_app_file_segment('..')
	assert !is_app_file_segment('~dez.js')
	assert !is_app_file_segment('~libs')
	assert !is_app_file_segment('a/b')
	assert !is_app_file_segment('a b')
}

fn test_program_owned_and_folder_change_rules() {
	assert is_program_owned(.cache, ['work'])
	assert is_program_owned(.app, ['apps', 'my-app', 'a.txt'])
	assert is_program_owned(.app, ['work', 'job1'])
	assert !is_program_owned(.app, ['notes', 'a.txt'])
	assert !is_program_owned(.resource, ['builtin-apps', 'dez-cuts'])

	assert allows_folder_change(.app, ['apps', 'my-app'])
	assert !allows_folder_change(.app, ['apps'])
	assert !allows_folder_change(.app, ['work'])
	assert !allows_folder_change(.app, ['other', 'sub'])
	assert !allows_folder_change(.resource, ['builtin-apps', 'dez-cuts'])
	assert allows_folder_change(.cache, ['work'])
}

fn test_roots_and_private_permissions() {
	tmp := setup_test_persistence_env('roots')
	defer { cleanup_test_persistence_env(tmp) }

	app_dir := app_data_dir()!
	assert app_dir == os.join_path(tmp, 'home', '.config', 'dez')
	$if linux {
		c_dir := cache_dir()!
		assert c_dir == os.join_path(tmp, 'cache', 'dez')
	}

	save_app_file_text(.app, 'apps/demo/hello.txt', 'world')!
	loaded := load_app_file_text(.app, 'apps/demo/hello.txt')!
	assert loaded == 'world'

	$if !windows {
		file_path := os.join_path(app_dir, 'apps', 'demo', 'hello.txt')
		dir_path := os.join_path(app_dir, 'apps', 'demo')
		mut fst := C.stat{}
		assert C.lstat(&char(file_path.str), &fst) == 0
		assert (fst.st_mode & u32(0o777)) == u32(0o600)
		mut dst := C.stat{}
		assert C.lstat(&char(dir_path.str), &dst) == 0
		assert (dst.st_mode & u32(0o777)) == u32(0o700)
	}
}

fn test_symlink_rejection_in_app_and_cache() {
	$if windows {
		return
	}
	tmp := setup_test_persistence_env('symlink')
	defer { cleanup_test_persistence_env(tmp) }

	secret := os.join_path(tmp, 'outside.txt')
	os.write_file(secret, 'top-secret')!

	app_dir := app_data_dir()!
	apps_dir := os.join_path(app_dir, 'apps', 'demo')
	make_private_folder(apps_dir)!
	link_path := os.join_path(apps_dir, 'leak.txt')
	os.symlink(secret, link_path)!

	assert has_link_below(app_dir, ['apps', 'demo', 'leak.txt'])!
	mut read_err := false
	load_app_file_text(.app, 'apps/demo/leak.txt') or { read_err = true }
	assert read_err

	mut write_err := false
	save_app_file_text(.app, 'apps/demo/leak.txt', 'overwrite') or { write_err = true }
	assert write_err
	assert os.read_file(secret)! == 'top-secret'
}

fn test_conversation_crud_and_null_content() {
	tmp := setup_test_persistence_env('conv')
	defer { cleanup_test_persistence_env(tmp) }

	save_conversation_file('chat-1', '{"title":"First"}')!
	assert os.is_file(os.join_path(app_data_dir()!, 'conversations', 'chat-1.md'))
	loaded := load_conversation_file('chat-1')!.value
	assert loaded != none
	if c := loaded {
		assert c.id == 'chat-1'
		assert (c.content or { '' }) == '{"title":"First"}'
	}

	summaries := list_conversation_files(false)!
	assert summaries.len == 1
	assert summaries[0].content == none
	assert summaries[0].to_json().contains('"content":null')

	full_list := list_conversation_files(true)!
	assert full_list.len == 1
	assert (full_list[0].content or { '' }) == '{"title":"First"}'

	delete_conversation_file('chat-1')!
	after := load_conversation_file('chat-1')!.value
	assert after == none
}

fn test_move_list_tree_and_export() {
	tmp := setup_test_persistence_env('tree')
	defer { cleanup_test_persistence_env(tmp) }

	// get_app_dir resolves app, cache, resource
	assert get_app_dir(.app)! == app_data_dir()!
	assert get_app_dir(.cache)! == cache_dir()!
	assert get_app_dir(.resource)! == resource_dir()!

	// save_app_file allows user-root paths (e.g. app_state.json, assets/images/pic.png)
	save_app_file_text(.app, 'app_state.json', '{"ok":true}')!
	assert load_app_file_text(.app, 'app_state.json')! == '{"ok":true}'
	assert load_app_file_text(.app, 'missing_state.json')! == ''

	save_app_file_text(.app, 'apps/a/one.txt', '1')!
	save_app_file_text(.app, 'apps/a/two.txt', '22')!
	create_folder(.app, 'apps/a/sub')!
	save_app_file_text(.app, 'apps/a/sub/nested.txt', 'deep')!

	files := list_app_files(.app, 'apps/a', false)!
	assert files.len == 2
	assert files[0].name == 'one.txt'
	assert files[1].name == 'two.txt'

	folders := list_app_files(.app, 'apps/a', true)!
	assert folders.len == 1
	assert folders[0].name == 'sub'
	assert folders[0].size == 0

	// Tree walk includes subdirectories recursively and emits "path" in JSON
	full_tree := list_file_tree(.app, 'apps/a', 100)!
	assert full_tree.kind == 'folder'
	assert !full_tree.more
	tree_json := full_tree.to_json()
	assert tree_json.contains('"path":"sub/nested.txt"')
	assert !tree_json.contains('"name":')

	// max_entries = 0 reports more = true for non-empty folder
	zero_tree := list_file_tree(.app, 'apps/a', 0)!
	assert zero_tree.entries.len == 0
	assert zero_tree.more

	// Tree truncation at max_entries = 2
	tree := list_file_tree(.app, 'apps/a', 2)!
	assert tree.kind == 'folder'
	assert tree.entries.len == 2
	assert tree.more

	// Cross-root move (cache -> app) and replace existing file
	save_app_file_text(.cache, 'work/temp_clip.txt', 'clip-v2')!
	save_app_file_text(.app, 'assets/clip.txt', 'clip-v1')!
	move_app_file(.cache, 'work/temp_clip.txt', .app, 'assets/clip.txt')!
	assert load_app_file_text(.app, 'assets/clip.txt')! == 'clip-v2'
	assert load_app_file_text(.cache, 'work/temp_clip.txt')! == ''

	// Move file within app root
	move_app_file(.app, 'apps/a/one.txt', .app, 'apps/a/sub/moved.txt')!
	assert load_app_file_text(.app, 'apps/a/sub/moved.txt')! == '1'

	// Moving folder into own descendant fails
	mut self_move_err := false
	move_app_file(.app, 'apps/a', .app, 'apps/a/sub') or { self_move_err = true }
	assert self_move_err

	// Writing to resource fails
	mut res_err := false
	save_app_file_text(.resource, 'builtin-apps/x/a.txt', 'nope') or { res_err = true }
	assert res_err

	// Export file from app & external symlink source
	dest := os.join_path(tmp, 'exported.txt')
	export_app_file(.app, 'apps/a/two.txt', dest)!
	assert os.read_file(dest)! == '22'

	$if !windows {
		real_ext := os.join_path(tmp, 'real_ext.txt')
		link_ext := os.join_path(tmp, 'link_ext.txt')
		os.write_file(real_ext, 'linked-ok')!
		os.symlink(real_ext, link_ext)!
		dest2 := os.join_path(tmp, 'exported_link.txt')
		export_file(link_ext, dest2)!
		assert os.read_file(dest2)! == 'linked-ok'

		// Symlink inside program-owned link_roots is rejected by export_file
		bad_link := os.join_path(cache_dir()!, 'work', 'bad_export_link.txt')
		make_private_folder(os.dir(bad_link))!
		os.symlink(real_ext, bad_link)!
		mut exp_err := false
		export_file(bad_link, os.join_path(tmp, 'blocked.txt')) or { exp_err = true }
		assert exp_err
	}

	// delete_app_file with folder=true removes recursively
	delete_app_file(.app, 'apps/a/sub', true)!
	assert list_file_tree(.app, 'apps/a/sub', 10)!.kind == 'missing'
}

fn test_posix_stat_lstat_cross_platform() {
	tmp := setup_test_persistence_env('stat')
	defer { cleanup_test_persistence_env(tmp) }

	missing := os.join_path(tmp, 'does_not_exist.txt')
	st_miss := posix_lstat(missing)!
	assert !st_miss.exists
	st_miss2 := posix_stat(missing)!
	assert !st_miss2.exists

	dir_path := os.join_path(tmp, 'subdir_café')
	os.mkdir_all(dir_path)!
	st_dir := posix_lstat(dir_path)!
	assert st_dir.exists
	assert st_dir.is_dir
	assert !st_dir.is_reg
	assert !st_dir.is_lnk

	file_path := os.join_path(dir_path, '日本語_notes.txt')
	payload := 'cross-platform-metadata-payload'
	os.write_file(file_path, payload)!
	st_file := posix_lstat(file_path)!
	assert st_file.exists
	assert st_file.is_reg
	assert !st_file.is_dir
	assert !st_file.is_lnk
	assert st_file.size == u64(payload.len)
	assert st_file.mtime > 0

	st_file2 := posix_stat(file_path)!
	assert st_file2.exists
	assert st_file2.is_reg
	assert st_file2.size == u64(payload.len)
}

fn test_write_private_file_uses_exclusive_temp_name() {
	$if windows {
		return
	}
	tmp := setup_test_persistence_env('excl')
	defer { cleanup_test_persistence_env(tmp) }

	app_dir := app_data_dir()!
	target := os.join_path(app_dir, 'apps', 'demo', 'note.txt')
	make_private_folder(os.dir(target))!

	// Pre-create a symlink at the next predicted temp sequence number
	mut st := unsafe { g_tmp_seq }
	st.mu.@lock()
	next_seq := st.seq + 1
	st.mu.unlock()
	outside := os.join_path(tmp, 'trap.txt')
	os.write_file(outside, 'keep-me')!
	trap := os.join_path(os.dir(target), '.${os.getpid()}.${next_seq}.tmp')
	os.symlink(outside, trap)!

	// write_private_file must skip the occupied name and never overwrite trap target
	write_private_file(target, 'safe-content'.bytes())!
	assert os.read_file(target)! == 'safe-content'
	assert os.read_file(outside)! == 'keep-me'
}

fn test_load_app_file_text_rejects_invalid_utf8() {
	tmp := setup_test_persistence_env('utf8')
	defer { cleanup_test_persistence_env(tmp) }

	// Missing file still returns empty string cleanly.
	assert load_app_file_text(.app, 'apps/demo/missing.txt')! == ''

	// Invalid UTF-8 bytes must return an error rather than collapsing to empty string.
	save_app_file_bytes(.app, 'apps/demo/bad_utf8.bin', [u8(0x61), 0xFF, 0xFE])!
	mut failed := false
	_ := load_app_file_text(.app, 'apps/demo/bad_utf8.bin') or {
		failed = true
		''
	}
	assert failed
}
