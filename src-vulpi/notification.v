module main

import sync
import vulpi.runtime
import vulpi.webview

pub struct NotificationInput {
pub:
	title      string
	body       string
	channel_id string
}

@[heap]
struct NotificationState {
mut:
	mu                 &sync.Mutex = sync.new_mutex()
	activated_wired    bool
	pending_channel_id string
}

const g_notify_state = &NotificationState{}

pub fn setup_notification_activation(mut b runtime.WebviewBackend) {
	mut st := unsafe { g_notify_state }
	st.mu.@lock()
	already := st.activated_wired
	if !already {
		st.activated_wired = true
	}
	st.mu.unlock()
	if already {
		return
	}
	mut bp := &b
	webview.on_notification_activated(fn [mut bp] (ev webview.NotificationActivatedEvent) {
		bp.show_window(0) or {}
		bp.focus_window(0) or {}
		payload := '{"id":${json_quote(ev.id)},"action":${json_quote(ev.action)},"activationToken":${json_quote(ev.activation_token)}}'
		bp.emit_event(0, 'notification:activated', payload) or {}

		mut nst := unsafe { g_notify_state }
		nst.mu.@lock()
		cid := nst.pending_channel_id
		nst.pending_channel_id = ''
		nst.mu.unlock()
		if cid.len > 0 {
			bp.emit_channel_data(0, cid, '{"kind":"activated"}') or {}
			bp.emit_channel_end(0, cid, '{}') or {}
		}
	})
}

pub fn dez_show_notification(mut b runtime.WebviewBackend, input NotificationInput) ! {
	setup_notification_activation(mut b)
	opts := webview.NotificationOptions{
		title: input.title
		body:  input.body
	}
	if input.channel_id.len > 0 {
		mut st := unsafe { g_notify_state }
		st.mu.@lock()
		st.pending_channel_id = input.channel_id
		st.mu.unlock()
	}
	_ := webview.show_notification(opts)!
}
