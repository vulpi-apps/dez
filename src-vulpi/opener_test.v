module main

import os

fn setup_test_opener_env(tag string) string {
	tmp := os.join_path(os.temp_dir(), 'dez_opener_test_${tag}_${os.getpid()}')
	os.rmdir_all(tmp) or {}
	home := os.join_path(tmp, 'home')
	res := os.join_path(tmp, 'res')
	os.mkdir_all(home) or {}
	os.mkdir_all(os.join_path(res, 'builtin-apps', 'dez-cuts')) or {}
	os.mkdir_all(os.join_path(res, 'builtin-apps', 'dotted.app')) or {}
	os.setenv('HOME', home, true)
	os.setenv('USERPROFILE', home, true)
	set_resource_dir(res)
	return tmp
}

fn cleanup_test_opener_env(tmp string) {
	set_resource_dir('')
	os.rmdir_all(tmp) or {}
}

fn test_openable_folder_name_disallows_dots() {
	assert is_openable_folder_name('conv_1-2')
	assert is_openable_folder_name('dez-cuts')
	assert !is_openable_folder_name('conv_1.2')
	assert !is_openable_folder_name('MyApp.app')
	assert !is_openable_folder_name('.')
	assert !is_openable_folder_name('..')
}

fn test_check_allowed_open_path_rules() {
	tmp := setup_test_opener_env('open')
	defer { cleanup_test_opener_env(tmp) }

	app_dir := app_data_dir()!
	make_private_folder(os.join_path(app_dir, 'apps', 'my_app'))!
	make_private_folder(os.join_path(app_dir, 'apps', 'bad.app'))!
	make_private_folder(os.join_path(app_dir, 'work', 'conv_1-2'))!
	make_private_folder(os.join_path(app_dir, 'work', 'conv_1.2'))!
	make_private_folder(os.join_path(app_dir, 'notes'))!

	assert check_allowed_open_path(app_dir)! == app_dir
	assert check_allowed_open_path(os.join_path(app_dir, 'apps', 'my_app'))! == os.join_path(app_dir,
		'apps', 'my_app')
	assert check_allowed_open_path(os.join_path(app_dir, 'work', 'conv_1-2'))! == os.join_path(app_dir,
		'work', 'conv_1-2')

	res_dir := resource_dir()!
	assert check_allowed_open_path(os.join_path(res_dir, 'builtin-apps', 'dez-cuts'))! == os.join_path(res_dir,
		'builtin-apps', 'dez-cuts')

	for refused in [
		os.join_path(app_dir, 'apps'),
		os.join_path(app_dir, 'work'),
		os.join_path(app_dir, 'notes'),
		os.join_path(app_dir, 'apps', 'bad.app'),
		os.join_path(app_dir, 'work', 'conv_1.2'),
		os.join_path(res_dir, 'builtin-apps', 'dotted.app'),
		tmp,
	] {
		mut blocked := false
		check_allowed_open_path(refused) or { blocked = true }
		assert blocked, 'expected open_path to reject ${refused}'
	}

	$if !windows {
		real_out := os.join_path(tmp, 'outside_dir')
		os.mkdir_all(real_out)!
		sym_work := os.join_path(app_dir, 'work', 'linked_work')
		os.symlink(real_out, sym_work)!
		mut sym_blocked := false
		check_allowed_open_path(sym_work) or { sym_blocked = true }
		assert sym_blocked
	}
}

fn test_check_allowed_external_url_and_reveal_path() {
	assert check_allowed_external_url('https://github.com/vulpi-apps/dez')! == 'https://github.com/vulpi-apps/dez'
	assert check_allowed_external_url('mailto:test@example.com')! == 'mailto:test@example.com'

	for bad_url in ['', 'file:///etc/passwd', 'javascript:alert(1)', 'https://user:pass@example.com/',
		'ftp://example.com/a'] {
		mut rejected := false
		check_allowed_external_url(bad_url) or { rejected = true }
		assert rejected, 'expected external url check to reject ${bad_url}'
	}

	tmp := setup_test_opener_env('reveal')
	defer { cleanup_test_opener_env(tmp) }
	target := os.join_path(tmp, 'sample.txt')
	os.write_file(target, 'hi')!
	assert check_revealable_path(target)! == target

	for bad_rev in ['', 'relative/file.txt', os.join_path(tmp, '..', 'sample.txt'),
		os.join_path(tmp, 'missing.txt')] {
		mut rejected := false
		check_revealable_path(bad_rev) or { rejected = true }
		assert rejected, 'expected reveal check to reject ${bad_rev}'
	}
}
