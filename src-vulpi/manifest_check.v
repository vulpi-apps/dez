module main

import crypto.sha256
import json2
import os

pub const git_lfs_pointer_prefix = 'version https://git-lfs.github.com/spec/v1\n'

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
	return data[..git_lfs_pointer_prefix.len].bytestr() == git_lfs_pointer_prefix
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
			if files_node := doc['files'] {
				match files_node {
					[]json2.Any {
						for item in files_node {
							out << entry_from_map('', item.as_map())!
						}
					}
					map[string]json2.Any {
						for k, v in files_node {
							out << entry_from_map(k, v.as_map())!
						}
					}
					else {
						return error('Unsupported manifest files field.')
					}
				}
			} else {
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
	return out
}

pub fn verify_manifest_dir(manifest_path string, base_dir string, skip_lfs_pointers bool) !ManifestCheckReport {
	raw := os.read_file(manifest_path) or { return error('Failed to read manifest: ${err}') }
	entries := parse_manifest_entries(raw)!
	mut report := ManifestCheckReport{}
	for entry in entries {
		parts := entry.rel_path.split('/')
		full := os.join_path(base_dir, ...parts)
		if os.is_link(full) {
			report.failures << '${entry.rel_path}: symlinks are not allowed'
			continue
		}
		if !os.is_file(full) {
			report.failures << '${entry.rel_path}: missing file'
			continue
		}
		data := os.read_bytes(full) or {
			report.failures << '${entry.rel_path}: unreadable (${err})'
			continue
		}
		if skip_lfs_pointers && is_git_lfs_pointer(data) {
			report.skipped_lfs++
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
	return report
}

pub fn verify_all_resource_manifests(res_dir string, skip_lfs_pointers bool) !ManifestCheckReport {
	mut total := ManifestCheckReport{}
	for sub in ['fonts', 'libs', 'binaries'] {
		dir := os.join_path(res_dir, sub)
		mpath := os.join_path(dir, 'manifest.json')
		if !os.is_file(mpath) {
			continue
		}
		rep := verify_manifest_dir(mpath, dir, skip_lfs_pointers)!
		total.checked += rep.checked
		total.skipped_lfs += rep.skipped_lfs
		total.failures << rep.failures
	}
	return total
}
