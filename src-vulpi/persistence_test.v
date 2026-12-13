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
	os.setenv('XDG_CACHE_HOME', cache, true)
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

	save_app_file_text(.app, 'apps/a/one.txt', '1')!
	save_app_file_text(.app, 'apps/a/two.txt', '22')!
	create_folder(.app, 'apps/a/sub')!

	entries := list_app_files(.app, 'apps/a')!
	assert entries.len == 2
	assert entries[0].name == 'one.txt'
	assert entries[1].name == 'two.txt'

	// Tree truncation at max_entries = 2 (total 3 entries: one.txt, sub, two.txt)
	tree := list_file_tree(.app, 'apps/a', 2)!
	assert tree.kind == 'folder'
	assert tree.entries.len == 2
	assert tree.more

	// Move file cleanly
	move_app_file(.app, 'apps/a/one.txt', 'apps/a/sub/moved.txt')!
	assert load_app_file_text(.app, 'apps/a/sub/moved.txt')! == '1'

	// Moving into own descendant fails
	mut self_move_err := false
	move_app_file(.app, 'apps/a', 'apps/a/sub') or { self_move_err = true }
	assert self_move_err

	// Writing to resource fails
	mut res_err := false
	save_app_file_text(.resource, 'builtin-apps/x/a.txt', 'nope') or { res_err = true }
	assert res_err

	// Export file
	dest := os.join_path(tmp, 'exported.txt')
	export_app_file(.app, 'apps/a/two.txt', dest)!
	assert os.read_file(dest)! == '22'
}
