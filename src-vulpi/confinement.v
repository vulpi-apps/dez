module main

import os
import vulpi.plugins.confinement

pub const default_tool_memory_limit_bytes = u64(2) * 1024 * 1024 * 1024 // 2 GiB
pub const default_tool_data_limit_bytes = u64(2) * 1024 * 1024 * 1024 // 2 GiB
pub const default_tool_open_files = 1024
pub const default_tool_max_processes = 64

pub struct ToolConfinementConfig {
pub:
	program             string
	executable_path     string
	work_dir            string
	read_paths          []string
	write_paths         []string
	owned_write_paths   []string
	append_create_paths []string
	allow_network       bool
	timeout_ms          u64
	mandatory           bool = true
}

pub fn system_runtime_read_paths() []string {
	mut candidates := []string{}
	$if linux {
		candidates = ['/usr/lib', '/usr/lib64', '/lib', '/lib64', '/etc/ld.so.cache', '/etc/localtime',
			'/usr/share/zoneinfo', '/dev/null', '/dev/urandom']
	} $else $if macos {
		candidates = ['/usr/lib', '/System/Library', '/Library/Frameworks', '/private/var/db/timezone',
			'/dev/null', '/dev/urandom']
	}
	mut existing := []string{}
	for p in candidates {
		if os.exists(p) {
			existing << p
		}
	}
	return existing
}

pub fn build_confinement_policy(cfg ToolConfinementConfig) confinement.ConfinementPolicy {
	mut reads := system_runtime_read_paths()
	for p in cfg.read_paths {
		if p.len > 0 && p !in reads {
			reads << p
		}
	}
	if cfg.work_dir.len > 0 && cfg.work_dir !in reads {
		reads << cfg.work_dir
	}
	if cfg.executable_path.len > 0 {
		exe_dir := os.dir(cfg.executable_path)
		if exe_dir.len > 0 && exe_dir !in reads {
			reads << exe_dir
		}
	}

	mut writes := []string{}
	for p in cfg.write_paths {
		if p.len > 0 && p !in writes {
			writes << p
		}
	}

	mut owned := []string{}
	for p in cfg.owned_write_paths {
		if p.len > 0 && p !in owned {
			owned << p
		}
	}
	if owned.len == 0 && cfg.work_dir.len > 0 {
		owned << cfg.work_dir
	}

	cpu_secs := if cfg.timeout_ms > 0 {
		int((cfg.timeout_ms + 999) / 1000) + 10
	} else {
		130
	}

	return confinement.ConfinementPolicy{
		mandatory:             cfg.mandatory
		read_paths:            reads
		write_paths:           writes
		owned_write_paths:     owned
		append_create_paths:   cfg.append_create_paths
		exec_paths:            if cfg.executable_path.len > 0 {
			[cfg.executable_path]
		} else {
			[]string{}
		}
		allow_network:         cfg.allow_network
		deny_raw_sockets:      true
		deny_ptrace:           true
		isolate_process_group: true
		close_inherited_fds:   true
		deny_symlinks:         true
		strict_seccomp:        true
		max_memory_bytes:      0
		max_data_bytes:        default_tool_data_limit_bytes
		max_open_files:        default_tool_open_files
		max_processes:         0
		max_cpu_seconds:       cpu_secs
	}
}
