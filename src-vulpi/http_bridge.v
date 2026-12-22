module main

import net
import net.http
import net.ssl
import net.urllib
import os
import strings
import sync
import time

pub const http_default_timeout_ms = u64(30_000)
pub const http_default_stream_timeout_ms = u64(300_000)
pub const http_max_timeout_ms = u64(600_000)
pub const http_default_max_bytes = u64(16) * 1024 * 1024
pub const http_default_download_max_bytes = u64(256) * 1024 * 1024
pub const http_max_unsaved_download_bytes = u64(64) * 1024
pub const http_max_redirects = 10
pub const http_max_header_bytes = 64 * 1024

pub struct HttpRequestInput {
pub:
	url       string
	method    string = 'GET'
	headers   map[string]string
	body      ?string
	timeout   ?u64
	max_bytes ?u64
}

pub struct HttpResponseHead {
pub:
	status      u16
	status_text string
	headers     [][]string
}

pub fn (h HttpResponseHead) to_json() string {
	mut hparts := []string{cap: h.headers.len}
	for kv in h.headers {
		if kv.len >= 2 {
			hparts << '[${json_quote(kv[0])},${json_quote(kv[1])}]'
		}
	}
	return '{"status":${h.status},"statusText":${json_quote(h.status_text)},"headers":[${hparts.join(',')}]}'
}

pub struct HttpBridgeResponse {
pub:
	status      u16
	status_text string
	headers     [][]string
	body        []u8
}

pub fn (r HttpBridgeResponse) to_json() string {
	mut hparts := []string{cap: r.headers.len}
	for kv in r.headers {
		if kv.len >= 2 {
			hparts << '[${json_quote(kv[0])},${json_quote(kv[1])}]'
		}
	}
	return '{"status":${r.status},"statusText":${json_quote(r.status_text)},"headers":[${hparts.join(',')}],"body":${encode_json_bytes(r.body)}}'
}

pub struct HttpDownloadInput {
pub:
	request_id    string
	url           string
	method        string = 'GET'
	headers       map[string]string
	body          ?string
	root          ?string
	path          ?string
	save          bool = true
	timeout       ?u64
	max_bytes     ?u64
	content_types []string
}

pub struct HttpDownloadResult {
pub:
	status      u16
	status_text string
	headers     [][]string
	saved       bool
	body        []u8
}

pub fn (r HttpDownloadResult) to_json() string {
	mut hparts := []string{cap: r.headers.len}
	for kv in r.headers {
		if kv.len >= 2 {
			hparts << '[${json_quote(kv[0])},${json_quote(kv[1])}]'
		}
	}
	return '{"status":${r.status},"statusText":${json_quote(r.status_text)},"headers":[${hparts.join(',')}],"saved":${r.saved},"body":${encode_json_bytes(r.body)}}'
}

fn encode_json_bytes(data []u8) string {
	mut parts := []string{cap: data.len}
	for b in data {
		parts << b.str()
	}
	return '[${parts.join(',')}]'
}

pub fn validate_external_url(raw string) !urllib.URL {
	if raw.trim_space().len == 0 {
		return error('URL cannot be empty.')
	}
	parsed := urllib.parse(raw) or { return error('Invalid URL.') }
	scheme := parsed.scheme.to_lower()
	if scheme != 'http' && scheme != 'https' {
		return error('Only http and https URLs are allowed.')
	}
	if parsed.host.len == 0 || parsed.hostname().len == 0 {
		return error('URL must include a host.')
	}
	return parsed
}

pub fn redact_url_for_error(raw string) string {
	parsed := urllib.parse(raw) or { return '<invalid-url>' }
	host := parsed.host
	path := if parsed.path.len > 0 { parsed.path } else { '/' }
	return '${parsed.scheme.to_lower()}://${host}${path}'
}

fn parse_http_method(raw string) !http.Method {
	m := if raw.trim_space().len == 0 { 'GET' } else { raw.trim_space().to_upper() }
	return match m {
		'GET' { http.Method.get }
		'POST' { http.Method.post }
		'PUT' { http.Method.put }
		'PATCH' { http.Method.patch }
		'DELETE' { http.Method.delete }
		'HEAD' { http.Method.head }
		'OPTIONS' { http.Method.options }
		else { error('Unsupported HTTP method: ${m}') }
	}
}

fn clamp_timeout_ms(raw ?u64, default_ms u64) u64 {
	val := raw or { default_ms }
	if val == 0 {
		return default_ms
	}
	if val > http_max_timeout_ms {
		return http_max_timeout_ms
	}
	return val
}

fn clamp_max_bytes(raw ?u64, default_val u64, hard_cap u64) u64 {
	val := raw or { default_val }
	if val == 0 {
		return default_val
	}
	if val > hard_cap {
		return hard_cap
	}
	return val
}

fn build_request_headers(headers map[string]string) !http.Header {
	mut h := http.new_header()
	for k, v in headers {
		if k.contains('\r') || k.contains('\n') || v.contains('\r') || v.contains('\n') {
			return error('Invalid characters in HTTP header.')
		}
		h.add_custom(k, v) or { return error('Invalid HTTP header name: ${k}') }
	}
	return h
}

fn response_headers_pairs(h http.Header) [][]string {
	mut pairs := [][]string{}
	for key in h.unique_keys() {
		vals := h.custom_values(key)
		for v in vals {
			pairs << [key.to_lower(), v]
		}
	}
	return pairs
}

pub fn format_http_error(prefix string, url string, err IError) string {
	safe_url := sanitize_utf8_lossy(redact_url_for_error(url))
	mut msg := sanitize_utf8_lossy(err.msg())
	if url.len > 0 && msg.contains(url) {
		msg = msg.replace(url, safe_url)
	}
	return '${prefix} (${safe_url}): ${msg}'
}

pub fn http_request(input HttpRequestInput) !HttpBridgeResponse {
	mut cur_url := input.url
	mut cur_method := parse_http_method(input.method)!
	mut cur_body := input.body or { '' }
	mut cur_headers := input.headers.clone()
	timeout_ms := clamp_timeout_ms(input.timeout, http_default_timeout_ms)
	max_bytes := clamp_max_bytes(input.max_bytes, http_default_max_bytes, http_default_download_max_bytes)
	dur := time.Duration(timeout_ms) * time.millisecond
	ssl_cfg := stream_ssl_connect_config()!

	for redirect_idx := 0; redirect_idx <= http_max_redirects; redirect_idx++ {
		parsed := validate_external_url(cur_url)!
		header := build_request_headers(cur_headers)!
		mut req := http.Request{
			method:               cur_method
			url:                  cur_url
			header:               header
			user_agent:           ''
			data:                 cur_body
			read_timeout:         dur
			write_timeout:        dur
			validate:             ssl_cfg.validate
			verify:               ssl_cfg.verify
			allow_redirect:       false
			stop_receiving_limit: i64(max_bytes) + 1
		}
		resp := req.do() or { return error(format_http_error('HTTP request failed', cur_url, err)) }
		if resp.status_code in [301, 302, 303, 307, 308] {
			if loc := resp.header.get(.location) {
				if redirect_idx == http_max_redirects {
					return error('Too many redirects.')
				}
				next_url := urllib.parse(cur_url) or { return error('Invalid redirect base URL.') }
				parsed_loc := urllib.parse(loc) or { return error('Invalid redirect target URL.') }
				resolved := next_url.resolve_reference(parsed_loc)!
				if !same_http_origin(parsed, resolved) {
					cur_headers = strip_sensitive_redirect_headers(cur_headers)
				}
				cur_url = resolved.str()
				if resp.status_code in [301, 302, 303] && cur_method != .head {
					cur_method = .get
					cur_body = ''
				}
				continue
			}
		}
		if u64(resp.body.len) > max_bytes {
			return error('HTTP response exceeds maximum allowed size (${max_bytes} bytes).')
		}
		return HttpBridgeResponse{
			status:      u16(resp.status_code)
			status_text: resp.status_msg
			headers:     response_headers_pairs(resp.header)
			body:        resp.body.bytes()
		}
	}
	return error('Too many redirects.')
}

// --- Download with DownloadRule ---

pub fn download_rule_accepts(status int, headers [][]string, content_types []string) bool {
	if status < 200 || status >= 300 {
		return false
	}
	if content_types.len == 0 {
		return true
	}
	ct := (find_header_value(headers, 'content-type') or { '' }).to_lower()
	for prefix in content_types {
		if ct.starts_with(prefix.to_lower()) {
			return true
		}
	}
	return false
}

struct DownloadContext {
mut:
	limit        u64
	total_read   u64
	save_to      string
	mem_buf      []u8
	preview_buf  []u8
	fd           int = -1
	failed       string
	cancel_state &ActiveStream = unsafe { nil }
}

fn (mut ctx DownloadContext) handle_chunk(chunk []u8, status_code int) ! {
	if chunk.len == 0 {
		return
	}
	if ctx.cancel_state != unsafe { nil } && ctx.cancel_state.is_cancelled() {
		ctx.failed = 'Download cancelled.'
		return error(ctx.failed)
	}
	if ctx.preview_buf.len < int(http_max_unsaved_download_bytes) {
		rem := int(http_max_unsaved_download_bytes) - ctx.preview_buf.len
		take := if chunk.len < rem { chunk.len } else { rem }
		if take > 0 {
			ctx.preview_buf << chunk[..take]
		}
	}
	if status_code >= 200 && status_code < 300 {
		if ctx.total_read + u64(chunk.len) > ctx.limit {
			ctx.failed = 'Download exceeds maximum allowed size (${ctx.limit} bytes).'
			return error(ctx.failed)
		}
	}
	ctx.total_read += u64(chunk.len)
	if ctx.save_to.len == 0 {
		ctx.mem_buf << chunk
		return
	}
	if status_code < 200 || status_code >= 300 {
		return
	}
	$if !windows {
		mut written := 0
		for written < chunk.len {
			ptr := unsafe { &u8(chunk.data) + written }
			n := C.write(ctx.fd, voidptr(ptr), uint(chunk.len - written))
			if n < 0 {
				err := posix_errno()
				if err == C.EINTR {
					continue
				}
				ctx.failed = posix_err_msg('Failed to write download', err)
				return error(ctx.failed)
			}
			written += int(n)
		}
	} $else {
		ctx.mem_buf << chunk
	}
}

fn cleanup_download_tmp(mut ctx DownloadContext, tmp_path string) {
	if ctx.fd >= 0 {
		$if !windows {
			C.close(ctx.fd)
			C.unlink(&char(tmp_path.str))
		}
		ctx.fd = -1
	}
}

fn send_http1_request(mut conn net.Connection, cur_method http.Method, parsed urllib.URL, headers map[string]string, cur_body string) ! {
	mut req_path := if parsed.path.len > 0 { parsed.path } else { '/' }
	if parsed.raw_query.len > 0 {
		req_path = '${req_path}?${parsed.raw_query}'
	}
	host_hdr := parsed.host
	mut sb := strings.new_builder(1024)
	sb.write_string('${cur_method.str()} ${req_path} HTTP/1.1\r\n')
	mut has_host := false
	mut has_accept_enc := false
	mut has_conn := false
	mut has_len := false
	for k, v in headers {
		if k.contains('\r') || k.contains('\n') || v.contains('\r') || v.contains('\n') {
			return error('Invalid characters in HTTP header.')
		}
		lk := k.to_lower()
		if lk == 'host' {
			has_host = true
		} else if lk == 'accept-encoding' {
			has_accept_enc = true
		} else if lk == 'connection' {
			has_conn = true
		} else if lk == 'content-length' {
			has_len = true
		}
		sb.write_string('${k}: ${v}\r\n')
	}
	if !has_host {
		sb.write_string('Host: ${host_hdr}\r\n')
	}
	if !has_accept_enc {
		sb.write_string('Accept-Encoding: identity\r\n')
	}
	if !has_conn {
		sb.write_string('Connection: close\r\n')
	}
	if !has_len && cur_body.len > 0 {
		sb.write_string('Content-Length: ${cur_body.len}\r\n')
	}
	sb.write_string('\r\n')
	if cur_body.len > 0 {
		sb.write_string(cur_body)
	}
	write_all_conn(mut conn, sb.str().bytes())!
}

fn download_fixed_body(mut conn net.Connection, mut handle ActiveStream, mut ctx DownloadContext, status_code int, initial []u8, total u64) ! {
	mut remaining := total
	if initial.len > 0 {
		take := if u64(initial.len) > remaining { int(remaining) } else { initial.len }
		if take > 0 {
			ctx.handle_chunk(initial[..take], status_code)!
			remaining -= u64(take)
		}
	}
	mut buf := []u8{len: 16384}
	for remaining > 0 {
		if handle.is_cancelled() {
			ctx.failed = 'Download cancelled.'
			return error(ctx.failed)
		}
		n := conn.read(mut buf) or { return error('Download read interrupted: ${err}') }
		if n <= 0 {
			return error('Unexpected EOF during download.')
		}
		take := if u64(n) > remaining { int(remaining) } else { n }
		ctx.handle_chunk(buf[..take], status_code)!
		remaining -= u64(take)
	}
}

fn download_eof_body(mut conn net.Connection, mut handle ActiveStream, mut ctx DownloadContext, status_code int, initial []u8) ! {
	if initial.len > 0 {
		ctx.handle_chunk(initial, status_code)!
	}
	mut buf := []u8{len: 16384}
	for {
		if handle.is_cancelled() {
			ctx.failed = 'Download cancelled.'
			return error(ctx.failed)
		}
		n := conn.read(mut buf) or {
			if handle.is_cancelled() {
				ctx.failed = 'Download cancelled.'
				return error(ctx.failed)
			}
			break
		}
		if n <= 0 {
			if handle.is_cancelled() {
				ctx.failed = 'Download cancelled.'
				return error(ctx.failed)
			}
			break
		}
		ctx.handle_chunk(buf[..n], status_code)!
	}
	if handle.is_cancelled() {
		ctx.failed = 'Download cancelled.'
		return error(ctx.failed)
	}
}

fn download_chunked_body(mut conn net.Connection, mut handle ActiveStream, mut ctx DownloadContext, status_code int, initial []u8) ! {
	mut buf := initial.clone()
	mut tmp := []u8{len: 16384}
	for {
		if handle.is_cancelled() {
			ctx.failed = 'Download cancelled.'
			return error(ctx.failed)
		}
		mut crlf_idx := -1
		for {
			s := buf.bytestr()
			if idx := s.index('\r\n') {
				if idx > 8192 {
					return error('Malformed chunk size line.')
				}
				crlf_idx = idx
				break
			}
			if buf.len > 8192 {
				return error('Malformed chunk size line.')
			}
			n := conn.read(mut tmp) or { return error('Interrupted reading chunk header: ${err}') }
			if n <= 0 {
				return error('Unexpected EOF in chunked download.')
			}
			buf << tmp[..n]
		}
		size_line := buf[..crlf_idx].bytestr().split(';')[0].trim_space()
		chunk_len := ('0x' + size_line).int()
		if chunk_len < 0 {
			return error('Invalid chunk size.')
		}
		buf = buf[crlf_idx + 2..].clone()
		if chunk_len == 0 {
			return
		}
		mut need := chunk_len
		for need > 0 {
			if buf.len > 0 {
				take := if buf.len > need { need } else { buf.len }
				ctx.handle_chunk(buf[..take], status_code)!
				buf = buf[take..].clone()
				need -= take
				continue
			}
			if handle.is_cancelled() {
				ctx.failed = 'Download cancelled.'
				return error(ctx.failed)
			}
			n := conn.read(mut tmp) or { return error('Interrupted reading chunk body: ${err}') }
			if n <= 0 {
				return error('Unexpected EOF inside chunk.')
			}
			buf << tmp[..n]
		}
		for buf.len < 2 {
			if handle.is_cancelled() {
				ctx.failed = 'Download cancelled.'
				return error(ctx.failed)
			}
			n := conn.read(mut tmp) or { return error('Interrupted after chunk body: ${err}') }
			if n <= 0 {
				return error('Unexpected EOF after chunk.')
			}
			buf << tmp[..n]
		}
		if buf[0] != `\r` || buf[1] != `\n` {
			return error('Malformed chunk terminator.')
		}
		buf = buf[2..].clone()
	}
}

fn execute_download_hop(cur_url string, cur_method http.Method, cur_headers map[string]string, cur_body string, mut handle ActiveStream, mut ctx DownloadContext, dur time.Duration) !(HttpResponseHead, urllib.URL, ?string) {
	if handle.is_cancelled() {
		ctx.failed = 'Download cancelled.'
		return error(ctx.failed)
	}
	parsed := validate_external_url(cur_url)!
	mut conn, sock := dial_stream_connection(parsed, dur)!
	handle.set_sock_handle(sock)
	defer {
		handle.clear_sock_handle()
		conn.close() or {}
	}
	send_http1_request(mut conn, cur_method, parsed, cur_headers, cur_body)!

	mut head_buf := []u8{cap: 4096}
	mut rbuf := []u8{len: 8192}
	mut body_start := -1
	for {
		if handle.is_cancelled() {
			ctx.failed = 'Download cancelled.'
			return error(ctx.failed)
		}
		n := conn.read(mut rbuf) or { return error('Failed reading response headers: ${err}') }
		if n <= 0 {
			return error('Connection closed before response headers completed.')
		}
		head_buf << rbuf[..n]
		if head_buf.len > http_max_header_bytes {
			return error('Response headers exceeded maximum size.')
		}
		s := head_buf.bytestr()
		if idx := s.index('\r\n\r\n') {
			body_start = idx + 4
			break
		}
	}

	head_str := head_buf[..body_start - 4].bytestr()
	head, is_chunked, content_length := parse_response_head_bytes(head_str)!

	if head.status in [u16(301), u16(302), u16(303), u16(307), u16(308)] {
		if loc := find_header_value(head.headers, 'location') {
			return head, parsed, loc
		}
	}

	leftover := head_buf[body_start..].clone()
	if cur_method == .head || head.status == 204 || head.status == 304 {
		return head, parsed, none
	}

	status_i := int(head.status)
	if is_chunked {
		download_chunked_body(mut conn, mut handle, mut ctx, status_i, leftover)!
	} else if content_length >= 0 {
		download_fixed_body(mut conn, mut handle, mut ctx, status_i, leftover, u64(content_length))!
	} else {
		download_eof_body(mut conn, mut handle, mut ctx, status_i, leftover)!
	}
	return head, parsed, none
}

fn execute_download(input HttpDownloadInput, mut handle ActiveStream, mut ctx DownloadContext, dur time.Duration) !(HttpResponseHead, bool) {
	mut cur_url := input.url
	mut cur_method := parse_http_method(input.method)!
	mut cur_body := input.body or { '' }
	mut cur_headers := input.headers.clone()

	for redirect_idx := 0; redirect_idx <= http_max_redirects; redirect_idx++ {
		head, parsed, loc_opt := execute_download_hop(cur_url, cur_method, cur_headers,
			cur_body, mut handle, mut ctx, dur)!
		if loc := loc_opt {
			if redirect_idx == http_max_redirects {
				return error('Too many redirects.')
			}
			next_url := urllib.parse(cur_url) or { return error('Invalid redirect base URL.') }
			parsed_loc := urllib.parse(loc) or { return error('Invalid redirect target URL.') }
			resolved := next_url.resolve_reference(parsed_loc)!
			if !same_http_origin(parsed, resolved) {
				cur_headers = strip_sensitive_redirect_headers(cur_headers)
			}
			cur_url = resolved.str()
			if head.status in [u16(301), u16(302), u16(303)] && cur_method != .head {
				cur_method = .get
				cur_body = ''
			}
			continue
		}
		return head, true
	}
	return error('Too many redirects.')
}

pub fn download_app_file(input HttpDownloadInput) !HttpDownloadResult {
	_ := validate_external_url(input.url)!
	_ := parse_http_method(input.method)!
	_ := build_request_headers(input.headers)!
	timeout_ms := clamp_timeout_ms(input.timeout, http_default_stream_timeout_ms)
	dur := time.Duration(timeout_ms) * time.millisecond

	mut limit := clamp_max_bytes(input.max_bytes, http_default_download_max_bytes, http_default_download_max_bytes)
	if !input.save && limit > http_max_unsaved_download_bytes {
		limit = http_max_unsaved_download_bytes
	}

	mut cancel_handle := &ActiveStream{}
	if input.request_id.len > 0 {
		mut reg := unsafe { g_http_streams }
		reg.mu.@lock()
		if input.request_id in reg.streams {
			mut old_mut := reg.streams[input.request_id] or { unsafe { nil } }
			if old_mut != unsafe { nil } {
				old_mut.cancel()
			}
		}
		reg.streams[input.request_id] = cancel_handle
		reg.mu.unlock()
	}
	defer {
		if input.request_id.len > 0 {
			mut reg := unsafe { g_http_streams }
			reg.mu.@lock()
			reg.streams.delete(input.request_id)
			reg.mu.unlock()
		}
	}

	mut target_path := ''
	mut tmp_path := ''
	mut ctx := &DownloadContext{
		limit:        limit
		cancel_state: cancel_handle
	}
	if input.save {
		root_str := input.root or { return error('Download root is required when save is true.') }
		rel := input.path or { return error('Download path is required when save is true.') }
		root := parse_file_root(root_str)!
		if root == .resource {
			return error('Cannot save downloads to resource root.')
		}
		_, _, full := resolve_checked_path(root, rel)!
		target_path = full
		parent := os.dir(target_path)
		make_private_folder(parent)!
		$if !windows {
			st := posix_lstat(target_path)!
			if st.exists && st.is_lnk {
				return error('Symlink targets are not allowed.')
			}
			tmp_path = os.join_path(parent, next_temp_suffix())
			ctx.save_to = tmp_path
			flags := C.O_WRONLY | C.O_CREAT | C.O_EXCL | C.O_NOFOLLOW
			fd := C.open(&char(tmp_path.str), flags, 0o600)
			if fd < 0 {
				return error(posix_err_msg('Failed to create temporary download file',
					posix_errno()))
			}
			ctx.fd = fd
		} $else {
			tmp_path = os.join_path(parent, next_temp_suffix())
			ctx.save_to = tmp_path
		}
	}

	head, _ := execute_download(input, mut cancel_handle, mut ctx, dur) or {
		cleanup_download_tmp(mut ctx, tmp_path)
		if cancel_handle.is_cancelled() {
			return error('Download cancelled.')
		}
		if ctx.failed.len > 0 {
			return error(ctx.failed)
		}
		return error(format_http_error('Download failed', input.url, err))
	}

	if !input.save {
		return HttpDownloadResult{
			status:      head.status
			status_text: head.status_text
			headers:     head.headers
			saved:       false
			body:        ctx.mem_buf
		}
	}

	if !download_rule_accepts(int(head.status), head.headers, input.content_types) {
		cleanup_download_tmp(mut ctx, tmp_path)
		return HttpDownloadResult{
			status:      head.status
			status_text: head.status_text
			headers:     head.headers
			saved:       false
			body:        ctx.preview_buf
		}
	}

	$if !windows {
		mut finalize_err := ''
		if C.fchmod(ctx.fd, u32(0o600)) != 0 {
			finalize_err = posix_err_msg('Failed to set download permissions', posix_errno())
		} else if C.fsync(ctx.fd) != 0 {
			finalize_err = posix_err_msg('Failed to flush download', posix_errno())
		}
		C.close(ctx.fd)
		ctx.fd = -1
		if finalize_err.len > 0 {
			C.unlink(&char(tmp_path.str))
			return error(finalize_err)
		}
		if C.rename(&char(tmp_path.str), &char(target_path.str)) != 0 {
			err := posix_errno()
			C.unlink(&char(tmp_path.str))
			return error(posix_err_msg('Failed to save download', err))
		}
	} $else {
		write_private_file(target_path, ctx.mem_buf)!
	}
	return HttpDownloadResult{
		status:      head.status
		status_text: head.status_text
		headers:     head.headers
		saved:       true
		body:        []u8{}
	}
}

// --- Incremental Streaming & Cancellation ---

pub struct HttpStreamInput {
pub:
	stream_id string
	url       string
	method    string = 'GET'
	headers   map[string]string
	body      ?string
	timeout   ?u64
}

pub type StreamEmitFn = fn (event_json string)

@[heap]
struct ActiveStream {
mut:
	mu          sync.Mutex
	cancelled   bool
	sock_handle int = -1
}

fn (mut s ActiveStream) is_cancelled() bool {
	s.mu.@lock()
	c := s.cancelled
	s.mu.unlock()
	return c
}

fn (mut s ActiveStream) set_sock_handle(sock int) {
	s.mu.@lock()
	already := s.cancelled
	if !already {
		s.sock_handle = sock
	}
	s.mu.unlock()
	if already && sock >= 0 {
		net.shutdown(sock, net.ShutdownConfig{})
	}
}

fn (mut s ActiveStream) clear_sock_handle() {
	s.mu.@lock()
	s.sock_handle = -1
	s.mu.unlock()
}

fn (mut s ActiveStream) cancel() {
	s.mu.@lock()
	s.cancelled = true
	h := s.sock_handle
	s.sock_handle = -1
	s.mu.unlock()
	if h >= 0 {
		net.shutdown(h, net.ShutdownConfig{})
	}
}

@[heap]
struct StreamRegistry {
mut:
	mu      &sync.Mutex = sync.new_mutex()
	streams map[string]&ActiveStream
}

const g_http_streams = &StreamRegistry{}

pub fn cancel_http_stream(stream_id string) bool {
	mut reg := unsafe { g_http_streams }
	reg.mu.@lock()
	mut handle := reg.streams[stream_id] or {
		reg.mu.unlock()
		return false
	}
	reg.mu.unlock()
	handle.cancel()
	return true
}

pub fn http_stream_event_headers(head HttpResponseHead) string {
	return '{"kind":"Headers","data":${head.to_json()}}'
}

pub fn http_stream_event_chunk(data []u8) string {
	mut parts := []string{cap: data.len}
	for b in data {
		parts << b.str()
	}
	return '{"kind":"Chunk","data":[${parts.join(',')}]}'
}

pub fn http_stream_event_done() string {
	return '{"kind":"Done"}'
}

pub fn sanitize_utf8_lossy(s string) string {
	if s.len == 0 {
		return ''
	}
	mut dec := TextDecoder{}
	return dec.push(s.bytes()) + dec.finish()
}

pub fn http_stream_event_error(msg string) string {
	return '{"kind":"Error","data":${json_quote(sanitize_utf8_lossy(msg))}}'
}

pub fn url_origin_key(parsed urllib.URL) string {
	scheme := parsed.scheme.to_lower()
	host := parsed.hostname().to_lower()
	mut port_str := parsed.port()
	if (scheme == 'https' && port_str == '443') || (scheme == 'http' && port_str == '80') {
		port_str = ''
	}
	formatted_host := if host.contains(':') && !host.starts_with('[') {
		'[${host}]'
	} else {
		host
	}
	if port_str.len > 0 {
		return '${scheme}://${formatted_host}:${port_str}'
	}
	return '${scheme}://${formatted_host}'
}

pub fn same_http_origin(a urllib.URL, b urllib.URL) bool {
	return url_origin_key(a) == url_origin_key(b)
}

pub fn strip_sensitive_redirect_headers(headers map[string]string) map[string]string {
	mut out := map[string]string{}
	for k, v in headers {
		lk := k.to_lower().trim_space()
		if lk in ['authorization', 'proxy-authorization', 'cookie', 'cookie2', 'x-api-key',
			'x-goog-api-key', 'host'] {
			continue
		}
		out[k] = v
	}
	return out
}

pub fn stream_ssl_connect_config() !ssl.SSLConnectConfig {
	env_file := os.getenv('SSL_CERT_FILE').trim_space()
	if env_file != '' {
		if !os.is_file(env_file) {
			return error('SSL_CERT_FILE does not exist: ${env_file}')
		}
		return ssl.SSLConnectConfig{
			verify:   env_file
			validate: true
		}
	}
	return ssl.SSLConnectConfig{
		verify:   ''
		validate: true
	}
}

fn dial_stream_connection(parsed urllib.URL, timeout time.Duration) !(net.Connection, int) {
	scheme := parsed.scheme.to_lower()
	host := parsed.hostname()
	port_str := parsed.port()
	port := if port_str.len > 0 {
		port_str.int()
	} else if scheme == 'https' {
		443
	} else {
		80
	}
	if scheme == 'https' {
		ssl_cfg := stream_ssl_connect_config()!
		mut sconn := ssl.new_ssl_conn(ssl_cfg)!
		sconn.set_read_timeout(timeout)
		sconn.set_write_timeout(timeout)
		sconn.dial(host, port)!
		return net.Connection(sconn), sconn.handle
	}
	mut tconn := net.dial_tcp('${host}:${port}')!
	tconn.set_read_timeout(timeout)
	tconn.set_write_timeout(timeout)
	return net.Connection(tconn), tconn.sock.handle
}

fn write_all_conn(mut conn net.Connection, data []u8) ! {
	mut sent := 0
	for sent < data.len {
		n := conn.write(data[sent..])!
		if n <= 0 {
			return error('Connection closed while writing request.')
		}
		sent += n
	}
}

fn parse_response_head_bytes(raw string) !(HttpResponseHead, bool, i64) {
	lines := raw.split('\r\n')
	if lines.len == 0 {
		return error('Empty HTTP response.')
	}
	status_line := lines[0]
	parts := status_line.split_nth(' ', 3)
	if parts.len < 2 || !parts[0].starts_with('HTTP/') {
		return error('Malformed HTTP status line.')
	}
	code := parts[1].int()
	if code < 100 || code > 599 {
		return error('Invalid HTTP status code.')
	}
	status_text := if parts.len >= 3 { parts[2].trim_space() } else { '' }
	mut headers := [][]string{}
	mut is_chunked := false
	mut content_length := i64(-1)
	for i := 1; i < lines.len; i++ {
		line := lines[i]
		if line.len == 0 {
			continue
		}
		colon := line.index(':') or { continue }
		k := line[..colon].trim_space().to_lower()
		v := line[colon + 1..].trim_space()
		headers << [k, v]
		if k == 'transfer-encoding' && v.to_lower().contains('chunked') {
			is_chunked = true
		} else if k == 'content-length' {
			content_length = v.i64()
		}
	}
	return HttpResponseHead{
		status:      u16(code)
		status_text: status_text
		headers:     headers
	}, is_chunked, content_length
}

fn find_header_value(headers [][]string, name string) ?string {
	target := name.to_lower()
	for kv in headers {
		if kv.len >= 2 && kv[0].to_lower() == target {
			return kv[1]
		}
	}
	return none
}

pub fn run_http_stream(input HttpStreamInput, emit StreamEmitFn) {
	if input.stream_id.len == 0 {
		emit(http_stream_event_error('Stream ID cannot be empty.'))
		return
	}
	mut reg := unsafe { g_http_streams }
	mut handle := &ActiveStream{}
	reg.mu.@lock()
	if input.stream_id in reg.streams {
		reg.mu.unlock()
		emit(http_stream_event_error('Stream ID is already active.'))
		return
	}
	reg.streams[input.stream_id] = handle
	reg.mu.unlock()

	release_handle := fn [mut reg, input, handle] () {
		reg.mu.@lock()
		if (reg.streams[input.stream_id] or { unsafe { nil } }) == handle {
			reg.streams.delete(input.stream_id)
		}
		reg.mu.unlock()
	}

	defer {
		release_handle()
	}

	execute_stream(input, mut handle, emit) or {
		release_handle()
		if handle.is_cancelled() {
			emit(http_stream_event_error('Stream cancelled.'))
		} else {
			emit(http_stream_event_error(format_http_error('HTTP stream failed', input.url,
				err)))
		}
		return
	}
	release_handle()
	emit(http_stream_event_done())
}

fn execute_stream_hop(cur_url string, cur_method http.Method, cur_headers map[string]string, cur_body string, mut handle ActiveStream, emit StreamEmitFn, dur time.Duration) !(HttpResponseHead, urllib.URL, ?string) {
	if handle.is_cancelled() {
		return error('Stream cancelled.')
	}
	parsed := validate_external_url(cur_url)!
	mut conn, sock := dial_stream_connection(parsed, dur)!
	handle.set_sock_handle(sock)
	defer {
		handle.clear_sock_handle()
		conn.close() or {}
	}

	// Build HTTP/1.1 request
	mut req_path := if parsed.path.len > 0 { parsed.path } else { '/' }
	if parsed.raw_query.len > 0 {
		req_path = '${req_path}?${parsed.raw_query}'
	}
	host_hdr := parsed.host
	mut sb := strings.new_builder(1024)
	sb.write_string('${cur_method.str()} ${req_path} HTTP/1.1\r\n')
	mut has_host := false
	mut has_accept_enc := false
	mut has_conn := false
	mut has_len := false
	for k, v in cur_headers {
		if k.contains('\r') || k.contains('\n') || v.contains('\r') || v.contains('\n') {
			return error('Invalid characters in HTTP header.')
		}
		lk := k.to_lower()
		if lk == 'host' {
			has_host = true
		} else if lk == 'accept-encoding' {
			has_accept_enc = true
		} else if lk == 'connection' {
			has_conn = true
		} else if lk == 'content-length' {
			has_len = true
		}
		sb.write_string('${k}: ${v}\r\n')
	}
	if !has_host {
		sb.write_string('Host: ${host_hdr}\r\n')
	}
	if !has_accept_enc {
		sb.write_string('Accept-Encoding: identity\r\n')
	}
	if !has_conn {
		sb.write_string('Connection: close\r\n')
	}
	if !has_len && cur_body.len > 0 {
		sb.write_string('Content-Length: ${cur_body.len}\r\n')
	}
	sb.write_string('\r\n')
	if cur_body.len > 0 {
		sb.write_string(cur_body)
	}
	write_all_conn(mut conn, sb.str().bytes())!

	// Read until \r\n\r\n
	mut head_buf := []u8{cap: 4096}
	mut rbuf := []u8{len: 8192}
	mut body_start := -1
	for {
		if handle.is_cancelled() {
			return error('Stream cancelled.')
		}
		n := conn.read(mut rbuf) or { return error('Failed reading response headers: ${err}') }
		if n <= 0 {
			return error('Connection closed before response headers completed.')
		}
		head_buf << rbuf[..n]
		if head_buf.len > http_max_header_bytes {
			return error('Response headers exceeded maximum size.')
		}
		s := head_buf.bytestr()
		if idx := s.index('\r\n\r\n') {
			body_start = idx + 4
			break
		}
	}

	head_str := head_buf[..body_start - 4].bytestr()
	head, is_chunked, content_length := parse_response_head_bytes(head_str)!

	// Handle redirects
	if head.status in [u16(301), u16(302), u16(303), u16(307), u16(308)] {
		if loc := find_header_value(head.headers, 'location') {
			return head, parsed, loc
		}
	}

	emit(http_stream_event_headers(head))
	mut leftover := head_buf[body_start..].clone()

	if cur_method == .head || head.status == 204 || head.status == 304 {
		return head, parsed, none
	}

	if is_chunked {
		stream_chunked_body(mut conn, mut handle, leftover, emit)!
	} else if content_length >= 0 {
		stream_fixed_body(mut conn, mut handle, leftover, u64(content_length), emit)!
	} else {
		stream_eof_body(mut conn, mut handle, leftover, emit)!
	}
	return head, parsed, none
}

fn execute_stream(input HttpStreamInput, mut handle ActiveStream, emit StreamEmitFn) ! {
	mut cur_url := input.url
	mut cur_method := parse_http_method(input.method)!
	mut cur_body := input.body or { '' }
	mut cur_headers := input.headers.clone()
	timeout_ms := clamp_timeout_ms(input.timeout, http_default_stream_timeout_ms)
	dur := time.Duration(timeout_ms) * time.millisecond

	for redirect_idx := 0; redirect_idx <= http_max_redirects; redirect_idx++ {
		head, parsed, loc_opt := execute_stream_hop(cur_url, cur_method, cur_headers,
			cur_body, mut handle, emit, dur)!
		if loc := loc_opt {
			if redirect_idx == http_max_redirects {
				return error('Too many redirects.')
			}
			next_url := urllib.parse(cur_url) or { return error('Invalid redirect base URL.') }
			parsed_loc := urllib.parse(loc) or { return error('Invalid redirect target URL.') }
			resolved := next_url.resolve_reference(parsed_loc)!
			if !same_http_origin(parsed, resolved) {
				cur_headers = strip_sensitive_redirect_headers(cur_headers)
			}
			cur_url = resolved.str()
			if head.status in [u16(301), u16(302), u16(303)] && cur_method != .head {
				cur_method = .get
				cur_body = ''
			}
			continue
		}
		return
	}
}

fn stream_fixed_body(mut conn net.Connection, mut handle ActiveStream, initial []u8, total u64, emit StreamEmitFn) ! {
	mut remaining := total
	if initial.len > 0 {
		take := if u64(initial.len) > remaining { int(remaining) } else { initial.len }
		if take > 0 {
			emit(http_stream_event_chunk(initial[..take]))
			remaining -= u64(take)
		}
	}
	mut buf := []u8{len: 16384}
	for remaining > 0 {
		if handle.is_cancelled() {
			return error('Stream cancelled.')
		}
		n := conn.read(mut buf) or { return error('Stream read interrupted: ${err}') }
		if n <= 0 {
			return error('Unexpected EOF during HTTP body.')
		}
		take := if u64(n) > remaining { int(remaining) } else { n }
		emit(http_stream_event_chunk(buf[..take]))
		remaining -= u64(take)
	}
}

fn stream_eof_body(mut conn net.Connection, mut handle ActiveStream, initial []u8, emit StreamEmitFn) ! {
	if initial.len > 0 {
		emit(http_stream_event_chunk(initial))
	}
	mut buf := []u8{len: 16384}
	for {
		if handle.is_cancelled() {
			return error('Stream cancelled.')
		}
		n := conn.read(mut buf) or {
			if handle.is_cancelled() {
				return error('Stream cancelled.')
			}
			break
		}
		if n <= 0 {
			if handle.is_cancelled() {
				return error('Stream cancelled.')
			}
			break
		}
		emit(http_stream_event_chunk(buf[..n]))
	}
	if handle.is_cancelled() {
		return error('Stream cancelled.')
	}
}

fn stream_chunked_body(mut conn net.Connection, mut handle ActiveStream, initial []u8, emit StreamEmitFn) ! {
	mut buf := initial.clone()
	mut tmp := []u8{len: 16384}
	for {
		if handle.is_cancelled() {
			return error('Stream cancelled.')
		}
		// Read chunk size line ending with \r\n
		mut crlf_idx := -1
		for {
			s := buf.bytestr()
			if idx := s.index('\r\n') {
				if idx > 8192 {
					return error('Malformed chunk size line.')
				}
				crlf_idx = idx
				break
			}
			if buf.len > 8192 {
				return error('Malformed chunk size line.')
			}
			n := conn.read(mut tmp) or { return error('Interrupted reading chunk header: ${err}') }
			if n <= 0 {
				return error('Unexpected EOF in chunked stream.')
			}
			buf << tmp[..n]
		}
		size_line := buf[..crlf_idx].bytestr().split(';')[0].trim_space()
		chunk_len := ('0x' + size_line).int()
		if chunk_len < 0 {
			return error('Invalid chunk size.')
		}
		buf = buf[crlf_idx + 2..].clone()
		if chunk_len == 0 {
			return
		}
		// Stream chunk_len bytes + trailing \r\n
		mut need := chunk_len
		for need > 0 {
			if buf.len > 0 {
				take := if buf.len > need { need } else { buf.len }
				emit(http_stream_event_chunk(buf[..take]))
				buf = buf[take..].clone()
				need -= take
				continue
			}
			if handle.is_cancelled() {
				return error('Stream cancelled.')
			}
			n := conn.read(mut tmp) or { return error('Interrupted reading chunk body: ${err}') }
			if n <= 0 {
				return error('Unexpected EOF inside chunk.')
			}
			buf << tmp[..n]
		}
		// Consume trailing \r\n
		for buf.len < 2 {
			if handle.is_cancelled() {
				return error('Stream cancelled.')
			}
			n := conn.read(mut tmp) or { return error('Interrupted after chunk body: ${err}') }
			if n <= 0 {
				return error('Unexpected EOF after chunk.')
			}
			buf << tmp[..n]
		}
		if buf[0] != `\r` || buf[1] != `\n` {
			return error('Malformed chunk terminator.')
		}
		buf = buf[2..].clone()
	}
}
