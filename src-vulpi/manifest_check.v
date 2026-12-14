module main

import crypto.sha256
import json2
import os

pub const git_lfs_pointer_prefix = 'version https://git-lfs.github.com/spec/v1'

pub struct ManifestEntry {
pub:
	rel_path   string
	sha256     string
	size       ?u64
	executable bool
}

pub struct ManifestCheckReport {
pub mut:
	checked     int
	skipped_lfs int
	failures    []string
}

pub fn is_git_lfs_pointer(data []u8) bool {
	if data.len < git_lfs_pointer_prefix.len || data.len > 1024 {
		return false
	}
	if data[..git_lfs_pointer_prefix.len].bytestr() != git_lfs_pointer_prefix {
		return false
	}
	if data.len == git_lfs_pointer_prefix.len {
		return true
	}
	next := data[git_lfs_pointer_prefix.len]
	return next == `\n` || next == `\r`
}

pub fn is_valid_sha256_hex(hex string) bool {
	if hex.len != 64 {
		return false
	}
	for ch in hex {
		is_hex := (ch >= `0` && ch <= `9`) || (ch >= `a` && ch <= `f`)
			|| (ch >= `A` && ch <= `F`)
		if !is_hex {
			return false
		}
	}
	return true
}

pub fn is_safe_manifest_rel_path(rel string) bool {
	if rel.len == 0 || rel.starts_with('/') || rel.contains('\\') || rel.contains('\0') {
		return false
	}
	for seg in rel.split('/') {
		if seg.len == 0 || seg == '.' || seg == '..' {
			return false
		}
	}
	return true
}

pub fn sha256_hex(data []u8) string {
	return sha256.sum(data).hex()
}

fn entry_from_map(rel_hint string, m map[string]json2.Any) !ManifestEntry {
	rel := if p := m['path'] {
		p.str()
	} else if f := m['file'] {
		f.str()
	} else {
		rel_hint
	}
	if !is_safe_manifest_rel_path(rel) {
		return error('Unsafe manifest path: ${rel}')
	}
	hash := (m['sha256'] or { json2.Any('') }).str().to_lower()
	if !is_valid_sha256_hex(hash) {
		return error('Invalid sha256 digest for ${rel}.')
	}
	mut size_opt := ?u64(none)
	if sz := m['size'] {
		size_opt = sz.u64()
	} else if bz := m['bytes'] {
		size_opt = bz.u64()
	}
	exec_flag := if ex := m['executable'] { ex.bool() } else { false }
	return ManifestEntry{
		rel_path:   rel
		sha256:     hash
		size:       size_opt
		executable: exec_flag
	}
}

fn parse_entries_node(node json2.Any, field_name string) ![]ManifestEntry {
	mut out := []ManifestEntry{}
	match node {
		[]json2.Any {
			for item in node {
				out << entry_from_map('', item.as_map())!
			}
		}
		map[string]json2.Any {
			for k, v in node {
				out << entry_from_map(k, v.as_map())!
			}
		}
		else {
			return error('Unsupported manifest ${field_name} field.')
		}
	}
	return out
}

pub fn parse_manifest_entries(raw_json string) ![]ManifestEntry {
	doc := json2.decode[json2.Any](raw_json) or { return error('Malformed manifest JSON.') }
	mut out := []ManifestEntry{}
	match doc {
		[]json2.Any {
			for item in doc {
				out << entry_from_map('', item.as_map())!
			}
		}
		map[string]json2.Any {
			mut matched_container := false
			if files_node := doc['files'] {
				matched_container = true
				out << parse_entries_node(files_node, 'files')!
			}
			if fonts_node := doc['fonts'] {
				matched_container = true
				out << parse_entries_node(fonts_node, 'fonts')!
			}
			if !matched_container {
				for k, v in doc {
					if k.starts_with('$') || k == 'version' || k == 'base_dir' {
						continue
					}
					m := v.as_map()
					if 'sha256' in m {
						out << entry_from_map(k, m)!
					}
				}
			}
		}
		else {
			return error('Unsupported manifest root type.')
		}
	}
	if out.len == 0 {
		return error('Manifest contains no verifiable entries.')
	}
	return out
}

pub fn verify_manifest_dir(manifest_path string, base_dir string, skip_lfs_pointers bool) !ManifestCheckReport {
	if !os.is_file(manifest_path) {
		return error('Manifest file is missing: ${manifest_path}')
	}
	raw := os.read_file(manifest_path) or { return error('Failed to read manifest: ${err}') }
	entries := parse_manifest_entries(raw)!
	mut report := ManifestCheckReport{}
	for entry in entries {
		parts := entry.rel_path.split('/')
		full := os.join_path(base_dir, ...parts)
		st := posix_lstat(full) or {
			report.failures << '${entry.rel_path}: stat failed (${err})'
			continue
		}
		if !st.exists {
			report.failures << '${entry.rel_path}: missing file'
			continue
		}
		if st.is_lnk {
			report.failures << '${entry.rel_path}: symlinks are not allowed'
			continue
		}
		if !st.is_reg {
			report.failures << '${entry.rel_path}: not a regular file'
			continue
		}
		data := os.read_bytes(full) or {
			report.failures << '${entry.rel_path}: unreadable (${err})'
			continue
		}
		if is_git_lfs_pointer(data) {
			if skip_lfs_pointers {
				report.skipped_lfs++
			} else {
				report.failures << '${entry.rel_path}: unresolved Git LFS pointer (run git lfs pull)'
			}
			continue
		}
		if expected_sz := entry.size {
			if u64(data.len) != expected_sz {
				report.failures << '${entry.rel_path}: size mismatch (expected ${expected_sz}, got ${data.len})'
				continue
			}
		}
		actual_hash := sha256_hex(data)
		if actual_hash != entry.sha256 {
			report.failures << '${entry.rel_path}: sha256 mismatch (expected ${entry.sha256}, got ${actual_hash})'
			continue
		}
		report.checked++
	}
	if report.failures.len == 0 && report.checked == 0 && (!skip_lfs_pointers || report.skipped_lfs == 0) {
		return error('Manifest verification checked zero entries: ${manifest_path}')
	}
	return report
}

pub fn verify_all_resource_manifests(res_dir string, skip_lfs_pointers bool) !ManifestCheckReport {
	mut total := ManifestCheckReport{}
	for sub in ['fonts', 'libs'] {
		dir := os.join_path(res_dir, sub)
		mpath := os.join_path(dir, 'manifest.json')
		if !os.is_file(mpath) {
			total.failures << '${sub}/manifest.json: missing required resource manifest'
			continue
		}
		rep := verify_manifest_dir(mpath, dir, skip_lfs_pointers)!
		total.checked += rep.checked
		total.skipped_lfs += rep.skipped_lfs
		total.failures << rep.failures
	}
	if total.failures.len == 0 && total.checked == 0 && (!skip_lfs_pointers || total.skipped_lfs == 0) {
		return error('Resource manifest verification checked zero entries in ${res_dir}')
	}
	return total
}
