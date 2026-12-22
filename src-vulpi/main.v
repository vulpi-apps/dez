module main

import json2
import os
import vulpi.capabilities
import vulpi.ipc
import vulpi.plugins.adapters
import vulpi.plugins.fs
import vulpi.plugins.idle
import vulpi.plugins.log
import vulpi.runtime
import vulpi.webview

fn embedded_capabilities_json() string {
	return $embed_file('../vulpi.capabilities.json').to_string()
}

fn load_dev_dist_assets() map[string][]u8 {
	mut out := map[string][]u8{}
	$if !prod {
		for candidate in [
			os.join_path(os.dir(os.executable()), 'dist'),
			os.join_path(os.dir(os.executable()), 'resources', 'dist'),
			os.join_path(os.getwd(), 'dist'),
		] {
			if !os.is_dir(candidate) {
				continue
			}
			walk_dist_dir(candidate, '', mut out)
			if out.len > 0 {
				return out
			}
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

pub fn dez_window_drag_drop_enabled() bool {
	$if linux {
		return true
	} $else {
		return false
	}
}

pub fn dez_all_command_names() []string {
	return [
		'window.available_monitors',
		'window.primary_monitor',
		'window.scale_factor',
		'window.inner_size',
		'window.outer_size',
		'window.outer_position',
		'window.set_size',
		'window.set_position',
		'window.maximize',
		'window.is_maximized',
		'window.minimize',
		'window.is_minimized',
		'window.is_focused',
		'window.show',
		'window.focus',
		'window.close',
		'menu.set',
		'menu.popup',
		'menu.set_accelerator',
		'dialog.save',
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
		'home_dir',
		'resource_path',
		'is_window_fullscreen',
		'is_window_visible',
		'gdk_backend',
		'open_devtools',
		'show_notification',
		'user_idle_ms',
		'run_bundled_tool',
		'cancel_bundled_tool',
		'write_bundled_tool_input',
		'open_url',
		'open_path',
		'reveal_path',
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
}

fn register_dez_plugin_adapters(mut backend runtime.WebviewBackend, ads adapters.Adapters) {
	backend.bind_window_adapters(ads)
	mut router := backend.router()
	router.register(adapters.command_window_available_monitors, fn [ads] (msg ipc.Message) !string {
		return ads.handle_window_available_monitors(msg)!
	})
	router.register(adapters.command_window_primary_monitor, fn [ads] (msg ipc.Message) !string {
		return ads.handle_window_primary_monitor(msg)!
	})
	router.register(adapters.command_window_scale_factor, fn [ads] (msg ipc.Message) !string {
		return ads.handle_window_scale_factor(msg)!
	})
	router.register(adapters.command_window_inner_size, fn [ads] (msg ipc.Message) !string {
		return ads.handle_window_inner_size(msg)!
	})
	router.register(adapters.command_window_outer_size, fn [ads] (msg ipc.Message) !string {
		return ads.handle_window_outer_size(msg)!
	})
	router.register(adapters.command_window_outer_position, fn [ads] (msg ipc.Message) !string {
		return ads.handle_window_outer_position(msg)!
	})
	router.register(adapters.command_window_set_size, fn [ads] (msg ipc.Message) !string {
		return ads.handle_window_set_size(msg)!
	})
	router.register(adapters.command_window_set_position, fn [ads] (msg ipc.Message) !string {
		return ads.handle_window_set_position(msg)!
	})
	router.register(adapters.command_window_maximize, fn [ads] (msg ipc.Message) !string {
		return ads.handle_window_maximize(msg)!
	})
	router.register(adapters.command_window_is_maximized, fn [ads] (msg ipc.Message) !string {
		return ads.handle_window_is_maximized(msg)!
	})
	router.register(adapters.command_window_minimize, fn [ads] (msg ipc.Message) !string {
		return ads.handle_window_minimize(msg)!
	})
	router.register(adapters.command_window_is_minimized, fn [ads] (msg ipc.Message) !string {
		return ads.handle_window_is_minimized(msg)!
	})
	router.register(adapters.command_window_is_focused, fn [ads] (msg ipc.Message) !string {
		return ads.handle_window_is_focused(msg)!
	})
	router.register(adapters.command_window_show, fn [ads] (msg ipc.Message) !string {
		return ads.handle_window_show(msg)!
	})
	router.register(adapters.command_window_focus, fn [ads] (msg ipc.Message) !string {
		return ads.handle_window_focus(msg)!
	})
	router.register(adapters.command_window_close, fn [ads] (msg ipc.Message) !string {
		return ads.handle_window_close(msg)!
	})
	router.register(adapters.command_menu_set, fn [ads] (msg ipc.Message) !string {
		return ads.handle_menu_set(msg)!
	})
	router.register(adapters.command_menu_popup, fn [ads] (msg ipc.Message) !string {
		return ads.handle_menu_popup(msg)!
	})
	router.register(adapters.command_menu_set_accelerator, fn [ads] (msg ipc.Message) !string {
		return ads.handle_menu_set_accelerator(msg)!
	})
	router.register(adapters.command_dialog_save, fn [ads] (msg ipc.Message) !string {
		raw := ads.handle_dialog_save(msg)!
		if doc := json2.decode[json2.Any](raw) {
			m := doc.as_map()
			cancelled := if c := m['cancelled'] { c.bool() } else { false }
			if !cancelled {
				if p := m['path'] {
					record_picked_target(p.str())
				}
			}
		}
		return raw
	})
}

fn build_dez_backend() !&runtime.WebviewBackend {
	app_dir := get_app_dir(.app)!
	if res := resource_dir() {
		set_resource_dir(res)
	}

	mut launch_url := 'vulpi://app/index.html'
	mut dev_origin := ''
	mut automation := false
	mut debug_flag := false
	$if !prod {
		dev_url := os.getenv('DEZ_DEV_URL')
		vulpi_dev := os.getenv('VULPI_DEV_URL')
		raw_dev := if dev_url.len > 0 { dev_url } else { vulpi_dev }
		if raw_dev.len > 0 {
			launch_url = raw_dev
			if raw_dev.starts_with('http://') || raw_dev.starts_with('https://') {
				dev_origin = raw_dev.all_before('/index.html').trim_right('/')
			}
		}
		automation = os.getenv('DEZ_AUTOMATION') == '1' || os.getenv('VULPI_AUTOMATION') == '1'
		debug_flag = os.getenv('DEZ_DEBUG') == '1' || raw_dev.len > 0
	}

	origin := if dev_origin.len > 0 { dev_origin } else { 'vulpi://app' }

	mut assets := vulpi_embedded_assets()
	if assets.len == 0 && launch_url.starts_with('vulpi://') {
		assets = load_dev_dist_assets()
	}

	manifest_json := embedded_capabilities_json()
	manifest := capabilities.load_manifest_json(manifest_json)!
	perms := manifest.to_permission_set_with_options(capabilities.PermissionSetOptions{
		include_dev_origins: dev_origin.len > 0
		active_dev_origin:   dev_origin
	})
	mut nav_allow := ['vulpi://app', 'dezapp://localhost', 'http://dezapp.localhost']
	if dev_origin.len > 0 && dev_origin == 'http://localhost:1420' {
		nav_allow << dev_origin
	}

	cfg := runtime.WebviewBackendConfig{
		window_name:                'main'
		url:                        launch_url
		dev_url:                    if dev_origin.len > 0 { launch_url } else { '' }
		debug:                      debug_flag
		visible:                    false
		exit_on_last_window_closed: true
		resizable:                  true
		origin:                     origin
		perms:                      perms
		manifest_json:              manifest_json
		async_workers:              4
		allow_subframe_origins:     []string{}
		navigation_allowlist:       nav_allow
		allow_remote_navigation:    false
		allow_insecure_http:        dev_origin == 'http://localhost:1420'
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
		content_rules_schemes:      ['dezapp']
		content_rules_identifier:   'dez-app-frames'
		disable_link_preconnect:    true
		disable_webrtc:             true
		navigation_filter:          dez_navigation_filter
		allow_devtools_release:     true
		bridge_main_frame_only:     true
		strict_guards:              false
	}

	mut backend := runtime.new_webview_backend(cfg)!

	scoped := fs.new_scoped_fs(app_dir)!
	mut logger := log.new_logger(.info)
	ads := adapters.new_adapters(scoped, mut logger, backend.capabilities(), 'main',
		origin)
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
	register_dez_plugin_adapters(mut backend, ads)

	mut asset_origins := ['vulpi://app']
	if dev_origin.len > 0 {
		asset_origins << dev_origin
	}
	backend.asset_registry().set_config(webview.AssetRegistryConfig{
		allowed_origins: asset_origins
	})

	register_dez_commands(mut backend)
	setup_notification_activation(mut backend)
	$if linux {
		idle.start()
	}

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
