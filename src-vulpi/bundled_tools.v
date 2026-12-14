module main

import os
import sync
import vulpi.capabilities
import vulpi.plugins.confinement
import vulpi.plugins.sidecar

pub const bundled_tools_list = ['dez-ffmpeg', 'dez-ffprobe', 'dez-deno']
pub const kept_cancels = 16
pub const input_queue_limit = 16
pub const output_piece_bytes = 16 * 1024
pub const default_tool_timeout_ms = u64(120_000)
pub const max_tool_timeout_ms = u64(3_600_000)
pub const default_tool_max_output_bytes = u64(16) * 1024 * 1024
pub const max_tool_output_bytes_limit = u64(256) * 1024 * 1024
pub const default_deno_memory_mb = 512

pub struct ToolInputSpec {
pub:
	name   string
	source string
	root   string
	path   string
}

pub struct ToolRun {
pub:
	run_id              string
	program             string
	args                []string
	stdin               bool
	app_folder          ?string
	built_in_app        ?string
	conversation_folder ?string
	work_folder         ?string
	inputs              []ToolInputSpec
	stdin_text          ?string
	timeout_ms          ?u64
	max_output_bytes    ?u64
	native_canvas       bool
	time_zone           ?string
}

pub fn tool_event_output(stream string, text string) string {
	return '{"kind":"output","data":{"stream":${json_quote(stream)},"text":${json_quote(text)}}}'
}

pub fn tool_event_end(kind string, code ?int) string {
	if c := code {
		return '{"kind":"end","data":{"kind":${json_quote(kind)},"code":${c}}}'
	}
	if kind == 'exited' {
		return '{"kind":"end","data":{"kind":"exited","code":null}}'
	}
	return '{"kind":"end","data":{"kind":${json_quote(kind)}}}'
}

pub type ToolEmitFn = fn (event_json string)

// --- TextDecoder (incremental UTF-8 safe across chunk boundaries) ---

pub struct TextDecoder {
mut:
	pending []u8
}

fn utf8_seq_len(b u8) int {
	if b < 0x80 {
		return 1
	} else if b >= 0xC2 && b <= 0xDF {
		return 2
	} else if b >= 0xE0 && b <= 0xEF {
		return 3
	} else if b >= 0xF0 && b <= 0xF4 {
		return 4
	}
	return 0
}

fn is_valid_utf8_seq(seq []u8) bool {
	if seq.len == 0 {
		return false
	}
	b0 := seq[0]
	if seq.len == 1 {
		return b0 < 0x80
	}
	if seq.len == 2 {
		return b0 >= 0xC2 && b0 <= 0xDF && (seq[1] & 0xC0) == 0x80
	}
	if seq.len == 3 {
		if (seq[1] & 0xC0) != 0x80 || (seq[2] & 0xC0) != 0x80 {
			return false
		}
		if b0 == 0xE0 && seq[1] < 0xA0 {
			return false
		}
		if b0 == 0xED && seq[1] >= 0xA0 {
			return false
		}
		return b0 >= 0xE0 && b0 <= 0xEF
	}
	if seq.len == 4 {
		if (seq[1] & 0xC0) != 0x80 || (seq[2] & 0xC0) != 0x80 || (seq[3] & 0xC0) != 0x80 {
			return false
		}
		if b0 == 0xF0 && seq[1] < 0x90 {
			return false
		}
		if b0 == 0xF4 && seq[1] > 0x8F {
			return false
		}
		return b0 >= 0xF0 && b0 <= 0xF4
	}
	return false
}

pub fn (mut d TextDecoder) push(chunk []u8) string {
	if chunk.len == 0 && d.pending.len == 0 {
		return ''
	}
	mut data := []u8{cap: d.pending.len + chunk.len}
	data << d.pending
	data << chunk
	d.pending.clear()

	mut out := []u8{cap: data.len}
	mut i := 0
	for i < data.len {
		b := data[i]
		if b < 0x80 {
			out << b
			i++
			continue
		}
		need := utf8_seq_len(b)
		if need == 0 {
			out << [u8(0xEF), 0xBF, 0xBD] // U+FFFD
			i++
			continue
		}
		if i + need > data.len {
			// Check if prefix bytes so far are valid continuation bytes; if invalid, flush U+FFFD now.
			mut valid_prefix := true
			for k := i + 1; k < data.len; k++ {
				if (data[k] & 0xC0) != 0x80 {
					valid_prefix = false
					break
				}
			}
			if valid_prefix {
				d.pending << data[i..]
				break
			}
			out << [u8(0xEF), 0xBF, 0xBD]
			i++
			continue
		}
		seq := data[i..i + need].clone()
		if is_valid_utf8_seq(seq) {
			out << seq
			i += need
		} else {
			out << [u8(0xEF), 0xBF, 0xBD]
			i++
		}
	}
	return out.bytestr()
}

pub fn (mut d TextDecoder) finish() string {
	if d.pending.len == 0 {
		return ''
	}
	d.pending.clear()
	return '\uFFFD'
}

// --- OutputBudget ---

pub struct OutputBudget {
pub:
	limit u64
pub mut:
	used     u64
	exceeded bool
}

pub fn new_output_budget(limit u64) OutputBudget {
	eff := if limit == 0 {
		default_tool_max_output_bytes
	} else if limit > max_tool_output_bytes_limit {
		max_tool_output_bytes_limit
	} else {
		limit
	}
	return OutputBudget{
		limit: eff
	}
}

pub fn (mut b OutputBudget) consume(bytes_len int) bool {
	if b.exceeded {
		return false
	}
	if b.used + u64(bytes_len) > b.limit {
		b.exceeded = true
		return false
	}
	b.used += u64(bytes_len)
	return true
}

// --- Tool Path Resolution ---

fn system_tool_name(bundled_name string) string {
	return match bundled_name {
		'dez-ffmpeg' { 'ffmpeg' }
		'dez-ffprobe' { 'ffprobe' }
		'dez-deno' { 'deno' }
		else { bundled_name }
	}
}

fn target_triple_suffix() string {
	$if linux {
		$if amd64 {
			return 'x86_64-unknown-linux-gnu'
		} $else $if arm64 {
			return 'aarch64-unknown-linux-gnu'
		}
	} $else $if macos {
		$if arm64 {
			return 'aarch64-apple-darwin'
		} $else $if amd64 {
			return 'x86_64-apple-darwin'
		}
	} $else $if windows {
		return 'x86_64-pc-windows-msvc'
	}
	return ''
}

pub fn resolve_tool_path(tool string) !string {
	allow_sys := os.getenv('VULPI_ALLOW_SYSTEM_TOOLS') == '1'
	return resolve_tool_path_with_system_fallback(tool, allow_sys)
}

pub fn resolve_tool_path_with_system_fallback(tool string, allow_system bool) !string {
	if tool !in bundled_tools_list {
		return error('Unsupported bundled tool: ${tool}')
	}
	ext := $if windows { '.exe' } $else { '' }
	triple := target_triple_suffix()
	short := system_tool_name(tool)

	mut candidates := []string{}
	exe_dir := os.dir(os.executable())
	candidates << os.join_path(exe_dir, '${tool}${ext}')
	if triple.len > 0 {
		candidates << os.join_path(exe_dir, '${tool}-${triple}${ext}')
	}
	candidates << os.join_path(exe_dir, 'binaries', '${tool}${ext}')
	candidates << os.join_path(exe_dir, 'binaries', short, '${short}${ext}')

	if res_dir := resource_dir() {
		candidates << os.join_path(res_dir, 'binaries', '${tool}${ext}')
		if triple.len > 0 {
			candidates << os.join_path(res_dir, 'binaries', '${tool}-${triple}${ext}')
		}
		candidates << os.join_path(res_dir, 'binaries', short, '${short}${ext}')
		candidates << os.join_path(res_dir, 'binaries', short, '${tool}${ext}')
	}

	for cand in candidates {
		if os.is_file(cand) && os.is_executable(cand) {
			return cand
		}
	}

	if allow_system {
		if found := os.find_abs_path_of_executable('${short}${ext}') {
			return found
		}
	}
	return error('Bundled tool binary not found: ${tool}')
}

// --- Work Folder & Input Staging ---

pub fn prepare_work_folder(run_id string, folder ?string) !string {
	clean_id := sanitize_id(run_id)!
	cache_base := cache_dir()!
	rel_folder := if f := folder {
		parts := split_relative_path(f) or { return error('Invalid work folder path: ${f}') }
		if has_link_below(cache_base, parts)! {
			return error('Symlinks are not allowed in work folder.')
		}
		os.join_path(cache_base, ...parts)
	} else {
		work_rel := ['work', clean_id]
		if has_link_below(cache_base, work_rel)! {
			return error('Symlinks are not allowed in work folder.')
		}
		os.join_path(cache_base, 'work', clean_id)
	}
	make_private_folder(rel_folder)!
	return rel_folder
}

pub fn copy_input(spec ToolInputSpec, work_dir string) !string {
	parts := split_relative_path(spec.name)!
	mut source_abs := spec.source
	if source_abs.len == 0 {
		if spec.root.len == 0 || spec.path.len == 0 {
			return error('Input source path is required.')
		}
		root := parse_file_root(spec.root)!
		_, _, resolved := resolve_checked_path(root, spec.path)!
		source_abs = resolved
	}
	if !os.is_abs_path(source_abs) || source_abs.contains('\0') {
		return error('The source of the input file ${spec.name} is not an absolute path.')
	}
	for seg in source_abs.replace('\\', '/').split('/') {
		if seg == '..' {
			return error('The source of the input file ${spec.name} contains `..`.')
		}
	}
	link_roots := dez_link_roots()
	if through_link_roots(link_roots, source_abs)! {
		return error('The source of the input file ${spec.name} goes through a link in the folder of a program.')
	}
	below_root := path_is_below_link_roots(link_roots, source_abs)
	data := read_plain_file_bytes(source_abs, max_app_file_bytes, !below_root)!

	mut dst := work_dir
	for i := 0; i < parts.len - 1; i++ {
		dst = os.join_path(dst, parts[i])
		if through_link_roots(link_roots, dst)! || has_link_below_path(work_dir, dst)! {
			return error('The folder of the input file ${spec.name} goes through a link.')
		}
		make_private_folder(dst)!
	}
	dst = os.join_path(dst, parts[parts.len - 1])
	if has_link_below_path(work_dir, dst)! {
		return error('Symlinks are not allowed in staged inputs.')
	}
	if posix_lstat(dst)!.exists {
		return error('The work folder already has a file named ${spec.name}.')
	}
	write_private_file(dst, data)!
	return dst
}

// --- ProgramRules & Confinement ---

pub struct PreparedToolRun {
pub:
	executable string
	args       []string
	work_dir   string
	env        map[string]string
	policy     confinement.ConfinementPolicy
	timeout_ms u64
	max_output u64
}

pub fn check_ffmpeg_args(args []string) ! {
	for arg in args {
		if arg.contains('\0') {
			return error('NUL byte is not allowed in tool arguments.')
		}
		lower := arg.to_lower()
		for blocked in ['http://', 'https://', 'ftp://', 'tcp://', 'udp://', 'rtmp://', 'rtsp://',
			'tls://', 'crypto:', 'concatf:', 'async:'] {
			if lower.starts_with(blocked) || (lower.contains('://') && blocked.ends_with('://')
				&& lower.contains(blocked)) {
				return error('Network and external protocols are disabled in ${blocked}.')
			}
		}
		if lower == '-filter_complex_script' || lower == '-filter_script'
			|| lower == '-passlogfile' {
			return error('External script/log flags are not permitted.')
		}
	}
}

pub fn check_deno_user_args(args []string) ! {
	for arg in args {
		if arg.contains('\0') {
			return error('NUL byte is not allowed in tool arguments.')
		}
		if arg.starts_with('--allow-') || arg.starts_with('--no-lock') || arg == '-A'
			|| arg == '--allow-all' || arg.starts_with('--v8-flags') || arg.starts_with('--import-map')
			|| arg.starts_with('--env') {
			return error('Permission and runtime override flags are not permitted for dez-deno.')
		}
	}
}

fn is_valid_time_zone(tz string) bool {
	if tz.len == 0 || tz.len > 64 {
		return false
	}
	first := tz[0]
	if !((first >= `a` && first <= `z`) || (first >= `A` && first <= `Z`)
		|| (first >= `0` && first <= `9`)) {
		return false
	}
	for ch in tz {
		ok := (ch >= `a` && ch <= `z`) || (ch >= `A` && ch <= `Z`) || (ch >= `0` && ch <= `9`)
			|| ch == `_` || ch == `+` || ch == `-` || ch == `/`
		if !ok {
			return false
		}
	}
	return true
}

fn resolve_deno_script_and_dirs(run ToolRun) !(string, []string, []string, []string, string) {
	mut read_dirs := []string{}
	mut write_dirs := []string{}
	mut append_dirs := []string{}

	res_dir := resource_dir() or { '' }
	if res_dir.len > 0 {
		libs_dir := os.join_path(res_dir, 'libs')
		if os.is_dir(libs_dir) {
			read_dirs << libs_dir
		}
		fonts_dir := os.join_path(res_dir, 'fonts')
		if os.is_dir(fonts_dir) {
			read_dirs << fonts_dir
		}
	}

	mut app_dir_path := ''
	mut app_is_owned := false
	if b_app := run.built_in_app {
		if run.app_folder != none {
			return error('A run cannot have both an app folder and a built-in app.')
		}
		if !is_app_file_segment(b_app) {
			return error('Invalid builtInApp name.')
		}
		if res_dir.len == 0 {
			return error('Resource folder is unavailable.')
		}
		app_dir_path = os.join_path(res_dir, 'builtin-apps', b_app)
		if !os.is_dir(app_dir_path) {
			return error('Built-in app folder not found.')
		}
		read_dirs << app_dir_path
	} else if u_app := run.app_folder {
		if !is_app_file_segment(u_app) {
			return error('Invalid appFolder name.')
		}
		base := app_data_dir()!
		if has_link_below(base, ['apps', u_app])! {
			return error('Symlinks are not allowed in app folder.')
		}
		app_dir_path = os.join_path(base, 'apps', u_app)
		if !os.is_dir(app_dir_path) {
			return error('App folder not found.')
		}
		app_is_owned = true
		read_dirs << app_dir_path
		write_dirs << app_dir_path
	}

	if conv := run.conversation_folder {
		if !is_app_file_segment(conv) {
			return error('Invalid conversation id.')
		}
		app_base := app_data_dir()!
		if has_link_below(app_base, ['work', conv])! {
			return error('Symlinks are not allowed in conversation folder.')
		}
		conv_path := os.join_path(app_base, 'work', conv)
		make_private_folder(conv_path)!
		read_dirs << conv_path
		write_dirs << conv_path
		append_dirs << conv_path
	}

	mut fontconfig_file := ''
	if run.native_canvas && res_dir.len > 0 {
		fc := os.join_path(res_dir, 'libs', 'dez-media', 'fonts.conf')
		if os.is_file(fc) {
			fontconfig_file = fc
		}
	}

	_ = app_is_owned
	return app_dir_path, read_dirs, write_dirs, append_dirs, fontconfig_file
}

pub fn prepare_tool_run(run ToolRun, allow_system bool) !PreparedToolRun {
	if run.run_id.len == 0 {
		return error('runId is required.')
	}
	_ := sanitize_id(run.run_id)!
	if run.program !in bundled_tools_list {
		return error('Not a bundled tool: ${run.program}')
	}
	exe := resolve_tool_path_with_system_fallback(run.program, allow_system)!
	if f := run.work_folder {
		parts := split_relative_path(f) or { return error('Invalid work folder path: ${f}') }
		if run.program == 'dez-deno' && (parts.len != 2 || parts[0] != 'work') {
			return error('The work folder of this program must be a folder of work/, and not ${f}')
		}
	}
	if run.program == 'dez-ffmpeg' || run.program == 'dez-ffprobe' {
		if run.app_folder != none || run.built_in_app != none || run.conversation_folder != none
			|| run.native_canvas {
			return error('A run of ${run.program} cannot have an app, a conversation folder, or a native library.')
		}
		check_ffmpeg_args(run.args)!
	} else if run.program == 'dez-deno' {
		check_deno_user_args(run.args)!
		if run.args.len != 1 {
			return error('A run of dez-deno takes one argument, the name of a script file.')
		}
		_ := split_relative_path(run.args[0])!
	}
	if tz := run.time_zone {
		if tz.len > 0 && !is_valid_time_zone(tz) {
			return error('Invalid time zone: ${tz}')
		}
	}
	work_dir := prepare_work_folder(run.run_id, run.work_folder)!

	for inp in run.inputs {
		_ := copy_input(inp, work_dir)!
	}

	timeout_ms := if t := run.timeout_ms {
		if t == 0 {
			default_tool_timeout_ms
		} else if t > max_tool_timeout_ms {
			max_tool_timeout_ms
		} else {
			t
		}
	} else {
		default_tool_timeout_ms
	}
	max_out := if m := run.max_output_bytes {
		if m == 0 {
			default_tool_max_output_bytes
		} else if m > max_tool_output_bytes_limit {
			max_tool_output_bytes_limit
		} else {
			m
		}
	} else {
		default_tool_max_output_bytes
	}

	mut final_args := []string{}
	mut read_paths := []string{}
	write_paths := []string{}
	mut owned_write_paths := [work_dir]
	mut append_create_paths := []string{}
	mut env := map[string]string{}

	if run.program == 'dez-ffmpeg' || run.program == 'dez-ffprobe' {
		if run.app_folder != none || run.built_in_app != none || run.conversation_folder != none
			|| run.native_canvas {
			return error('A run of ${run.program} cannot have an app, a conversation folder, or a native library.')
		}
		check_ffmpeg_args(run.args)!
		final_args = run.args.clone()
		if c_dir := cache_dir() {
			if c_dir !in read_paths {
				read_paths << c_dir
			}
			if c_dir !in owned_write_paths {
				owned_write_paths << c_dir
			}
		}
		if a_dir := app_data_dir() {
			assets_dir := os.join_path(a_dir, 'assets')
			make_private_folder(assets_dir) or {}
			if os.is_dir(assets_dir) && assets_dir !in append_create_paths {
				append_create_paths << assets_dir
			}
		}
		if res_dir := resource_dir() {
			fonts_dir := os.join_path(res_dir, 'fonts')
			if os.is_dir(fonts_dir) {
				read_paths << fonts_dir
			}
		}
	} else if run.program == 'dez-deno' {
		check_deno_user_args(run.args)!
		if run.args.len != 1 {
			return error('A run of dez-deno takes one argument, the name of a script file.')
		}
		script_rel := run.args[0]
		_ := split_relative_path(script_rel)!
		app_dir_path, extra_reads, extra_writes, extra_appends, fc_file := resolve_deno_script_and_dirs(run)!
		for r in extra_reads {
			read_paths << r
		}
		for w in extra_writes {
			if w !in owned_write_paths {
				owned_write_paths << w
			}
		}
		for a in extra_appends {
			if a !in append_create_paths {
				append_create_paths << a
			}
		}

		// Script may live in work_dir (from staged input) or in app_dir_path
		work_script := os.join_path(work_dir, ...script_rel.split('/'))
		mut script_arg := './${script_rel}'
		if !os.is_file(work_script) {
			if app_dir_path.len > 0 {
				app_script := os.join_path(app_dir_path, ...script_rel.split('/'))
				if os.is_file(app_script) {
					script_arg = app_script
				} else {
					return error('Deno entry script not found.')
				}
			} else {
				return error('Deno entry script not found.')
			}
		}

		mut deno_reads := [work_dir]
		for r in read_paths {
			if r !in deno_reads {
				deno_reads << r
			}
		}
		mut deno_writes := [work_dir]
		for w in owned_write_paths {
			if w !in deno_writes {
				deno_writes << w
			}
		}

		final_args << 'run'
		final_args << '--no-prompt'
		final_args << '--no-remote'
		final_args << '--no-npm'
		final_args << '--no-config'
		final_args << '--no-lock'
		final_args << '--v8-flags=--max-old-space-size=${default_deno_memory_mb}'
		final_args << '--allow-read=${deno_reads.join(',')}'
		final_args << '--allow-write=${deno_writes.join(',')}'
		if res_dir := resource_dir() {
			imap := os.join_path(res_dir, 'libs', 'import_map.json')
			if os.is_file(imap) {
				final_args << '--import-map=${imap}'
			}
			if run.native_canvas {
				skia_node := os.join_path(res_dir, 'libs', 'skia-canvas', 'lib', 'skia.node')
				if os.is_file(skia_node) {
					final_args << '--allow-ffi=${skia_node}'
				}
				final_args << '--allow-env=https_proxy,HTTPS_PROXY,http_proxy,HTTP_PROXY,LC_ALL,LC_MESSAGES,LANG,LANGUAGE,SKIA_CANVAS_STRICT,LOG_HEAP'
				if fc_file.len > 0 {
					env['FONTCONFIG_FILE'] = fc_file
				}
			}
		}
		final_args << script_arg
		deno_dir := os.join_path(work_dir, 'deno-dir')
		make_private_folder(deno_dir) or {}
		env['DENO_DIR'] = deno_dir
		env['DENO_NO_UPDATE_CHECK'] = '1'
		env['NO_COLOR'] = '1'
	}

	if tz := run.time_zone {
		if tz.len > 0 {
			if !is_valid_time_zone(tz) {
				return error('Invalid time zone: ${tz}')
			}
			env['TZ'] = tz
		}
	}
	env['DEZ_WORK_DIR'] = work_dir
	if run.native_canvas {
		env['DEZ_NATIVE_CANVAS'] = '1'
	}

	policy := build_confinement_policy(ToolConfinementConfig{
		program:             run.program
		executable_path:     exe
		work_dir:            work_dir
		read_paths:          read_paths
		write_paths:         write_paths
		owned_write_paths:   owned_write_paths
		append_create_paths: append_create_paths
		allow_network:       false
		timeout_ms:          timeout_ms
		mandatory:           run.program == 'dez-deno'
	})
	confinement.validate_policy(policy)!

	return PreparedToolRun{
		executable: exe
		args:       final_args
		work_dir:   work_dir
		env:        env
		policy:     policy
		timeout_ms: timeout_ms
		max_output: max_out
	}
}

// --- Active Runs, Cancellation, Stdin Queue & Shutdown ---

@[heap]
struct ToolRunRegistry {
mut:
	mu           &sync.Mutex             = sync.new_mutex()
	mgr          &sidecar.SidecarManager = sidecar.new_sidecar_manager(sidecar.Registry{})
	profiles     map[string]sidecar.SidecarProfile
	kept_cancels []string
}

const g_tool_runs = &ToolRunRegistry{}

fn record_kept_cancel_unlocked(mut reg ToolRunRegistry, run_id string) {
	if run_id in reg.kept_cancels {
		return
	}
	reg.kept_cancels << run_id
	if reg.kept_cancels.len > kept_cancels {
		reg.kept_cancels.delete(0)
	}
}

pub fn was_recently_cancelled(run_id string) bool {
	mut reg := unsafe { g_tool_runs }
	reg.mu.@lock()
	defer {
		reg.mu.unlock()
	}
	return run_id in reg.kept_cancels
}

pub fn cancel_bundled_tool(run_id string) bool {
	mut reg := unsafe { g_tool_runs }
	reg.mu.@lock()
	record_kept_cancel_unlocked(mut reg, run_id)
	mut mgr := reg.mgr
	reg.mu.unlock()
	return mgr.cancel_run(run_id)
}

pub fn write_bundled_tool_input(run_id string, data string) ! {
	mut reg := unsafe { g_tool_runs }
	reg.mu.@lock()
	mut mgr := reg.mgr
	reg.mu.unlock()
	_ = mgr.write_stdin(run_id, data.bytes())!
}

pub fn stop_all_runs() {
	mut reg := unsafe { g_tool_runs }
	reg.mu.@lock()
	mut mgr := reg.mgr
	reg.mu.unlock()
	mgr.shutdown()
}

fn ensure_sidecar_profile(mut reg ToolRunRegistry, program string, executable string, max_output u64) !&sidecar.SidecarManager {
	is_deno := program == 'dez-deno'
	desired := sidecar.SidecarProfile{
		name:                  program
		executable:            executable
		allow_dynamic_args:    true
		arg_rules:             [
			sidecar.ArgRule{
				name:       'arg'
				kind:       .regex
				pattern:    '.*'
				required:   false
				repeatable: true
				max_repeat: sidecar.max_sidecar_args
			},
		]
		clear_env:             true
		sanitize_path:         true
		confinement:           confinement.ConfinementPolicy{
			mandatory:        is_deno
			allow_network:    false
			deny_raw_sockets: true
			deny_ptrace:      true
			deny_symlinks:    true
			strict_seccomp:   true
		}
		mandatory_confinement: is_deno
		allow_system_runtime:  true
		max_output_bytes:      max_output
	}
	reg.mu.@lock()
	defer {
		reg.mu.unlock()
	}
	existing := reg.profiles[program] or { sidecar.SidecarProfile{} }
	if existing.executable != executable || existing.max_output_bytes != max_output
		|| existing.mandatory_confinement != is_deno {
		reg.profiles[program] = desired
		mut new_reg := sidecar.Registry{}
		mut live_keys := []string{}
		for name, prof in reg.profiles {
			if os.is_file(prof.executable) {
				new_reg.register_profile(prof)!
				live_keys << name
			}
		}
		for stale in reg.profiles.keys() {
			if stale !in live_keys {
				reg.profiles.delete(stale)
			}
		}
		reg.mgr.set_registry(new_reg)
	}
	return reg.mgr
}

@[heap]
struct ToolStreamBridge {
	emit       ToolEmitFn @[required]
	max_output u64
mut:
	mu            sync.Mutex
	out_dec       TextDecoder
	err_dec       TextDecoder
	emitted_bytes u64
	ended         bool
}

fn (mut b ToolStreamBridge) mark_ended() bool {
	b.mu.@lock()
	defer {
		b.mu.unlock()
	}
	if b.ended {
		return false
	}
	b.ended = true
	return true
}

fn (mut b ToolStreamBridge) bounded_chunk(chunk []u8) []u8 {
	if b.max_output == 0 {
		return chunk
	}
	if b.emitted_bytes >= b.max_output {
		return []u8{}
	}
	rem := b.max_output - b.emitted_bytes
	if u64(chunk.len) <= rem {
		b.emitted_bytes += u64(chunk.len)
		return chunk
	}
	b.emitted_bytes = b.max_output
	return chunk[..int(rem)]
}

fn (mut b ToolStreamBridge) handle_event(ev sidecar.SidecarStreamEvent) {
	b.mu.@lock()
	defer {
		b.mu.unlock()
	}
	match ev.kind {
		.stdout {
			if b.ended {
				return
			}
			chunk := b.bounded_chunk(ev.chunk)
			if chunk.len == 0 {
				return
			}
			text := b.out_dec.push(chunk)
			emit_chunked_text('stdout', text, b.emit)
		}
		.stderr {
			if b.ended {
				return
			}
			chunk := b.bounded_chunk(ev.chunk)
			if chunk.len == 0 {
				return
			}
			text := b.err_dec.push(chunk)
			emit_chunked_text('stderr', text, b.emit)
		}
		.exit {
			rem_out := b.out_dec.finish()
			rem_err := b.err_dec.finish()
			already := b.ended
			b.ended = true
			emit_chunked_text('stdout', rem_out, b.emit)
			emit_chunked_text('stderr', rem_err, b.emit)
			if !already {
				if ev.signal > 0 {
					b.emit(tool_event_end('exited', none))
				} else {
					b.emit(tool_event_end('exited', ev.exit_code))
				}
			}
		}
		.error {
			rem_out := b.out_dec.finish()
			rem_err := b.err_dec.finish()
			already := b.ended
			b.ended = true
			emit_chunked_text('stdout', rem_out, b.emit)
			emit_chunked_text('stderr', rem_err, b.emit)
			if already {
				return
			}
			if ev.code == 'cancelled' {
				b.emit(tool_event_end('cancelled', none))
			} else if ev.code == 'timeout' {
				b.emit(tool_event_end('timedOut', none))
			} else if ev.code == 'output_limit' {
				b.emit(tool_event_end('outputTooLarge', none))
			} else {
				b.emit(tool_event_output('stderr', ev.message))
				b.emit(tool_event_end('exited', 1))
			}
		}
	}
}

fn emit_chunked_text(stream string, text string, emit ToolEmitFn) {
	if text.len == 0 {
		return
	}
	mut offset := 0
	for offset < text.len {
		mut end := offset + output_piece_bytes
		if end >= text.len {
			end = text.len
		} else {
			// Back up to UTF-8 codepoint boundary so emitted piece is valid UTF-8.
			for end > offset && (text[end] & 0xC0) == 0x80 {
				end--
			}
			if end == offset {
				end = offset + output_piece_bytes
			}
		}
		emit(tool_event_output(stream, text[offset..end]))
		offset = end
	}
}

pub fn run_bundled_tool(run ToolRun, emit ToolEmitFn) {
	run_bundled_tool_with_opts(run, os.getenv('VULPI_ALLOW_SYSTEM_TOOLS') == '1', emit)
}

pub fn run_bundled_tool_with_opts(run ToolRun, allow_system bool, emit ToolEmitFn) {
	if was_recently_cancelled(run.run_id) {
		emit(tool_event_end('cancelled', none))
		return
	}
	prep := prepare_tool_run(run, allow_system) or {
		emit(tool_event_output('stderr', err.msg()))
		emit(tool_event_end('exited', 1))
		return
	}
	run_prepared_tool(run, prep, emit)
}

pub fn run_prepared_tool(run ToolRun, prep PreparedToolRun, emit ToolEmitFn) {
	if was_recently_cancelled(run.run_id) {
		emit(tool_event_end('cancelled', none))
		return
	}

	mut reg := unsafe { g_tool_runs }
	mut mgr := ensure_sidecar_profile(mut reg, run.program, prep.executable, prep.max_output) or {
		emit(tool_event_output('stderr', err.msg()))
		emit(tool_event_end('exited', 1))
		return
	}

	mut grants := capabilities.new_grant_registry()
	grants.grant(capabilities.GrantRequest{
		path:       prep.work_dir
		mode:       .dir
		webview_id: 'main'
	}) or {
		emit(tool_event_output('stderr', err.msg()))
		emit(tool_event_end('exited', 1))
		return
	}

	mut bridge := &ToolStreamBridge{
		emit:       emit
		max_output: prep.max_output
	}
	init_stdin := run.stdin_text or { '' }
	close_on_spawn := !run.stdin && init_stdin.len == 0

	timeout_i := if prep.timeout_ms > u64(max_i32) {
		max_i32
	} else {
		int(prep.timeout_ms)
	}

	spawned_id := mgr.spawn_streaming(run.program, sidecar.SidecarRunOptions{
		run_id:               run.run_id
		args:                 prep.args
		working_dir:          prep.work_dir
		timeout_ms:           timeout_i
		max_output_bytes:     prep.max_output
		grants:               grants
		window_id:            'main'
		confinement_override: prep.policy
		env_override:         prep.env
		close_stdin_on_spawn: close_on_spawn
	}, fn [mut bridge] (ev sidecar.SidecarStreamEvent) {
		bridge.handle_event(ev)
	}) or {
		if bridge.mark_ended() {
			if err.msg().contains('cancelled') {
				emit(tool_event_end('cancelled', none))
			} else {
				emit(tool_event_output('stderr', err.msg()))
				emit(tool_event_end('exited', 1))
			}
		}
		return
	}

	if init_stdin.len > 0 {
		_ = mgr.write_stdin(spawned_id, init_stdin.bytes()) or { 0 }
		if !run.stdin {
			mgr.close_stdin(spawned_id) or {}
		}
	}

	_ = mgr.wait_run(spawned_id) or { sidecar.SidecarExitResult{} }
}
