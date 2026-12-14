module main

import os

fn setup_test_keystore_env(tag string) string {
	tmp := os.join_path(os.temp_dir(), 'dez_keys_test_${tag}_${os.getpid()}')
	os.rmdir_all(tmp) or {}
	home := os.join_path(tmp, 'home')
	os.mkdir_all(home) or {}
	os.setenv('HOME', home, true)
	os.setenv('USERPROFILE', home, true)
	return tmp
}

fn test_provider_id_validation() {
	assert is_valid_provider_id('openai')
	assert is_valid_provider_id('anthropic_v2-beta')
	assert !is_valid_provider_id('copilot')
	assert !is_valid_provider_id('')
	assert !is_valid_provider_id('bad/id')
	assert !is_valid_provider_id('bad..id')
}

fn test_key_store_crud_and_copilot_reset() {
	tmp := setup_test_keystore_env('crud')
	defer { os.rmdir_all(tmp) or {} }

	save_provider_secret('openai', 'sk-test-123')!
	save_provider_secret('anthropic', 'ant-456')!
	assert get_provider_secret('openai')! == 'sk-test-123'
	assert get_configured_provider_ids()! == ['anthropic', 'openai']

	// Copilot entry stores github_token and resets stale copilot_token on re-save
	update_keys(fn (mut keys map[string]ProviderKeyEntry) !bool {
		keys['copilot'] = ProviderKeyEntry{
			github_token:             'ghu_old'
			copilot_token:            'cop_stale'
			copilot_token_expires_at: 9999999999
		}
		return true
	})!
	save_provider_secret('copilot', 'ghu_new')!
	keys := load_keys()!
	cop := keys['copilot']!
	assert cop.github_token == 'ghu_new'
	assert cop.copilot_token == ''
	assert cop.copilot_token_expires_at == 0

	delete_provider_secret('openai')!
	assert get_provider_secret('openai')! == ''
	assert get_configured_provider_ids()! == ['anthropic', 'copilot']

	$if !windows {
		kf := os.join_path(app_data_dir()!, key_file_name)
		mut st := C.stat{}
		assert C.lstat(&char(kf.str), &st) == 0
		assert (st.st_mode & u32(0o777)) == u32(0o600)
	}
}

fn test_key_store_malformed_json_redacts_secrets() {
	tmp := setup_test_keystore_env('redact')
	defer { os.rmdir_all(tmp) or {} }

	dir := app_data_dir()!
	make_private_folder(dir)!
	kf := os.join_path(dir, key_file_name)
	os.write_file(kf, '{"openai":{"api_key":"SUPER_SECRET_TOKEN_VALUE"')!

	mut err_msg := ''
	load_keys() or { err_msg = err.msg() }
	assert err_msg.len > 0
	assert !err_msg.contains('SUPER_SECRET_TOKEN_VALUE')
}

fn test_key_store_rejects_symlink() {
	$if windows {
		return
	}
	tmp := setup_test_keystore_env('symlink')
	defer { os.rmdir_all(tmp) or {} }

	dir := app_data_dir()!
	make_private_folder(dir)!
	outside := os.join_path(tmp, 'real.json')
	os.write_file(outside, '{"openai":{"api_key":"leaked"}}')!
	os.symlink(outside, os.join_path(dir, key_file_name))!

	mut failed := false
	get_provider_secret('openai') or { failed = true }
	assert failed
}
