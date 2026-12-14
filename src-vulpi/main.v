module main

import os
import vulpi.capabilities
import vulpi.plugins.adapters
import vulpi.plugins.fs
import vulpi.plugins.log
import vulpi.runtime
import vulpi.webview

fn load_disk_dist_assets() map[string][]u8 {
	mut out := map[string][]u8{}
	for candidate in [
		os.join_path(os.getwd(), 'dist'),
		os.join_path(os.dir(os.executable()), 'dist'),
		os.join_path(os.dir(os.executable()), 'resources', 'dist'),
	] {
		if !os.is_dir(candidate) {
			continue
		}
		walk_dist_dir(candidate, '', mut out)
		if out.len > 0 {
			return out
		}
	}
	return out
}

fn walk_dist_dir(base string, rel_prefix string, mut out map[string][]u8) {
	items := os.ls(base) or { return }
	for item in items {
		full := os.join_path(base, item)
		rel := if rel_prefix.len == 0 { item } else { '${rel_prefix}/${item}' }
		if os.is_dir(full) {
			walk_dist_dir(full, rel, mut out)
		} else if os.is_file(full) {
			data := os.read_bytes(full) or { continue }
			out[rel] = data
		}
	}
}

fn load_capabilities_manifest_json() string {
	for candidate in [
		os.join_path(os.getwd(), 'vulpi.capabilities.json'),
		os.join_path(os.dir(os.executable()), 'vulpi.capabilities.json'),
	] {
		if os.is_file(candidate) {
			if raw := os.read_file(candidate) {
				return raw
			}
		}
	}
	return ''
}

pub fn dez_window_drag_drop_enabled() bool {
	$if linux {
		return true
	} $else {
		return false
	}
}

pub fn dez_all_command_names() []string {
	return [
		'window.maximize',
		'window.unmaximize',
		'window.is_maximized',
		'window.minimize',
		'window.is_minimized',
		'window.show',
		'window.hide',
		'window.focus',
		'window.is_focused',
		'window.set_title',
		'window.set_size',
		'window.set_position',
		'window.set_fullscreen',
		'window.is_fullscreen',
		'window.inner_size',
		'window.outer_size',
		'window.outer_position',
		'window.scale_factor',
		'window.available_monitors',
		'window.primary_monitor',
		'window.open_devtools',
		'window.gdk_backend',
		'window.close',
		'menu.popup',
		'menu.set',
		'menu.set_app_menu',
		'menu.set_accelerator',
		'menu.set_checked',
		'menu.set_enabled',
		'dialog.open',
		'dialog.save',
		'dialog.message',
		'fs.read',
		'fs.read_bytes',
		'fs.write',
		'fs.write_bytes',
		'fs.stat',
		'fs.exists',
		'fs.list',
		'fs.readdir',
		'fs.mkdir',
		'fs.remove',
		'fs.copy',
		'fs.move',
		'fs.tree',
		'fs.canonical_path',
		'fs.export_file',
		'fs.temp_folders',
		'opener.open_url',
		'opener.open_path',
		'opener.reveal_item',
		'opener.reveal_in_dir',
		'idle.user_idle_ms',
		'notification.show',
		'file_drop.paths',
		'file_drop.dragged_paths',
		'file_drop.grant_paths',
		'paths.app_data',
		'paths.app_data_dir',
		'paths.app_config_dir',
		'paths.cache',
		'paths.app_cache_dir',
		'paths.app_log_dir',
		'paths.home_dir',
		'paths.temp_dir',
		'paths.resource',
		'paths.resource_dir',
		'paths.executable_dir',
		'paths.resolve_resource',
		'get_provider_secret',
		'get_copilot_chat_token',
		'save_provider_secret',
		'delete_provider_secret',
		'get_configured_provider_ids',
		'copilot_start_device_flow',
		'copilot_poll_device_flow',
		'http_request',
		'stream_http',
		'cancel_http_stream',
		'download_app_file',
		'get_latest_release',
		'save_conversation_file',
		'load_conversation_file',
		'list_conversation_files',
		'delete_conversation_file',
		'save_app_file',
		'load_app_file',
		'load_app_file_bytes',
		'delete_app_file',
		'create_folder',
		'move_app_file',
		'list_app_files',
		'list_file_tree',
		'get_app_dir',
		'export_file',
		'temp_folders',
		'canonical_path',
		'dragged_file_paths',
		'is_window_fullscreen',
		'is_window_visible',
		'gdk_backend',
		'open_devtools',
		'show_notification',
		'user_idle_ms',
		'run_bundled_tool',
		'cancel_bundled_tool',
		'write_bundled_tool_input',
	]
}

fn dez_navigation_filter(target_url string, is_main_frame bool) bool {
	if is_main_frame {
		return allows_navigation(target_url)
	}
	trimmed := target_url.trim_space()
	if trimmed.len == 0 || trimmed == 'about:blank' {
		return true
	}
	return trimmed.starts_with('dezapp://localhost/')
		|| trimmed == 'dezapp://localhost'
		|| trimmed.starts_with('http://dezapp.localhost/')
		|| trimmed == 'http://dezapp.localhost'
		|| trimmed.starts_with('vulpi://app/')
		|| trimmed == 'vulpi://app'
}

fn build_dez_backend() !&runtime.WebviewBackend {
	app_dir := get_app_dir(.app)!
	if res := resource_dir() {
		set_resource_dir(res)
	}

	dev_url := os.getenv('DEZ_DEV_URL')
	vulpi_dev := os.getenv('VULPI_DEV_URL')
	launch_url := if dev_url.len > 0 {
		dev_url
	} else if vulpi_dev.len > 0 {
		vulpi_dev
	} else {
		'vulpi://app/index.html'
	}
	origin := if launch_url.starts_with('http://') || launch_url.starts_with('https://') {
		launch_url.all_before('/index.html')
	} else {
		'vulpi://app'
	}

	mut assets := vulpi_embedded_assets()
	if assets.len == 0 && launch_url.starts_with('vulpi://') {
		assets = load_disk_dist_assets()
	}

	mut perms := capabilities.new_permission_set()
	for cmd in dez_all_command_names() {
		perms.grant(capabilities.Capability{
			window:  'main'
			command: cmd
			scopes:  ['*']
		})
	}

	automation := os.getenv('DEZ_AUTOMATION') == '1' || os.getenv('VULPI_AUTOMATION') == '1'
	debug_flag := os.getenv('DEZ_DEBUG') == '1' || dev_url.len > 0 || vulpi_dev.len > 0

	cfg := runtime.WebviewBackendConfig{
		window_name:                'main'
		url:                        launch_url
		debug:                      debug_flag
		visible:                    false
		exit_on_last_window_closed: true
		resizable:                  true
		origin:                     origin
		perms:                      perms
		manifest_json:              load_capabilities_manifest_json()
		async_workers:              4
		allow_subframe_origins:     []string{}
		navigation_allowlist:       ['vulpi://app', 'dezapp://localhost', 'http://dezapp.localhost',
			'http://localhost:1420', 'http://127.0.0.1:1420']
		allow_remote_navigation:    false
		allow_insecure_http:        launch_url.starts_with('http://localhost') || launch_url.starts_with('http://127.0.0.1')
		user_data_folder:           app_dir
		app_id:                     'com.taoeffect.dez'
		app_name:                   'Dez'
		assets:                     assets
		min_width:                  600
		min_height:                 400
		drag_drop_enabled:          dez_window_drag_drop_enabled()
		automation:                 automation
		custom_schemes:             ['dezapp', 'asset']
		content_rules_json:         dez_rule_list
		disable_link_preconnect:    true
		disable_webrtc:             true
		navigation_filter:          dez_navigation_filter
	}

	mut backend := runtime.new_webview_backend(cfg)!

	for cmd in dez_all_command_names() {
		backend.grant_capability(capabilities.Capability{
			window:  'main'
			command: cmd
			scopes:  ['*']
		})
	}

	scoped := fs.new_scoped_fs(app_dir)!
	mut logger := log.new_logger(.info)
	ads := adapters.new_adapters(scoped, mut logger, perms, 'main', origin)
	res_dir_str := resource_dir() or { '' }
	c_dir_str := cache_dir() or { '' }
	h_dir_str := home_dir() or { '' }
	ads.set_root_config(fs.RootConfig{
		app_id:         'com.taoeffect.dez'
		app_dir:        app_dir
		app_data_dir:   app_dir
		app_config_dir: app_dir
		app_cache_dir:  c_dir_str
		resource_dir:   res_dir_str
		home_dir:       h_dir_str
		temp_dir:       os.temp_dir()
	})
	backend.register_adapters(ads)!

	register_dez_commands(mut backend)
	setup_notification_activation(mut backend)

	mut proto_reg := webview.default_protocol_registry()
	_ = register_dez_schemes(mut proto_reg)!

	_ = backend.create_window('Dez', 900, 700)!
	proto_reg.mark_scheme_ready('dezapp')

	$if macos {
		if os.getenv('DEZ_START_HIDDEN') != '1' {
			backend.show_window(0) or {}
		}
	}

	backend.on_cleanup(fn () {
		stop_all_runs()
	})

	return backend
}

fn main() {
	mut backend := build_dez_backend() or {
		eprintln('dez: startup failed: ${err}')
		exit(1)
	}
	backend.run() or {
		backend.run_cleanup_hooks()
		stop_all_runs()
		eprintln('dez: runtime error: ${err}')
		exit(1)
	}
	backend.run_cleanup_hooks()
	stop_all_runs()
}
