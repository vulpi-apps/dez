module main

import net.urllib
import os
import vulpi.plugins.opener

pub fn is_openable_folder_name(segment string) bool {
	if segment.len == 0 || segment == '.' || segment == '..' {
		return false
	}
	for ch in segment {
		is_ok := (ch >= `a` && ch <= `z`) || (ch >= `A` && ch <= `Z`)
			|| (ch >= `0` && ch <= `9`) || ch == `_` || ch == `-`
		if !is_ok {
			return false
		}
	}
	return true
}

pub fn is_plain_folder(path string) bool {
	st := posix_lstat(path) or { return false }
	if !st.exists || st.is_lnk || !st.is_dir {
		return false
	}
	$if macos {
		if macos_is_file_package(path) {
			return false
		}
	}
	return true
}

fn is_single_allowed_child_dir(base string, parent_segs []string, norm string) bool {
	mut parent := base
	for s in parent_segs {
		parent = os.join_path(parent, s)
	}
	prefix := parent.trim_right('/\\') + '/'
	norm_slash := norm.replace('\\', '/')
	prefix_slash := prefix.replace('\\', '/')
	if !norm_slash.starts_with(prefix_slash) {
		return false
	}
	seg := norm_slash[prefix_slash.len..]
	if seg.len == 0 || seg.contains('/') || !is_openable_folder_name(seg) {
		return false
	}
	mut all_parts := parent_segs.clone()
	all_parts << seg
	if has_link_below(base, all_parts) or { return false } {
		return false
	}
	return is_plain_folder(norm)
}

pub fn check_allowed_open_path(raw string) !string {
	cleaned := raw.trim_space()
	if cleaned.len == 0 || cleaned.contains('\0') {
		return error('Not allowed to open path ${raw}')
	}
	norm := cleaned.trim_right('/\\')
	if norm.len == 0 {
		return error('Not allowed to open path ${raw}')
	}
	app_dir := app_data_dir() or { return error('Not allowed to open path ${raw}') }
	app_norm := app_dir.trim_right('/\\')
	res_dir := resource_dir() or { '' }
	res_norm := res_dir.trim_right('/\\')

	mut allowed := norm == app_norm && is_plain_folder(norm)
	if !allowed {
		allowed = is_single_allowed_child_dir(app_norm, ['apps'], norm)
			|| is_single_allowed_child_dir(app_norm, ['work'], norm)
	}
	if !allowed && res_norm.len > 0 {
		allowed = is_single_allowed_child_dir(res_norm, ['builtin-apps'], norm)
	}
	if !allowed {
		return error('Not allowed to open path ${raw}')
	}
	return norm
}

pub fn dez_open_allowed_path(raw string, open_with string) ! {
	if open_with.trim_space().len > 0 {
		return error('Custom open_with executable is not allowed.')
	}
	target := check_allowed_open_path(raw)!
	$if windows {
		exe := os.find_abs_path_of_executable('explorer.exe') or { 'explorer.exe' }
		opener.spawn_detached_with_options(exe, [target], opener.LaunchOptions{})!
	} $else $if macos {
		code := opener.run_command_with_options('/usr/bin/open', [target], opener.LaunchOptions{
			restore_host_env: true
		})!
		if code != 0 {
			return error('Failed to open path ${target}: exit ${code}')
		}
	} $else {
		resolved := os.find_abs_path_of_executable('xdg-open') or { 'xdg-open' }
		opener.spawn_detached_with_options(resolved, [target], opener.LaunchOptions{
			restore_host_env: true
		})!
	}
}

pub fn check_allowed_external_url(raw string) !string {
	trimmed := raw.trim_space()
	if trimmed.len == 0 || trimmed.contains('\0') {
		return error('URL cannot be empty.')
	}
	parsed := urllib.parse(trimmed) or { return error('Invalid URL.') }
	scheme := parsed.scheme.to_lower()
	if scheme !in ['https', 'http', 'mailto'] {
		return error('Only https, http, and mailto URLs can be opened.')
	}
	if scheme in ['https', 'http'] {
		if parsed.hostname().len == 0 {
			return error('URL must include a host.')
		}
		if idx := trimmed.index('://') {
			rest := trimmed[idx + 3..]
			mut end := rest.len
			for i, ch in rest {
				if ch == `/` || ch == `?` || ch == `#` {
					end = i
					break
				}
			}
			if rest[..end].contains('@') {
				return error('URL credentials are not allowed.')
			}
		}
	}
	return trimmed
}

pub fn dez_open_url(raw string) ! {
	target := check_allowed_external_url(raw)!
	$if windows {
		exe := os.find_abs_path_of_executable('cmd.exe') or { 'cmd.exe' }
		opener.spawn_detached_with_options(exe, ['/c', 'start', '', target], opener.LaunchOptions{})!
	} $else $if macos {
		code := opener.run_command_with_options('/usr/bin/open', [target], opener.LaunchOptions{
			restore_host_env: true
		})!
		if code != 0 {
			return error('Failed to open URL: exit ${code}')
		}
	} $else {
		resolved := os.find_abs_path_of_executable('xdg-open') or { 'xdg-open' }
		opener.spawn_detached_with_options(resolved, [target], opener.LaunchOptions{
			restore_host_env: true
		})!
	}
}

pub fn check_revealable_path(raw string) !string {
	trimmed := raw.trim_space()
	if trimmed.len == 0 || trimmed.contains('\0') || !os.is_abs_path(trimmed) {
		return error('Reveal path must be an absolute path.')
	}
	for seg in trimmed.replace('\\', '/').split('/') {
		if seg == '..' {
			return error('Reveal path must not contain `..`.')
		}
	}
	if !os.exists(trimmed) {
		return error('Path to reveal does not exist.')
	}
	return trimmed
}

pub fn dez_reveal_path(raw string) ! {
	target := check_revealable_path(raw)!
	$if windows {
		exe := os.find_abs_path_of_executable('explorer.exe') or { 'explorer.exe' }
		win_target := target.replace('/', '\\')
		opener.spawn_detached_with_options(exe, ['/select,${win_target}'], opener.LaunchOptions{})!
	} $else $if macos {
		code := opener.run_command_with_options('/usr/bin/open', ['-R', target], opener.LaunchOptions{
			restore_host_env: true
		})!
		if code != 0 {
			return error('Failed to reveal path: exit ${code}')
		}
	} $else {
		opener.linux_reveal_in_dir(target, false)!
	}
}
