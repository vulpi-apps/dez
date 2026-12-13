module main

import json2
import net.http
import time

pub const github_client_id = 'Iv1.b507a08c87ecfe98'
pub const copilot_request_timeout_ms = 20_000
pub const copilot_expiry_leeway_secs = u64(60)
pub const github_device_code_url = 'https://github.com/login/device/code'
pub const github_access_token_url = 'https://github.com/login/oauth/access_token'
pub const copilot_token_url = 'https://api.github.com/copilot_internal/v2/token'
pub const copilot_user_agent = 'GitHubCopilotChat/0.26.7'
pub const copilot_editor_version = 'vscode/1.99.3'
pub const copilot_editor_plugin_version = 'copilot-chat/0.26.7'

pub struct CopilotDeviceCodeResponse {
pub:
	device_code      string
	user_code        string
	verification_uri string
	expires_in       u64
	interval         u64
}

pub fn (r CopilotDeviceCodeResponse) to_json() string {
	return '{"deviceCode":${json_quote(r.device_code)},"userCode":${json_quote(r.user_code)},"verificationUri":${json_quote(r.verification_uri)},"expiresIn":${r.expires_in},"interval":${r.interval}}'
}

pub struct CopilotPollResult {
pub:
	status   string
	interval ?u64
	error    ?string
}

pub fn (r CopilotPollResult) to_json() string {
	interval_json := if iv := r.interval { '${iv}' } else { 'null' }
	err_json := if er := r.error { json_quote(er) } else { 'null' }
	return '{"status":${json_quote(r.status)},"interval":${interval_json},"error":${err_json}}'
}

fn copilot_timeout() time.Duration {
	return time.Duration(copilot_request_timeout_ms) * time.millisecond
}

fn build_copilot_headers(github_token string) http.Header {
	mut h := http.new_header()
	h.set(.accept, 'application/json')
	h.set(.user_agent, copilot_user_agent)
	h.set_custom('Editor-Version', copilot_editor_version) or {}
	h.set_custom('Editor-Plugin-Version', copilot_editor_plugin_version) or {}
	if github_token.len > 0 {
		h.set(.authorization, 'token ${github_token}')
	}
	return h
}

pub fn copilot_start_device_flow_with_url(endpoint string) !CopilotDeviceCodeResponse {
	mut h := http.new_header()
	h.set(.accept, 'application/json')
	h.set(.content_type, 'application/json')
	h.set(.user_agent, copilot_user_agent)
	body := '{"client_id":${json_quote(github_client_id)},"scope":"read:user"}'
	mut req := http.Request{
		method:        .post
		url:           endpoint
		header:        h
		data:          body
		read_timeout:  copilot_timeout()
		write_timeout: copilot_timeout()
	}
	resp := req.do() or { return error('Failed to start Copilot device flow: ${err}') }
	if resp.status_code < 200 || resp.status_code >= 300 {
		return error('GitHub device flow request failed with HTTP ${resp.status_code}.')
	}
	return parse_device_code_response(resp.body)
}

pub fn parse_device_code_response(raw string) !CopilotDeviceCodeResponse {
	doc := json2.decode[json2.Any](raw) or {
		return error('Malformed device code response from GitHub.')
	}
	m := doc.as_map()
	device_code := (m['device_code'] or { json2.Any('') }).str()
	user_code := (m['user_code'] or { json2.Any('') }).str()
	verification_uri := (m['verification_uri'] or { json2.Any('') }).str()
	expires_in := (m['expires_in'] or { json2.Any(0) }).u64()
	interval := (m['interval'] or { json2.Any(5) }).u64()
	if device_code.len == 0 || user_code.len == 0 || verification_uri.len == 0 {
		return error('Incomplete device code response from GitHub.')
	}
	return CopilotDeviceCodeResponse{
		device_code:      device_code
		user_code:        user_code
		verification_uri: verification_uri
		expires_in:       expires_in
		interval:         if interval == 0 { u64(5) } else { interval }
	}
}

pub fn copilot_start_device_flow() !CopilotDeviceCodeResponse {
	return copilot_start_device_flow_with_url(github_device_code_url)
}

pub fn parse_poll_response(raw string) !CopilotPollResult {
	doc := json2.decode[json2.Any](raw) or {
		return error('Malformed OAuth poll response from GitHub.')
	}
	m := doc.as_map()
	if tok := m['access_token'] {
		token_str := tok.str()
		if token_str.len > 0 {
			save_provider_secret('copilot', token_str)!
			return CopilotPollResult{
				status: 'complete'
			}
		}
	}
	err_code := (m['error'] or { json2.Any('') }).str()
	err_desc := (m['error_description'] or { json2.Any('') }).str()
	interval_val := if iv := m['interval'] { ?u64(iv.u64()) } else { ?u64(none) }
	return match err_code {
		'authorization_pending' {
			CopilotPollResult{
				status:   'pending'
				interval: interval_val
			}
		}
		'slow_down' {
			CopilotPollResult{
				status:   'slow_down'
				interval: interval_val
			}
		}
		'expired_token' {
			CopilotPollResult{
				status: 'expired'
				error:  if err_desc.len > 0 { err_desc } else { 'Device code expired.' }
			}
		}
		'access_denied' {
			CopilotPollResult{
				status: 'denied'
				error:  if err_desc.len > 0 { err_desc } else { 'Authorization denied.' }
			}
		}
		else {
			msg := if err_desc.len > 0 {
				err_desc
			} else if err_code.len > 0 {
				err_code
			} else {
				'Unknown OAuth polling error.'
			}
			error(msg)
		}
	}
}

pub fn copilot_poll_device_flow_with_url(endpoint string, device_code string) !CopilotPollResult {
	if device_code.trim_space().len == 0 {
		return error('Device code cannot be empty.')
	}
	mut h := http.new_header()
	h.set(.accept, 'application/json')
	h.set(.content_type, 'application/json')
	h.set(.user_agent, copilot_user_agent)
	body := '{"client_id":${json_quote(github_client_id)},"device_code":${json_quote(device_code)},"grant_type":"urn:ietf:params:oauth:grant-type:device_code"}'
	mut req := http.Request{
		method:        .post
		url:           endpoint
		header:        h
		data:          body
		read_timeout:  copilot_timeout()
		write_timeout: copilot_timeout()
	}
	resp := req.do() or { return error('Failed to poll Copilot device flow: ${err}') }
	if resp.status_code < 200 || resp.status_code >= 300 {
		return error('GitHub OAuth poll failed with HTTP ${resp.status_code}.')
	}
	return parse_poll_response(resp.body)
}

pub fn copilot_poll_device_flow(device_code string) !CopilotPollResult {
	return copilot_poll_device_flow_with_url(github_access_token_url, device_code)
}

pub struct CopilotChatToken {
pub:
	token      string
	expires_at u64
}

pub fn (t CopilotChatToken) to_json() string {
	return '{"token":${json_quote(t.token)},"expires_at":${t.expires_at}}'
}

pub fn get_copilot_chat_token_with_url(endpoint string) !CopilotChatToken {
	keys := load_keys()!
	entry := keys['copilot'] or { return error('Copilot is not authenticated.') }
	if entry.github_token.len == 0 {
		return error('Copilot GitHub token is not configured.')
	}
	now := now_unix_secs()
	if entry.copilot_token.len > 0
		&& now + copilot_expiry_leeway_secs < entry.copilot_token_expires_at {
		return CopilotChatToken{
			token:      entry.copilot_token
			expires_at: entry.copilot_token_expires_at
		}
	}
	used_github_token := entry.github_token
	mut req := http.Request{
		method:        .get
		url:           endpoint
		header:        build_copilot_headers(used_github_token)
		read_timeout:  copilot_timeout()
		write_timeout: copilot_timeout()
	}
	resp := req.do() or { return error('Failed to refresh Copilot token: ${err}') }
	if resp.status_code < 200 || resp.status_code >= 300 {
		return error('Copilot token exchange failed with HTTP ${resp.status_code}.')
	}
	doc := json2.decode[json2.Any](resp.body) or {
		return error('Malformed Copilot token response.')
	}
	m := doc.as_map()
	new_token := (m['token'] or { json2.Any('') }).str()
	expires_at := (m['expires_at'] or { json2.Any(0) }).u64()
	if new_token.len == 0 || expires_at == 0 {
		return error('Incomplete Copilot token response.')
	}
	// Persist refreshed token only if github_token has not changed concurrently.
	update_keys(fn [used_github_token, new_token, expires_at] (mut cur map[string]ProviderKeyEntry) !bool {
		existing := cur['copilot'] or { return false }
		if existing.github_token != used_github_token {
			return false
		}
		mut updated := existing
		updated.copilot_token = new_token
		updated.copilot_token_expires_at = expires_at
		cur['copilot'] = updated
		return true
	})!
	return CopilotChatToken{
		token:      new_token
		expires_at: expires_at
	}
}

pub fn get_copilot_chat_token() !CopilotChatToken {
	return get_copilot_chat_token_with_url(copilot_token_url)
}
