module main

import json2
import os
import sync

pub const key_file_name = 'provider_keys.json'
pub const max_key_file_bytes = u64(1024 * 1024)

pub struct ProviderKeyEntry {
pub mut:
	api_key                  string
	github_token             string
	copilot_token            string
	copilot_token_expires_at u64
}

@[heap]
struct KeyStoreState {
mut:
	mu &sync.Mutex = sync.new_mutex()
}

const g_key_store_state = &KeyStoreState{}

pub fn is_valid_provider_id(id string) bool {
	if id.len == 0 || id == 'copilot' {
		return false
	}
	for ch in id {
		is_ok := (ch >= `a` && ch <= `z`) || (ch >= `A` && ch <= `Z`)
			|| (ch >= `0` && ch <= `9`) || ch == `_` || ch == `-`
		if !is_ok {
			return false
		}
	}
	return true
}

fn validate_provider_or_copilot(id string) !string {
	if id == 'copilot' || is_valid_provider_id(id) {
		return id
	}
	return error('Invalid provider id.')
}

fn key_store_path() !(string, string) {
	app_dir := app_data_dir()!
	return app_dir, os.join_path(app_dir, key_file_name)
}

fn load_keys_unlocked() !map[string]ProviderKeyEntry {
	app_dir, path := key_store_path()!
	if has_link_below(app_dir, [key_file_name])! {
		return error('Symlinks are not allowed for provider keys.')
	}
	st := posix_lstat(path)!
	if !st.exists {
		return map[string]ProviderKeyEntry{}
	}
	data := read_plain_file_bytes(path, max_key_file_bytes, false)!
	text := validate_utf8_bytes(data)!
	if text.trim_space().len == 0 {
		return map[string]ProviderKeyEntry{}
	}
	doc := json2.decode[json2.Any](text) or {
		return error('Stored provider keys file is malformed JSON.')
	}
	raw_map := doc.as_map()
	mut out := map[string]ProviderKeyEntry{}
	for k, v in raw_map {
		m := v.as_map()
		mut entry := ProviderKeyEntry{}
		if ak := m['api_key'] {
			entry.api_key = ak.str()
		}
		if gt := m['github_token'] {
			entry.github_token = gt.str()
		}
		if ct := m['copilot_token'] {
			entry.copilot_token = ct.str()
		}
		if exp := m['copilot_token_expires_at'] {
			entry.copilot_token_expires_at = exp.u64()
		}
		out[k] = entry
	}
	return out
}

fn encode_key_map(keys map[string]ProviderKeyEntry) string {
	mut names := keys.keys()
	names.sort()
	mut pairs := []string{cap: names.len}
	for name in names {
		entry := keys[name]
		mut fields := []string{}
		if entry.api_key.len > 0 {
			fields << '"api_key":${json_quote(entry.api_key)}'
		}
		if entry.github_token.len > 0 {
			fields << '"github_token":${json_quote(entry.github_token)}'
		}
		if entry.copilot_token.len > 0 {
			fields << '"copilot_token":${json_quote(entry.copilot_token)}'
		}
		if entry.copilot_token_expires_at > 0 {
			fields << '"copilot_token_expires_at":${entry.copilot_token_expires_at}'
		}
		pairs << '${json_quote(name)}:{${fields.join(',')}}'
	}
	return '{${pairs.join(',')}}'
}

fn save_keys_unlocked(keys map[string]ProviderKeyEntry) ! {
	app_dir, path := key_store_path()!
	if has_link_below(app_dir, [key_file_name])! {
		return error('Symlinks are not allowed for provider keys.')
	}
	json_str := encode_key_map(keys)
	write_private_file(path, json_str.bytes())!
}

pub fn load_keys() !map[string]ProviderKeyEntry {
	mut st := unsafe { g_key_store_state }
	st.mu.@lock()
	defer {
		st.mu.unlock()
	}
	return load_keys_unlocked()
}

pub fn update_keys(mut_fn fn (mut map[string]ProviderKeyEntry) !bool) ! {
	mut st := unsafe { g_key_store_state }
	st.mu.@lock()
	defer {
		st.mu.unlock()
	}
	mut keys := load_keys_unlocked()!
	changed := mut_fn(mut keys)!
	if changed {
		save_keys_unlocked(keys)!
	}
}

pub fn get_provider_secret(provider_id string) !string {
	id := validate_provider_or_copilot(provider_id)!
	keys := load_keys()!
	entry := keys[id] or { return '' }
	secret := if id == 'copilot' { entry.github_token } else { entry.api_key }
	return secret
}

pub fn save_provider_secret(provider_id string, secret string) ! {
	id := validate_provider_or_copilot(provider_id)!
	if secret.trim_space().len == 0 {
		return error('Secret cannot be empty.')
	}
	update_keys(fn [id, secret] (mut keys map[string]ProviderKeyEntry) !bool {
		mut entry := keys[id] or { ProviderKeyEntry{} }
		if id == 'copilot' {
			entry.github_token = secret
			entry.copilot_token = ''
			entry.copilot_token_expires_at = 0
		} else {
			entry.api_key = secret
		}
		keys[id] = entry
		return true
	})!
}

pub fn delete_provider_secret(provider_id string) ! {
	id := validate_provider_or_copilot(provider_id)!
	update_keys(fn [id] (mut keys map[string]ProviderKeyEntry) !bool {
		if id !in keys {
			return false
		}
		keys.delete(id)
		return true
	})!
}

pub fn get_configured_provider_ids() ![]string {
	keys := load_keys()!
	mut ids := []string{}
	for id, entry in keys {
		has_secret := if id == 'copilot' {
			entry.github_token.len > 0
		} else {
			entry.api_key.len > 0
		}
		if has_secret {
			ids << id
		}
	}
	ids.sort()
	return ids
}
