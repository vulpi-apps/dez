module main

import os
import sync
import time
import vulpi.plugins.confinement
import vulpi.plugins.sidecar

fn setup_test_tools_env(tag string) string {
	tmp := os.join_path(os.temp_dir(), 'dez_tools_test_${tag}_${os.getpid()}')
	os.rmdir_all(tmp) or {}
	home := os.join_path(tmp, 'home')
	cache := os.join_path(tmp, 'cache')
	res := os.join_path(tmp, 'res')
	os.mkdir_all(home) or {}
	os.mkdir_all(cache) or {}
	os.mkdir_all(os.join_path(res, 'binaries')) or {}
	os.mkdir_all(os.join_path(res, 'builtin-apps', 'dez-cuts')) or {}
	os.mkdir_all(os.join_path(res, 'libs')) or {}
	os.write_file(os.join_path(res, 'libs', 'import_map.json'), '{"imports":{}}') or {}
	os.write_file(os.join_path(res, 'builtin-apps', 'dez-cuts', 'main.ts'), 'console.log("ok")') or {}
	os.setenv('HOME', home, true)
	os.setenv('USERPROFILE', home, true)
	os.setenv('XDG_CACHE_HOME', cache, true)
	os.setenv('LOCALAPPDATA', cache, true)
	set_resource_dir(res)
	return tmp
}

fn cleanup_test_tools_env(tmp string) {
	set_resource_dir('')
	os.rmdir_all(tmp) or {}
}

fn create_fake_tool(res_dir string, name string, script string) !string {
	ext := $if windows { '.exe' } $else { '' }
	p := os.join_path(res_dir, 'binaries', '${name}${ext}')
	$if macos {
		// macOS Seatbelt allows executing the target binary itself, not a #!/bin/sh interpreter
		// that resolves to /bin/bash, so compile a tiny native Mach-O binary for test execution.
		c_src := if script.contains('sleep 30') {
			'#include <unistd.h>\nint main(void) { sleep(30); return 0; }\n'
		} else if script.contains('out-line') {
			'#include <stdio.h>\nint main(void) { printf("out-line\\n"); fprintf(stderr, "err-line\\n"); return 0; }\n'
		} else {
			'int main(void) { return 0; }\n'
		}
		c_path := '${p}.c'
		os.write_file(c_path, c_src)!
		defer { os.rm(c_path) or {} }
		res := os.execute('cc -O0 "${c_path}" -o "${p}"')
		if res.exit_code != 0 {
			return error('failed to compile macOS test tool: ${res.output}')
		}
		os.chmod(p, 0o755)!
		return p
	}
	os.write_file(p, script)!
	os.chmod(p, 0o755)!
	return p
}

fn test_text_decoder_split_utf8() {
	mut dec := TextDecoder{}
	// 4-byte emoji U+1F680 🚀 = F0 9F 9A 80 split across 3 pushes
	assert dec.push([u8(0x61), 0xF0, 0x9F]) == 'a'
	assert dec.push([u8(0x9A)]) == ''
	assert dec.push([u8(0x80), 0x62]) == '🚀b'
	assert dec.finish() == ''

	// Incomplete trailing sequence emits U+FFFD on finish
	assert dec.push([u8(0xE2), 0x82]) == ''
	assert dec.finish() == '\uFFFD'
}

fn test_output_budget() {
	mut b := new_output_budget(10)
	assert b.consume(6)
	assert b.consume(4)
	assert !b.consume(1)
	assert b.exceeded
}

fn test_program_rules_and_confinement_policy() {
	tmp := setup_test_tools_env('rules')
	defer { cleanup_test_tools_env(tmp) }
	res := os.join_path(tmp, 'res')

	_ = create_fake_tool(res, 'dez-ffmpeg', '#!/bin/sh\nexit 0\n')!
	_ = create_fake_tool(res, 'dez-deno', '#!/bin/sh\nexit 0\n')!

	// Reject dangerous ffmpeg URL/script flags while permitting pipe:
	mut bad_ff := false
	check_ffmpeg_args(['-i', 'https://evil.com/x.mp4']) or { bad_ff = true }
	assert bad_ff
	check_ffmpeg_args(['-i', 'pipe:0', '-f', 'wav', 'pipe:1'])!

	mut bad_tool_msg := ''
	prepare_tool_run(ToolRun{
		run_id:  'bad-tool-1'
		program: 'sh'
		args:    ['-c', 'echo hi']
	}, false) or { bad_tool_msg = err.msg() }
	assert bad_tool_msg == 'Not a bundled tool: sh'

	mut bad_deno := false
	check_deno_user_args(['--allow-net', 'main.ts']) or { bad_deno = true }
	assert bad_deno

	prep := prepare_tool_run(ToolRun{
		run_id:              'run-deno-1'
		program:             'dez-deno'
		args:                ['main.ts']
		built_in_app:        'dez-cuts'
		conversation_folder: 'conv_abc'
		timeout_ms:          5000
	}, false)!

	assert prep.args.contains('--no-prompt')
	assert prep.args.contains('--no-remote')
	assert prep.args.contains('--no-npm')
	assert prep.args.contains('--no-config')
	assert prep.args.contains('--no-lock')
	assert prep.args.contains('--v8-flags=--max-old-space-size=${default_deno_memory_mb}')
	assert prep.policy.max_data_bytes == u64(2) * 1024 * 1024 * 1024
	assert prep.policy.max_memory_bytes == 0
	assert prep.policy.max_processes == 0
	assert prep.policy.deny_symlinks
	assert prep.policy.strict_seccomp
	assert prep.policy.isolate_process_group
	assert !prep.policy.allow_network
	assert prep.policy.write_paths.len == 0
	assert prep.policy.owned_write_paths == [prep.work_dir,
		os.join_path(app_data_dir()!, 'work', 'conv_abc')]
	assert prep.policy.append_create_paths.len == 1
	assert prep.policy.append_create_paths[0] == os.join_path(app_data_dir()!, 'work', 'conv_abc')
	allow_write_arg := prep.args.filter(it.starts_with('--allow-write='))
	assert allow_write_arg.len == 1
	assert allow_write_arg[0].contains(os.join_path(app_data_dir()!, 'work', 'conv_abc'))

	// Staged { name, source } input supports external user symlinks, rejects link_roots symlinks
	$if !windows {
		_ = create_fake_tool(res, 'dez-ffprobe', '#!/bin/sh\nexit 0\n')!
		ext_real := os.join_path(tmp, 'ext_real.txt')
		ext_link := os.join_path(tmp, 'ext_link.txt')
		os.write_file(ext_real, 'staged-from-link')!
		os.symlink(ext_real, ext_link)!
		prep_in := prepare_tool_run(ToolRun{
			run_id:  'run-ff-in'
			program: 'dez-ffmpeg'
			args:    ['-version']
			inputs:  [ToolInputSpec{
				name:   'sub/in.txt'
				source: ext_link
			}]
		}, false)!
		assert os.read_file(os.join_path(prep_in.work_dir, 'sub', 'in.txt'))! == 'staged-from-link'
		assets_dir := os.join_path(app_data_dir()!, 'assets')
		assert prep_in.policy.write_paths.len == 0
		assert prep_in.work_dir in prep_in.policy.owned_write_paths
		if c_dir := cache_dir() {
			assert c_dir in prep_in.policy.owned_write_paths
			assert c_dir !in prep_in.policy.write_paths
		}
		assert prep_in.policy.append_create_paths == [assets_dir]
		assert assets_dir !in prep_in.policy.write_paths
		assert assets_dir !in prep_in.policy.owned_write_paths

		prep_probe := prepare_tool_run(ToolRun{
			run_id:  'run-ffprobe-in'
			program: 'dez-ffprobe'
			args:    ['-version']
		}, false)!
		assert prep_probe.policy.write_paths.len == 0
		assert prep_probe.policy.append_create_paths == [assets_dir]
		assert assets_dir !in prep_probe.policy.write_paths
		assert assets_dir !in prep_probe.policy.owned_write_paths
	}
}

@[heap]
struct ToolCapture {
mut:
	mu     &sync.Mutex = sync.new_mutex()
	events []string
}

const g_test_tool_cap = &ToolCapture{}

fn capture_tool_ev(ev string) {
	mut cap := unsafe { g_test_tool_cap }
	cap.mu.@lock()
	cap.events << ev
	cap.mu.unlock()
}

fn test_kept_cancels_ring_and_live_execution() {
	$if windows {
		return
	}
	tmp := setup_test_tools_env('live')
	defer { cleanup_test_tools_env(tmp) }
	res := os.join_path(tmp, 'res')

	_ = create_fake_tool(res, 'dez-ffmpeg', '#!/bin/sh\necho "out-line"\necho "err-line" >&2\nexit 0\n')!

	mut cap := unsafe { g_test_tool_cap }
	cap.mu.@lock()
	cap.events.clear()
	cap.mu.unlock()

	run_bundled_tool_with_opts(ToolRun{
		run_id:  'live-run-1'
		program: 'dez-ffmpeg'
		args:    ['-version']
	}, false, capture_tool_ev)

	cap.mu.@lock()
	evs := cap.events.clone()
	cap.mu.unlock()
	joined := evs.join('\n')
	assert joined.contains('out-line'), 'expected out-line in ${evs}'
	assert joined.contains('err-line'), 'expected err-line in ${evs}'
	assert joined.contains('"kind":"exited","code":0'), 'expected exit 0 in ${evs}'

	// Test KEPT_CANCELS ring limit of 16
	for i := 0; i < kept_cancels + 4; i++ {
		_ = cancel_bundled_tool('ring-${i}')
	}
	assert !was_recently_cancelled('ring-0')
	assert was_recently_cancelled('ring-${kept_cancels + 3}')
}

fn test_system_ffmpeg_ffprobe_and_confinement_filters() {
	tmp := setup_test_tools_env('sysff')
	defer { cleanup_test_tools_env(tmp) }

	if ffprobe_bin := os.find_abs_path_of_executable('ffprobe') {
		resolved := resolve_tool_path_with_system_fallback('dez-ffprobe', true)!
		assert resolved == ffprobe_bin

		prep := prepare_tool_run(ToolRun{
			run_id:  'sys-ffprobe-prep'
			program: 'dez-ffprobe'
			args:    ['-version']
		}, true)!
		confinement.validate_policy(prep.policy)!
		$if linux {
			seccomp_prog := confinement.build_seccomp_filter(prep.policy)
			assert seccomp_prog.len > 0
		}

		mut cap := unsafe { g_test_tool_cap }
		cap.mu.@lock()
		cap.events.clear()
		cap.mu.unlock()

		run_bundled_tool_with_opts(ToolRun{
			run_id:  'sys-ffprobe-live'
			program: 'dez-ffprobe'
			args:    ['-version']
		}, true, capture_tool_ev)

		cap.mu.@lock()
		evs := cap.events.clone()
		cap.mu.unlock()
		joined := evs.join('\n')
		assert joined.contains('ffprobe version')
		assert joined.contains('"kind":"exited","code":0')
	}

	if ffmpeg_bin := os.find_abs_path_of_executable('ffmpeg') {
		resolved := resolve_tool_path_with_system_fallback('dez-ffmpeg', true)!
		assert resolved == ffmpeg_bin
	}
}

fn test_tool_event_end_formats_and_stop_all_runs() {
	assert tool_event_end('exited', 0) == '{"kind":"end","data":{"kind":"exited","code":0}}'
	assert tool_event_end('exited', none) == '{"kind":"end","data":{"kind":"exited","code":null}}'
	assert tool_event_end('cancelled', none) == '{"kind":"end","data":{"kind":"cancelled"}}'
	assert tool_event_end('timedOut', none) == '{"kind":"end","data":{"kind":"timedOut"}}'

	$if windows {
		return
	}
	tmp := setup_test_tools_env('stopall')
	defer { cleanup_test_tools_env(tmp) }
	res := os.join_path(tmp, 'res')
	_ = create_fake_tool(res, 'dez-ffmpeg', '#!/bin/sh\nsleep 30\n')!

	done := chan bool{cap: 1}
	spawn fn [done] () {
		run_bundled_tool_with_opts(ToolRun{
			run_id:           'stop-all-run-1'
			program:          'dez-ffmpeg'
			args:             ['-version']
			timeout_ms:       30_000
			max_output_bytes: 65536
		}, false, fn (_ev string) {})
		done <- true
	}()

	time.sleep(250 * time.millisecond)
	stop_all_runs()
	finished := <-done
	assert finished
}

fn test_tool_stream_bridge_clamps_output_at_max_output() {
	mut cap := unsafe { g_test_tool_cap }
	cap.mu.@lock()
	cap.events.clear()
	cap.mu.unlock()

	mut bridge := &ToolStreamBridge{
		emit:       capture_tool_ev
		max_output: 10
	}
	bridge.handle_event(sidecar.SidecarStreamEvent{
		kind:  .stdout
		chunk: '1234567890'.bytes()
	})
	// Simulate an upstream overshoot chunk arriving at the exact cap boundary.
	bridge.handle_event(sidecar.SidecarStreamEvent{
		kind:  .stdout
		chunk: 'EXTRA_BYTES'.bytes()
	})
	bridge.handle_event(sidecar.SidecarStreamEvent{
		kind: .error
		code: 'output_limit'
	})

	cap.mu.@lock()
	evs := cap.events.clone()
	cap.mu.unlock()
	assert evs == [
		'{"kind":"output","data":{"stream":"stdout","text":"1234567890"}}',
		'{"kind":"end","data":{"kind":"outputTooLarge"}}',
	]
}

fn test_system_runtime_read_paths_only_returns_existing_paths() {
	paths := system_runtime_read_paths()
	for p in paths {
		assert os.exists(p), 'system_runtime_read_paths returned missing path: ${p}'
	}
	$if !windows {
		assert '/usr/lib' in paths
		assert '/dev/null' in paths
	}
}
