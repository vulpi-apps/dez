module main

import net.urllib
import os
import vulpi.webview

pub const locked_policy = "default-src 'none'; sandbox"
pub const no_such_app_file_msg = 'No such file in this app.'
pub const dez_rule_list = '[{"trigger":{"url-filter":"^https?:","load-context":["child-frame"]},"action":{"type":"block"}},{"trigger":{"url-filter":"^wss?:","load-context":["child-frame"]},"action":{"type":"block"}}]'

pub fn embedded_app_client_js() []u8 {
	return $embed_file('app_client.js').to_bytes()
}

pub fn app_policy(app string) string {
	origin := $if windows {
		'http://dezapp.localhost/${app}/'
	} $else {
		'dezapp://localhost/${app}/'
	}
	return "default-src 'none'; sandbox allow-scripts; script-src ${origin} blob: data: 'unsafe-inline' 'unsafe-eval' 'wasm-unsafe-eval'; style-src ${origin} blob: data: 'unsafe-inline'; img-src ${origin} blob: data:; font-src ${origin} blob: data:; media-src ${origin} blob: data:; connect-src ${origin} blob: data:; worker-src blob:; frame-src 'none'; form-action 'none'; base-uri 'none'; webrtc 'block'"
}

fn app_response_headers(app string) map[string]string {
	return {
		'Content-Security-Policy':     app_policy(app)
		'X-Content-Type-Options':      'nosniff'
		'Access-Control-Allow-Origin': '*'
		'Cache-Control':               'no-store'
		'Accept-Ranges':               'bytes'
	}
}

fn locked_error_response(status int, reason string, msg string) webview.ProtocolResponse {
	mut headers := {
		'Content-Type':                'text/plain; charset=utf-8'
		'Content-Security-Policy':     locked_policy
		'X-Content-Type-Options':      'nosniff'
		'Access-Control-Allow-Origin': '*'
		'Cache-Control':               'no-store'
	}
	if status == 405 {
		headers['Allow'] = 'GET'
	}
	return webview.ProtocolResponse{
		status:    status
		reason:    reason
		mime_type: 'text/plain; charset=utf-8'
		body:      msg.bytes()
		headers:   headers
	}
}

pub fn allows_navigation_with_dev(raw_url string, dev_origin string) bool {
	trimmed := raw_url.trim_space()
	if trimmed.len == 0 || trimmed == 'about:blank' {
		return true
	}
	parsed := urllib.parse(trimmed) or { return false }
	scheme := parsed.scheme.to_lower()
	host := parsed.hostname().to_lower()
	if scheme == 'vulpi' && host == 'app' {
		return true
	}
	if scheme == 'dezapp' && host == 'localhost' {
		return true
	}
	if scheme == 'http' && host == 'dezapp.localhost' {
		return true
	}
	if dev_origin.len > 0 && scheme == 'http' {
		origin := '${scheme}://${parsed.host}'
		if origin == dev_origin {
			return true
		}
	}
	return false
}

pub fn allows_navigation(raw_url string) bool {
	$if !prod {
		return allows_navigation_with_dev(raw_url, 'http://localhost:1420')
	}
	return allows_navigation_with_dev(raw_url, '')
}

pub fn parse_dezapp_uri(raw_uri string) !(string, string) {
	parsed := urllib.parse(raw_uri) or { return error('Invalid dezapp URI.') }
	scheme := parsed.scheme.to_lower()
	host := parsed.hostname().to_lower()
	is_dezapp := (scheme == 'dezapp' && host == 'localhost')
		|| (scheme == 'http' && host == 'dezapp.localhost')
	if !is_dezapp || parsed.port().len > 0 {
		return error('Unsupported dezapp origin.')
	}
	raw_path := urllib.path_unescape(parsed.path) or { return error('Invalid URI path encoding.') }
	trimmed := raw_path.trim_left('/')
	if trimmed.len == 0 {
		return error('Missing app name in dezapp URI.')
	}
	slash_idx := trimmed.index('/') or { return error('Missing app file path.') }
	app := trimmed[..slash_idx]
	if !is_app_file_segment(app) {
		return error('Invalid app name.')
	}
	rel := trimmed[slash_idx + 1..]
	if rel.len == 0 || rel.ends_with('/') {
		return error('Invalid app file path.')
	}
	return app, rel
}

fn request_range_header(req webview.ProtocolRequest) string {
	if req.raw_range.len > 0 {
		return req.raw_range
	}
	if req.range.len > 0 {
		return req.range
	}
	for k, v in req.headers {
		if k.to_lower() == 'range' {
			return v
		}
	}
	return ''
}

fn resolve_app_file_path(app string, rel string) !string {
	parts := split_relative_path(rel)!
	if app_dir := app_data_dir() {
		apps_base := os.join_path(app_dir, 'apps', app)
		if !has_link_below(app_dir, ['apps', app])! {
			if !has_link_below(apps_base, parts)! {
				mut candidate := apps_base
				for p in parts {
					candidate = os.join_path(candidate, p)
				}
				st := posix_lstat(candidate)!
				if st.exists && st.is_reg && !st.is_lnk {
					return candidate
				}
			}
		}
	}
	res_base := resource_dir()!
	mut builtin := os.join_path(res_base, 'builtin-apps', app)
	for p in parts {
		builtin = os.join_path(builtin, p)
	}
	st_b := posix_stat(builtin)!
	if st_b.exists && st_b.is_reg {
		return builtin
	}
	return error('App file not found.')
}

pub fn dez_app_content_type(file_path string) string {
	ext := os.file_ext(file_path).trim_left('.').to_lower()
	return match ext {
		'html', 'htm' { 'text/html; charset=utf-8' }
		'js', 'mjs' { 'text/javascript; charset=utf-8' }
		'css' { 'text/css; charset=utf-8' }
		'json', 'map' { 'application/json' }
		'txt', 'md' { 'text/plain; charset=utf-8' }
		'csv' { 'text/csv; charset=utf-8' }
		'xml' { 'application/xml' }
		'wasm' { 'application/wasm' }
		'svg' { 'image/svg+xml' }
		'png' { 'image/png' }
		'jpg', 'jpeg' { 'image/jpeg' }
		'gif' { 'image/gif' }
		'webp' { 'image/webp' }
		'avif' { 'image/avif' }
		'bmp' { 'image/bmp' }
		'ico' { 'image/x-icon' }
		'woff2' { 'font/woff2' }
		'woff' { 'font/woff' }
		'ttf' { 'font/ttf' }
		'otf' { 'font/otf' }
		'mp3' { 'audio/mpeg' }
		'wav' { 'audio/wav' }
		'ogg', 'oga', 'opus' { 'audio/ogg' }
		'm4a' { 'audio/mp4' }
		'aac' { 'audio/aac' }
		'flac' { 'audio/flac' }
		'weba' { 'audio/webm' }
		'mp4', 'm4v' { 'video/mp4' }
		'webm' { 'video/webm' }
		'ogv' { 'video/ogg' }
		'mov' { 'video/quicktime' }
		else { 'application/octet-stream' }
	}
}

pub fn handle_dezapp_request(req webview.ProtocolRequest) !webview.ProtocolResponse {
	method := if req.method.len == 0 { 'GET' } else { req.method.to_upper() }
	if method != 'GET' {
		return locked_error_response(405, 'Method Not Allowed', 'The files of an app can only be read.')
	}
	app, rel := parse_dezapp_uri(req.uri) or {
		return locked_error_response(404, 'Not Found', no_such_app_file_msg)
	}
	headers := app_response_headers(app)
	range_hdr := request_range_header(req)

	if rel == '~dez.js' {
		return webview.build_ranged_bytes_response(embedded_app_client_js(),
			'application/javascript; charset=utf-8', method, range_hdr, headers)
	}

	if rel.starts_with('~libs/') {
		subpath := rel['~libs/'.len..]
		parts := split_relative_path(subpath) or {
			return locked_error_response(404, 'Not Found', no_such_app_file_msg)
		}
		res_base := resource_dir() or {
			return locked_error_response(404, 'Not Found', no_such_app_file_msg)
		}
		libs_root := os.join_path(res_base, 'libs')
		mut lib_file := libs_root
		for p in parts {
			lib_file = os.join_path(lib_file, p)
		}
		st := posix_lstat(lib_file) or {
			return locked_error_response(404, 'Not Found', no_such_app_file_msg)
		}
		if !st.exists || !st.is_reg || st.is_lnk {
			return locked_error_response(404, 'Not Found', no_such_app_file_msg)
		}
		mime := dez_app_content_type(lib_file)
		return webview.stream_protocol_file_with_method(lib_file, mime, method, range_hdr,
			headers) or {
			return locked_error_response(404, 'Not Found', no_such_app_file_msg)
		}
	}

	file_path := resolve_app_file_path(app, rel) or {
		return locked_error_response(404, 'Not Found', no_such_app_file_msg)
	}
	mime := dez_app_content_type(file_path)
	return webview.stream_protocol_file_with_method(file_path, mime, method, range_hdr,
		headers) or { return locked_error_response(404, 'Not Found', no_such_app_file_msg) }
}

pub fn parse_asset_uri(raw_uri string) !string {
	parsed := urllib.parse(raw_uri) or { return error('Invalid asset URI.') }
	scheme := parsed.scheme.to_lower()
	host := parsed.hostname().to_lower()
	is_asset := (scheme == 'asset' && (host == 'localhost' || host == ''))
		|| (scheme == 'http' && host == 'asset.localhost')
	if !is_asset {
		return error('Unsupported asset origin.')
	}
	decoded := urllib.path_unescape(parsed.path) or { return error('Invalid asset path encoding.') }
	if decoded.contains('\0') {
		return error('Invalid NUL byte in asset path.')
	}
	for seg in decoded.replace('\\', '/').split('/') {
		if seg == '..' {
			return error('Path traversal is not allowed in asset URI.')
		}
	}
	$if windows {
		clean := decoded.trim_left('/').replace('/', '\\')
		if clean.len == 0 {
			return error('Missing asset path.')
		}
		return clean
	} $else {
		if decoded.len == 0 || decoded == '/' {
			return error('Missing asset path.')
		}
		return if decoded.starts_with('/') { decoded } else { '/${decoded}' }
	}
}

pub fn handle_asset_request(req webview.ProtocolRequest) !webview.ProtocolResponse {
	method := if req.method.len == 0 { 'GET' } else { req.method.to_upper() }
	if method != 'GET' && method != 'HEAD' {
		return locked_error_response(405, 'Method Not Allowed', 'Method not allowed.')
	}
	file_path := parse_asset_uri(req.uri) or {
		return locked_error_response(400, 'Bad Request', err.msg())
	}
	st := posix_stat(file_path) or {
		return locked_error_response(500, 'Internal Server Error', err.msg())
	}
	if !st.exists || !st.is_reg {
		return locked_error_response(404, 'Not Found', 'Asset file not found.')
	}
	range_hdr := request_range_header(req)
	mime := dez_app_content_type(file_path)
	extra := {
		'Access-Control-Allow-Origin': '*'
		'X-Content-Type-Options':      'nosniff'
		'Cache-Control':               'no-store'
		'Accept-Ranges':               'bytes'
	}
	return webview.stream_protocol_file_with_method(file_path, mime, method, range_hdr,
		extra) or { return locked_error_response(500, 'Internal Server Error', err.msg()) }
}

pub fn register_dez_schemes(mut reg webview.ProtocolRegistry) !&webview.SchemeGate {
	raw_opts := webview.CustomSchemeOptions{
		allow_raw_uri: true
	}
	reg.register_scheme_handler_with_options('dezapp', handle_dezapp_request, raw_opts)!
	gate := reg.set_scheme_gate('dezapp', true)
	reg.register_scheme_handler_with_options('asset', handle_asset_request, raw_opts)!
	return gate
}
