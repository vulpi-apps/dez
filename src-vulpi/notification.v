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
	mu               &sync.Mutex = sync.new_mutex()
	activated_wired  bool
	pending_channels map[string]bool
	latest_channel   string
}

const g_notify_state = &NotificationState{}

fn resolve_notification_channel(mut st NotificationState, event_id string) string {
	st.mu.@lock()
	defer {
		st.mu.unlock()
	}
	if event_id.len > 0 && st.pending_channels[event_id] {
		st.pending_channels.delete(event_id)
		if st.latest_channel == event_id {
			st.latest_channel = ''
		}
		return event_id
	}
	if st.latest_channel.len > 0 {
		cid := st.latest_channel
		st.latest_channel = ''
		st.pending_channels.delete(cid)
		return cid
	}
	return ''
}

fn forget_notification_channel(mut st NotificationState, event_id string) {
	if event_id.len == 0 {
		return
	}
	st.mu.@lock()
	defer {
		st.mu.unlock()
	}
	st.pending_channels.delete(event_id)
	if st.latest_channel == event_id {
		st.latest_channel = ''
	}
}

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
		cid := resolve_notification_channel(mut nst, ev.id)
		if cid.len > 0 {
			bp.emit_channel_data(0, cid, '{"kind":"activated"}') or {}
			bp.emit_channel_end(0, cid, '{}') or {}
		}
	})
	webview.on_notification_closed(fn (ev webview.NotificationClosedEvent) {
		mut nst := unsafe { g_notify_state }
		forget_notification_channel(mut nst, ev.id)
	})
}

pub fn dez_show_notification(mut b runtime.WebviewBackend, input NotificationInput) ! {
	setup_notification_activation(mut b)
	opts := webview.NotificationOptions{
		id:    input.channel_id
		title: input.title
		body:  input.body
	}
	if input.channel_id.len > 0 {
		mut st := unsafe { g_notify_state }
		st.mu.@lock()
		st.pending_channels[input.channel_id] = true
		st.latest_channel = input.channel_id
		st.mu.unlock()
	}
	_ := webview.show_notification(opts) or {
		mut st := unsafe { g_notify_state }
		forget_notification_channel(mut st, input.channel_id)
		return err
	}
}
