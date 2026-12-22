module main

import os
import sync
import time

pub const app_name = 'dez'
pub const conversations_dir = 'conversations'
pub const program_owned_folders = ['apps', 'work']
pub const max_conversation_bytes = u64(64) * 1024 * 1024
pub const max_app_file_bytes = u64(512) * 1024 * 1024
pub const default_tree_max_entries = 1000

pub enum FileRoot {
	app
	cache
	resource
}

pub fn parse_file_root(raw string) !FileRoot {
	return match raw {
		'app' { FileRoot.app }
		'cache' { FileRoot.cache }
		'resource' { FileRoot.resource }
		else { error('Unsupported root.') }
	}
}

pub struct ConversationFile {
pub:
	id         string
	content    ?string
	updated_at u64
}

pub fn (c ConversationFile) to_json() string {
	content_json := if val := c.content {
		json_quote(val)
	} else {
		'null'
	}
	return '{"id":${json_quote(c.id)},"content":${content_json},"updatedAt":${c.updated_at}}'
}

pub struct AppFileEntry {
pub:
	name       string
	updated_at u64
	size       u64
}

pub fn (e AppFileEntry) to_json() string {
	return '{"name":${json_quote(e.name)},"updatedAt":${e.updated_at},"size":${e.size}}'
}

pub struct TreeEntry {
pub:
	path       string
	kind       string
	size       u64
	updated_at ?u64
}

pub fn (e TreeEntry) to_json() string {
	updated_json := if ts := e.updated_at { '${ts}' } else { 'null' }
	return '{"path":${json_quote(e.path)},"kind":${json_quote(e.kind)},"size":${e.size},"updatedAt":${updated_json}}'
}

pub struct FileTree {
pub:
	kind       string
	size       u64
	updated_at ?u64
	entries    []TreeEntry
	more       bool
}

pub fn (t FileTree) to_json() string {
	updated_json := if ts := t.updated_at { '${ts}' } else { 'null' }
	mut entry_parts := []string{cap: t.entries.len}
	for entry in t.entries {
		entry_parts << entry.to_json()
	}
	return '{"kind":${json_quote(t.kind)},"size":${t.size},"updatedAt":${updated_json},"entries":[${entry_parts.join(',')}],"more":${t.more}}'
}

@[heap]
struct ResourceDirState {
mut:
	mu   &sync.Mutex = sync.new_mutex()
	path string
}

@[heap]
struct TmpSeqState {
mut:
	mu  &sync.Mutex = sync.new_mutex()
	seq u64
}

const g_resource_dir = &ResourceDirState{}
const g_tmp_seq = &TmpSeqState{}

pub fn set_resource_dir(path string) {
	mut st := unsafe { g_resource_dir }
	st.mu.@lock()
	defer {
		st.mu.unlock()
	}
	st.path = path
}

pub fn resource_dir() !string {
	mut st := unsafe { g_resource_dir }
	st.mu.@lock()
	configured := st.path
	st.mu.unlock()
	if configured.len > 0 {
		return configured
	}
	env_dir := os.getenv('DEZ_RESOURCE_DIR')
	if env_dir.len > 0 {
		return env_dir
	}
	exe_dir := os.dir(os.executable())
	if os.is_dir(os.join_path(exe_dir, 'builtin-apps')) {
		return exe_dir
	}
	$if macos {
		mac_res := os.real_path(os.join_path(exe_dir, '..', 'Resources'))
		if os.is_dir(os.join_path(mac_res, 'builtin-apps')) {
			return mac_res
		}
	}
	$if linux {
		appimage_res := os.real_path(os.join_path(exe_dir, '..', 'share', app_name))
		if os.is_dir(os.join_path(appimage_res, 'builtin-apps')) {
			return appimage_res
		}
		lib_res := os.real_path(os.join_path(exe_dir, '..', 'lib', app_name, 'resources'))
		if os.is_dir(os.join_path(lib_res, 'builtin-apps')) {
			return lib_res
		}
	}
	dev_res := os.join_path(os.getwd(), 'src-vulpi')
	if os.is_dir(os.join_path(dev_res, 'builtin-apps')) {
		return dev_res
	}
	exe_parent_res := os.real_path(os.join_path(exe_dir, '..', '..', 'src-vulpi'))
	if os.is_dir(os.join_path(exe_parent_res, 'builtin-apps')) {
		return exe_parent_res
	}
	return error('Resource folder is unavailable.')
}

pub fn resolve_resource_path(relative string) !string {
	parts := split_relative_path(relative)!
	base := resource_dir()!
	mut full := base
	for p in parts {
		full = os.join_path(full, p)
	}
	if !os.exists(full) {
		return error('Resource file not found.')
	}
	return full
}

pub fn home_dir() !string {
	$if windows {
		up := os.getenv('USERPROFILE')
		if up.len > 0 {
			return up
		}
	} $else {
		h := os.getenv('HOME')
		if h.len > 0 {
			return h
		}
	}
	h := os.home_dir()
	if h.len == 0 {
		return error('Home folder is unavailable.')
	}
	return h
}

pub fn app_data_dir() !string {
	h := home_dir()!
	return os.join_path(h, '.config', app_name)
}

pub fn cache_dir() !string {
	$if linux {
		xdg := os.getenv('XDG_CACHE_HOME')
		if xdg.len > 0 {
			return os.join_path(xdg, app_name)
		}
		h := home_dir()!
		return os.join_path(h, '.cache', app_name)
	} $else $if macos {
		h := home_dir()!
		return os.join_path(h, 'Library', 'Caches', app_name)
	} $else $if windows {
		local_app := os.getenv('LOCALAPPDATA')
		if local_app.len > 0 {
			return os.join_path(local_app, app_name)
		}
		return os.join_path(os.cache_dir(), app_name)
	} $else {
		return os.join_path(os.cache_dir(), app_name)
	}
}

pub fn root_dir(root FileRoot) !string {
	return match root {
		.app { app_data_dir() }
		.cache { cache_dir() }
		.resource { resource_dir() }
	}
}

pub fn sanitize_id(id string) !string {
	if id.len == 0 {
		return error('Invalid identifier.')
	}
	for ch in id {
		is_ok := (ch >= `a` && ch <= `z`) || (ch >= `A` && ch <= `Z`)
			|| (ch >= `0` && ch <= `9`) || ch == `_` || ch == `-`
		if !is_ok {
			return error('Invalid identifier.')
		}
	}
	return id
}

pub fn is_app_file_segment(segment string) bool {
	if segment.len == 0 || segment == '.' || segment == '..' {
		return false
	}
	for ch in segment {
		is_ok := (ch >= `a` && ch <= `z`) || (ch >= `A` && ch <= `Z`)
			|| (ch >= `0` && ch <= `9`) || ch == `.` || ch == `_` || ch == `-`
		if !is_ok {
			return false
		}
	}
	return true
}

pub fn split_relative_path(relative string) ![]string {
	if relative.len == 0 || relative.contains('\\') || relative.contains('\0')
		|| relative.starts_with('/') || relative.ends_with('/') {
		return error('Invalid relative path.')
	}
	parts := relative.split('/')
	for part in parts {
		if !is_app_file_segment(part) {
			return error('Invalid path segment.')
		}
	}
	return parts
}

pub fn is_program_owned(root FileRoot, parts []string) bool {
	return match root {
		.cache { true }
		.app { parts.len > 0 && parts[0] in program_owned_folders }
		.resource { false }
	}
}

pub fn allows_folder_change(root FileRoot, parts []string) bool {
	return match root {
		.cache { parts.len > 0 }
		.app { is_program_owned(root, parts) && parts.len >= 2 }
		.resource { false }
	}
}

pub fn has_link_below(base string, parts []string) !bool {
	mut cur := base
	for part in parts {
		cur = os.join_path(cur, part)
		st := posix_lstat(cur)!
		if !st.exists {
			return false
		}
		if st.is_lnk {
			return true
		}
	}
	return false
}

pub fn has_link_below_path(base string, target string) !bool {
	norm_base := base.replace('\\', '/')
	norm_target := target.replace('\\', '/')
	trimmed := if norm_target.starts_with(norm_base) {
		norm_target[norm_base.len..]
	} else {
		norm_target
	}
	rel := trimmed.trim_left('/')
	if rel.len == 0 {
		return false
	}
	parts := rel.split('/').filter(it.len > 0)
	return has_link_below(base, parts)
}

pub fn make_private_folder(path string) ! {
	if path.len == 0 {
		return error('Invalid folder path.')
	}
	$if windows {
		os.mkdir_all(path)!
		return
	} $else {
		mut protected_prefix := ''
		if a_dir := app_data_dir() {
			if path == a_dir || path.starts_with('${a_dir}/') {
				protected_prefix = a_dir
			}
		}
		if protected_prefix.len == 0 {
			if c_dir := cache_dir() {
				if path == c_dir || path.starts_with('${c_dir}/') {
					protected_prefix = c_dir
				}
			}
		}
		is_abs := path.starts_with('/')
		raw_parts := path.split('/').filter(it.len > 0)
		mut cur := if is_abs { '/' } else { '' }
		for i, part in raw_parts {
			cur = if i == 0 && !is_abs {
				part
			} else if cur == '/' {
				'/${part}'
			} else {
				'${cur}/${part}'
			}
			check_link := protected_prefix.len == 0 || cur == protected_prefix
				|| cur.starts_with('${protected_prefix}/')
			st := posix_lstat(cur)!
			if st.exists {
				if check_link && st.is_lnk {
					return error('Symlinks are not allowed in private folders.')
				}
				if check_link && !st.is_dir {
					return error('Expected directory but found non-directory.')
				}
			} else {
				rc := C.mkdir(&char(cur.str), u32(0o700))
				if rc != 0 {
					err := posix_errno()
					if err != C.EEXIST {
						return error(posix_err_msg('Failed to create private folder', err))
					}
				}
				_ = C.chmod(&char(cur.str), u32(0o700))
			}
		}
		_ = C.chmod(&char(path.str), u32(0o700))
	}
}

const temp_file_tries = 100

fn next_temp_suffix() string {
	mut st := unsafe { g_tmp_seq }
	st.mu.@lock()
	st.seq++
	seq := st.seq
	st.mu.unlock()
	pid := $if !windows { C.getpid() } $else { os.getpid() }
	return '.${pid}.${seq}.tmp'
}

$if !windows {
	fn create_temp_file_posix(dir string, prefix string, ext string, mode u32) !(string, int) {
		flags := C.O_WRONLY | C.O_CREAT | C.O_EXCL | C.O_NOFOLLOW
		for _ in 0 .. temp_file_tries {
			mut st := unsafe { g_tmp_seq }
			st.mu.@lock()
			st.seq++
			seq := st.seq
			st.mu.unlock()
			pid := C.getpid()
			candidate := if prefix.len > 0 {
				'${prefix}.${pid}.${seq}${ext}'
			} else {
				os.join_path(dir, '.${pid}.${seq}${ext}')
			}
			fd := C.open(&char(candidate.str), flags, int(mode))
			if fd >= 0 {
				return candidate, fd
			}
			e := posix_errno()
			if e == C.EEXIST {
				continue
			}
			return error(posix_err_msg('Failed to create temporary file', e))
		}
		return error('Failed to create temporary file: all ${temp_file_tries} candidate names already exist')
	}
}

pub struct PrivateFileWriter {
pub:
	target_path string
	temp_path   string
}

pub fn write_private_file(target string, data []u8) ! {
	parent := os.dir(target)
	make_private_folder(parent)!
	st := posix_lstat(target)!
	if st.exists && st.is_lnk {
		return error('Symlink targets are not allowed.')
	}
	$if windows {
		tmp := os.join_path(parent, next_temp_suffix())
		os.write_file_array(tmp, data) or {
			os.rm(tmp) or {}
			return err
		}
		win32_replace_file(tmp, target) or {
			os.rm(tmp) or {}
			return err
		}
		return
	} $else {
		tmp, fd := create_temp_file_posix(parent, '', '.tmp', u32(0o600))!
		mut write_ok := true
		mut write_err := ''
		mut written := 0
		for written < data.len {
			ptr := unsafe { &u8(data.data) + written }
			n := C.write(fd, voidptr(ptr), uint(data.len - written))
			if n < 0 {
				err := posix_errno()
				if err == C.EINTR {
					continue
				}
				write_ok = false
				write_err = posix_err_msg('Failed to write file', err)
				break
			}
			written += int(n)
		}
		if write_ok && C.fchmod(fd, u32(0o600)) != 0 {
			write_ok = false
			write_err = posix_err_msg('Failed to set file permissions', posix_errno())
		}
		if write_ok && C.fsync(fd) != 0 {
			write_ok = false
			write_err = posix_err_msg('Failed to flush file', posix_errno())
		}
		C.close(fd)
		if !write_ok {
			C.unlink(&char(tmp.str))
			return error(write_err)
		}
		if C.rename(&char(tmp.str), &char(target.str)) != 0 {
			err := posix_errno()
			C.unlink(&char(tmp.str))
			return error(posix_err_msg('Failed to finalize file', err))
		}
	}
}

pub fn read_plain_file_bytes(path string, max_bytes u64, follow_link bool) ![]u8 {
	$if windows {
		st := if follow_link { posix_stat(path)! } else { posix_lstat(path)! }
		if !st.exists {
			return error('File not found.')
		}
		if !follow_link && st.is_lnk {
			return error('Symlinks are not allowed.')
		}
		if !st.is_reg {
			return error('Target is not a regular file.')
		}
		if st.size > max_bytes {
			return error('File exceeds maximum allowed size.')
		}
		return os.read_bytes(path)
	} $else {
		mut flags := C.O_RDONLY | C.O_NONBLOCK
		if !follow_link {
			flags |= C.O_NOFOLLOW
		}
		fd := C.open(&char(path.str), flags, 0)
		if fd < 0 {
			err := posix_errno()
			if err == C.ENOENT {
				return error('File not found.')
			}
			if err == C.ELOOP {
				return error('Symlinks are not allowed.')
			}
			return error(posix_err_msg('Failed to open file', err))
		}
		defer {
			C.close(fd)
		}
		mut st := C.stat{}
		if C.fstat(fd, &st) != 0 {
			return error(posix_err_msg('Failed to inspect file', posix_errno()))
		}
		if !C.S_ISREG(st.st_mode) {
			return error('Target is not a regular file.')
		}
		if st.st_size > 0 && u64(st.st_size) > max_bytes {
			return error('File exceeds maximum allowed size.')
		}
		cap_hint := if st.st_size > 0 && u64(st.st_size) <= 64 * 1024 * 1024 {
			int(st.st_size)
		} else {
			4096
		}
		mut out := []u8{cap: cap_hint}
		mut buf := []u8{len: 65536}
		for {
			n := C.read(fd, buf.data, uint(buf.len))
			if n < 0 {
				err := posix_errno()
				if err == C.EINTR {
					continue
				}
				return error(posix_err_msg('Failed to read file', err))
			}
			if n == 0 {
				break
			}
			if u64(out.len) + u64(n) > max_bytes {
				return error('File exceeds maximum allowed size.')
			}
			out << buf[..int(n)]
		}
		return out
	}
}

fn validate_utf8_bytes(data []u8) !string {
	s := data.bytestr()
	// Check UTF-8 structural validity cleanly
	mut i := 0
	for i < data.len {
		b := data[i]
		if b < 0x80 {
			i++
		} else if b >= 0xC2 && b <= 0xDF {
			if i + 1 >= data.len || (data[i + 1] & 0xC0) != 0x80 {
				return error('File is not valid UTF-8.')
			}
			i += 2
		} else if b >= 0xE0 && b <= 0xEF {
			if i + 2 >= data.len || (data[i + 1] & 0xC0) != 0x80 || (data[i + 2] & 0xC0) != 0x80 {
				return error('File is not valid UTF-8.')
			}
			if b == 0xE0 && data[i + 1] < 0xA0 {
				return error('File is not valid UTF-8.')
			}
			if b == 0xED && data[i + 1] >= 0xA0 {
				return error('File is not valid UTF-8.')
			}
			i += 3
		} else if b >= 0xF0 && b <= 0xF4 {
			if i + 3 >= data.len || (data[i + 1] & 0xC0) != 0x80 || (data[i + 2] & 0xC0) != 0x80
				|| (data[i + 3] & 0xC0) != 0x80 {
				return error('File is not valid UTF-8.')
			}
			if b == 0xF0 && data[i + 1] < 0x90 {
				return error('File is not valid UTF-8.')
			}
			if b == 0xF4 && data[i + 1] > 0x8F {
				return error('File is not valid UTF-8.')
			}
			i += 4
		} else {
			return error('File is not valid UTF-8.')
		}
	}
	return s
}

fn resolve_checked_path(root FileRoot, relative string) !(string, []string, string) {
	base := root_dir(root)!
	parts := split_relative_path(relative)!
	if is_program_owned(root, parts) && has_link_below(base, parts)! {
		return error('Symlinks are not allowed.')
	}
	mut full := base
	for p in parts {
		full = os.join_path(full, p)
	}
	return base, parts, full
}

pub fn dez_link_roots() []string {
	mut roots := []string{}
	if c := cache_dir() {
		roots << c
	}
	if a := app_data_dir() {
		for f in program_owned_folders {
			roots << os.join_path(a, f)
		}
	}
	return roots
}

pub fn path_is_within(root string, path string) bool {
	nr := root.trim_right('/')
	if nr.len == 0 {
		return false
	}
	return path == nr || path.starts_with('${nr}/')
}

pub fn through_link_roots(roots []string, path string) !bool {
	for r in roots {
		if path_is_within(r, path) {
			if has_link_below_path(r, path)! {
				return true
			}
		}
	}
	return false
}

pub fn path_is_below_link_roots(roots []string, path string) bool {
	for r in roots {
		if path_is_within(r, path) {
			return true
		}
	}
	return false
}

// --- Conversation CRUD ---

fn conversation_file_path(id string) !(string, string, string) {
	clean_id := sanitize_id(id)!
	app_dir := app_data_dir()!
	conv_dir := os.join_path(app_dir, conversations_dir)
	target := os.join_path(conv_dir, '${clean_id}.md')
	return app_dir, clean_id, target
}

pub fn save_conversation_file(id string, content string) ! {
	if u64(content.len) > max_conversation_bytes {
		return error('Conversation exceeds maximum allowed size.')
	}
	app_dir, clean_id, target := conversation_file_path(id)!
	if has_link_below(app_dir, [conversations_dir, '${clean_id}.md'])! {
		return error('Symlinks are not allowed.')
	}
	write_private_file(target, content.bytes())!
}

pub struct OptionalConversation {
pub:
	value ?ConversationFile
}

pub fn load_conversation_file(id string) !OptionalConversation {
	app_dir, clean_id, target := conversation_file_path(id)!
	if has_link_below(app_dir, [conversations_dir, '${clean_id}.md'])! {
		return error('Symlinks are not allowed.')
	}
	st := posix_lstat(target)!
	if !st.exists {
		return OptionalConversation{
			value: none
		}
	}
	data := read_plain_file_bytes(target, max_conversation_bytes, false)!
	text := validate_utf8_bytes(data)!
	return OptionalConversation{
		value: ConversationFile{
			id:         clean_id
			content:    text
			updated_at: st.mtime * 1000
		}
	}
}

pub fn list_conversation_files(include_content bool) ![]ConversationFile {
	app_dir := app_data_dir()!
	conv_dir := os.join_path(app_dir, conversations_dir)
	if has_link_below(app_dir, [conversations_dir])! {
		return error('Symlinks are not allowed.')
	}
	st_dir := posix_lstat(conv_dir)!
	if !st_dir.exists {
		return []ConversationFile{}
	}
	if !st_dir.is_dir {
		return error('Conversations path is not a directory.')
	}
	entries := os.ls(conv_dir)!
	mut out := []ConversationFile{}
	for name in entries {
		if !name.ends_with('.md') {
			continue
		}
		raw_id := name[..name.len - 3]
		clean_id := sanitize_id(raw_id) or { continue }
		full := os.join_path(conv_dir, name)
		st := posix_lstat(full) or { continue }
		if !st.exists || st.is_lnk || !st.is_reg {
			continue
		}
		mut content := ?string(none)
		if include_content {
			data := read_plain_file_bytes(full, max_conversation_bytes, false) or { continue }
			content = validate_utf8_bytes(data) or { continue }
		}
		out << ConversationFile{
			id:         clean_id
			content:    content
			updated_at: st.mtime * 1000
		}
	}
	out.sort(a.updated_at > b.updated_at)
	return out
}

pub fn delete_conversation_file(id string) ! {
	app_dir, clean_id, target := conversation_file_path(id)!
	if has_link_below(app_dir, [conversations_dir, '${clean_id}.md'])! {
		return error('Symlinks are not allowed.')
	}
	st := posix_lstat(target)!
	if !st.exists {
		return
	}
	if st.is_lnk || !st.is_reg {
		return error('Refusing to delete non-regular conversation file.')
	}
	os.rm(target)!
}

// --- App File CRUD ---

pub fn save_app_file_bytes(root FileRoot, relative string, data []u8) ! {
	if root == .resource {
		return error('Cannot write to resource root.')
	}
	if u64(data.len) > max_app_file_bytes {
		return error('File exceeds maximum allowed size.')
	}
	_, _, full := resolve_checked_path(root, relative)!
	write_private_file(full, data)!
}

pub fn save_app_file_text(root FileRoot, relative string, content string) ! {
	save_app_file_bytes(root, relative, content.bytes())!
}

pub fn load_app_file_bytes_checked(root FileRoot, relative string, max_bytes u64) ![]u8 {
	_, parts, full := resolve_checked_path(root, relative)!
	follow := !is_program_owned(root, parts)
	return read_plain_file_bytes(full, max_bytes, follow)
}

pub fn load_app_file_text(root FileRoot, relative string) !string {
	_, parts, full := resolve_checked_path(root, relative)!
	st := posix_lstat(full)!
	if !st.exists {
		return ''
	}
	follow := !is_program_owned(root, parts)
	data := read_plain_file_bytes(full, max_app_file_bytes, follow) or {
		if err.msg().contains('not found') {
			return ''
		}
		return err
	}
	return validate_utf8_bytes(data)
}

fn unlock_folders_recursive(root_path string) {
	$if !windows {
		mut stack := [root_path]
		for stack.len > 0 {
			dir := stack.pop()
			st := posix_lstat(dir) or { continue }
			if !st.exists || st.is_lnk || !st.is_dir {
				continue
			}
			_ = C.chmod(&char(dir.str), u32(0o700))
			items := os.ls(dir) or { continue }
			for item in items {
				full := os.join_path(dir, item)
				cst := posix_lstat(full) or { continue }
				if cst.exists && !cst.is_lnk && cst.is_dir {
					stack << full
				}
			}
		}
	}
}

fn remove_tree_no_links(path string) ! {
	st := posix_lstat(path)!
	if !st.exists {
		return
	}
	if st.is_lnk {
		os.rm(path)!
		return
	}
	if st.is_dir {
		unlock_folders_recursive(path)
		items := os.ls(path)!
		for item in items {
			remove_tree_no_links(os.join_path(path, item))!
		}
		os.rmdir(path)!
	} else {
		os.rm(path)!
	}
}

pub fn delete_app_file(root FileRoot, relative string, folder bool) ! {
	if root == .resource {
		return error('Cannot modify resource root.')
	}
	_, parts, full := resolve_checked_path(root, relative)!
	st := posix_lstat(full)!
	if !st.exists {
		return
	}
	if !folder {
		if st.is_dir {
			return error('Cannot delete folder without folder=true.')
		}
		os.rm(full)!
		return
	}
	if !allows_folder_change(root, parts) {
		return error('Cannot delete outside program-owned folders.')
	}
	remove_tree_no_links(full)!
}

pub fn create_folder(root FileRoot, relative string) ! {
	if root == .resource {
		return error('Cannot modify resource root.')
	}
	_, parts, full := resolve_checked_path(root, relative)!
	if !allows_folder_change(root, parts) {
		return error('Cannot create folder outside program-owned folders.')
	}
	make_private_folder(full)!
}

pub fn move_app_file(from_root FileRoot, from_rel string, to_root FileRoot, to_rel string) ! {
	if from_root == .resource || to_root == .resource {
		return error('Cannot move files to or from resource root.')
	}
	_, from_parts, from_full := resolve_checked_path(from_root, from_rel)!
	_, to_parts, to_full := resolve_checked_path(to_root, to_rel)!
	if from_root == to_root && from_rel == to_rel {
		return
	}
	src_st := posix_lstat(from_full)!
	if !src_st.exists {
		return error('Source path does not exist.')
	}

	if src_st.is_dir {
		if !allows_folder_change(from_root, from_parts)
			|| !allows_folder_change(to_root, to_parts) {
			return error('Cannot move folder outside program-owned folders.')
		}
		norm_from := from_full.replace('\\', '/')
		norm_to := to_full.replace('\\', '/')
		if norm_to == norm_from || norm_to.starts_with('${norm_from}/') {
			return error('Cannot move a folder into itself.')
		}
		dst_st := posix_lstat(to_full)!
		if dst_st.exists {
			return error('Destination folder already exists.')
		}
		$if !windows {
			if C.chmod(&char(from_full.str), u32(0o700)) != 0 {
				return error(posix_err_msg('Failed to set folder permissions', posix_errno()))
			}
		}
		make_private_folder(os.dir(to_full))!
		$if windows {
			os.mv(from_full, to_full)!
		} $else {
			if C.rename(&char(from_full.str), &char(to_full.str)) != 0 {
				return error(posix_err_msg('Failed to move folder', posix_errno()))
			}
		}
		return
	}

	if src_st.is_lnk || !src_st.is_reg {
		return error('Source is not a plain file.')
	}
	$if !windows {
		if C.chmod(&char(from_full.str), u32(0o600)) != 0 {
			return error(posix_err_msg('Failed to set file permissions', posix_errno()))
		}
	}
	dst_st := posix_lstat(to_full)!
	if dst_st.exists && (dst_st.is_lnk || dst_st.is_dir) {
		return error('Destination cannot be replaced.')
	}
	make_private_folder(os.dir(to_full))!
	$if windows {
		win32_replace_file(from_full, to_full)!
	} $else {
		if C.rename(&char(from_full.str), &char(to_full.str)) != 0 {
			err := posix_errno()
			if err == C.EXDEV {
				data := read_plain_file_bytes(from_full, max_app_file_bytes, false)!
				write_private_file(to_full, data)!
				os.rm(from_full) or {
					os.rm(to_full) or {}
					return err
				}
			} else {
				return error(posix_err_msg('Failed to move file', err))
			}
		}
	}
}

pub fn list_app_files(root FileRoot, folder string, folders bool) ![]AppFileEntry {
	base := root_dir(root)!
	mut target := base
	if folder.len > 0 {
		parts := split_relative_path(folder)!
		if is_program_owned(root, parts) && has_link_below(base, parts)! {
			return error('Symlinks are not allowed.')
		}
		for p in parts {
			target = os.join_path(target, p)
		}
	}
	st_dir := if root == .resource { posix_stat(target)! } else { posix_lstat(target)! }
	if !st_dir.exists {
		return []AppFileEntry{}
	}
	if !st_dir.is_dir {
		return error('Target path is not a folder.')
	}
	items := os.ls(target)!
	mut out := []AppFileEntry{}
	for name in items {
		if !is_app_file_segment(name) {
			continue
		}
		full := os.join_path(target, name)
		st := if root == .resource {
			posix_stat(full) or { continue }
		} else {
			posix_lstat(full) or { continue }
		}
		if !st.exists || st.is_lnk {
			continue
		}
		is_wanted := if folders { st.is_dir } else { st.is_reg }
		if !is_wanted {
			continue
		}
		out << AppFileEntry{
			name:       name
			updated_at: st.mtime * 1000
			size:       if folders { u64(0) } else { st.size }
		}
	}
	out.sort(a.name < b.name)
	return out
}

struct WalkFolder {
	dir    string
	prefix string
}

pub fn list_file_tree(root FileRoot, relative string, max_entries int) !FileTree {
	base := root_dir(root)!
	mut target := base
	if relative.len > 0 {
		parts := split_relative_path(relative)!
		if is_program_owned(root, parts) && has_link_below(base, parts)! {
			return error('The app file path ${relative} goes through a link.')
		}
		for p in parts {
			target = os.join_path(target, p)
		}
	}
	st := posix_lstat(target)!
	if !st.exists {
		return FileTree{
			kind:       'missing'
			size:       0
			updated_at: none
			entries:    []TreeEntry{}
			more:       false
		}
	}
	if st.is_lnk {
		return FileTree{
			kind:       'other'
			size:       0
			updated_at: st.mtime * 1000
			entries:    []TreeEntry{}
			more:       false
		}
	}
	if st.is_reg {
		return FileTree{
			kind:       'file'
			size:       st.size
			updated_at: st.mtime * 1000
			entries:    []TreeEntry{}
			more:       false
		}
	}
	if !st.is_dir {
		return FileTree{
			kind:       'other'
			size:       0
			updated_at: st.mtime * 1000
			entries:    []TreeEntry{}
			more:       false
		}
	}

	limit := if max_entries < 0 { 0 } else { max_entries }
	mut entries := []TreeEntry{}
	mut stack := [WalkFolder{
		dir:    target
		prefix: ''
	}]
	for stack.len > 0 {
		cur := stack.pop()
		mut items := os.ls(cur.dir) or {
			if cur.prefix.len == 0 {
				return err
			}
			continue
		}
		items.sort()
		for item in items {
			full := os.join_path(cur.dir, item)
			cst := posix_lstat(full) or { continue }
			if !cst.exists {
				continue
			}
			if entries.len >= limit {
				return FileTree{
					kind:       'folder'
					size:       0
					updated_at: st.mtime * 1000
					entries:    entries
					more:       true
				}
			}
			rel_path := '${cur.prefix}${item}'
			kind := if cst.is_lnk {
				'other'
			} else if cst.is_reg {
				'file'
			} else if cst.is_dir {
				'folder'
			} else {
				'other'
			}
			if kind == 'folder' {
				stack << WalkFolder{
					dir:    full
					prefix: '${rel_path}/'
				}
			}
			entries << TreeEntry{
				path:       rel_path
				kind:       kind
				size:       if kind == 'file' { cst.size } else { u64(0) }
				updated_at: cst.mtime * 1000
			}
		}
	}
	return FileTree{
		kind:       'folder'
		size:       0
		updated_at: st.mtime * 1000
		entries:    entries
		more:       false
	}
}

fn write_exported_user_file(dest_path string, data []u8) ! {
	parent := os.dir(dest_path)
	if !os.is_dir(parent) {
		os.mkdir_all(parent)!
	}
	$if windows {
		part := '${dest_path}${next_temp_suffix()}.part'
		os.write_file_array(part, data) or {
			os.rm(part) or {}
			return err
		}
		win32_replace_file(part, dest_path) or {
			os.rm(part) or {}
			return err
		}
	} $else {
		part, fd := create_temp_file_posix('', dest_path, '.part', u32(0o666))!
		mut ok := true
		mut err_msg := ''
		mut written := 0
		for written < data.len {
			ptr := unsafe { &u8(data.data) + written }
			n := C.write(fd, voidptr(ptr), uint(data.len - written))
			if n < 0 {
				e := posix_errno()
				if e == C.EINTR {
					continue
				}
				ok = false
				err_msg = posix_err_msg('Failed to write export file', e)
				break
			}
			written += int(n)
		}
		if ok && C.fsync(fd) != 0 {
			ok = false
			err_msg = posix_err_msg('Failed to flush export file', posix_errno())
		}
		C.close(fd)
		if !ok {
			C.unlink(&char(part.str))
			return error(err_msg)
		}
		if C.rename(&char(part.str), &char(dest_path.str)) != 0 {
			e := posix_errno()
			C.unlink(&char(part.str))
			return error(posix_err_msg('Failed to finalize export file', e))
		}
	}
}

pub fn export_text_file(content string, dest_path string) ! {
	if dest_path.len == 0 || !os.is_abs_path(dest_path) || dest_path.contains('\0') {
		return error('Export destination must be an absolute path.')
	}
	write_exported_user_file(dest_path, content.bytes())!
}

pub fn export_file(source string, dest_path string) ! {
	if source.len == 0 || !os.is_abs_path(source) || source.contains('\0') {
		return error('Export source must be an absolute path.')
	}
	for seg in source.replace('\\', '/').split('/') {
		if seg == '..' {
			return error('Export source must not contain `..`.')
		}
	}
	if dest_path.len == 0 || !os.is_abs_path(dest_path) || dest_path.contains('\0') {
		return error('Export destination must be an absolute path.')
	}
	roots := dez_link_roots()
	if through_link_roots(roots, source)! {
		return error('The file to export goes through a link in a folder that programs own.')
	}
	below_root := path_is_below_link_roots(roots, source)
	data := read_plain_file_bytes(source, max_app_file_bytes, !below_root)!
	write_exported_user_file(dest_path, data)!
}

pub fn export_app_file(root FileRoot, relative string, dest_path string) ! {
	_, _, full := resolve_checked_path(root, relative)!
	export_file(full, dest_path)!
}

pub fn get_app_dir(root FileRoot) !string {
	dir := root_dir(root)!
	if root != .resource {
		make_private_folder(dir)!
	}
	return dir
}

pub fn temp_folders() ![]string {
	mut candidates := [os.temp_dir(), '/tmp', '/var/tmp']
	$if linux {
		xdg_rt := os.getenv('XDG_RUNTIME_DIR')
		if xdg_rt.len > 0 {
			candidates << xdg_rt
		}
	} $else $if macos {
		candidates << '/private/var/folders'
	}
	mut dirs := []string{}
	for cand in candidates {
		if cand.len == 0 || !os.is_dir(cand) {
			continue
		}
		canon := os.real_path(cand)
		if canon.len > 0 && os.is_dir(canon) && canon !in dirs {
			dirs << canon
		}
	}
	return dirs
}

pub fn canonical_path(path string) !string {
	if path.len == 0 {
		return error('Path cannot be empty.')
	}
	resolved := os.real_path(path)
	if !os.exists(resolved) {
		return error('Path does not exist.')
	}
	return resolved
}

pub fn json_quote(s string) string {
	mut b := []u8{cap: s.len + 2}
	b << `"`
	for ch in s {
		match ch {
			`"` {
				b << `\\`
				b << `"`
			}
			`\\` {
				b << `\\`
				b << `\\`
			}
			`\b` {
				b << `\\`
				b << `b`
			}
			`\f` {
				b << `\\`
				b << `f`
			}
			`\n` {
				b << `\\`
				b << `n`
			}
			`\r` {
				b << `\\`
				b << `r`
			}
			`\t` {
				b << `\\`
				b << `t`
			}
			else {
				if ch < 0x20 {
					hex := '${ch:02x}'
					b << `\\`
					b << `u`
					b << `0`
					b << `0`
					b << hex[0]
					b << hex[1]
				} else {
					b << ch
				}
			}
		}
	}
	b << `"`
	return b.bytestr()
}

pub fn now_unix_secs() u64 {
	t := time.now()
	return u64(t.unix())
}
