module main

fn test_notification_channel_routing_tracks_multiple_ids() {
	mut st := NotificationState{}
	st.mu.@lock()
	st.pending_channels['notify-1'] = true
	st.pending_channels['notify-2'] = true
	st.latest_channel = 'notify-2'
	st.mu.unlock()

	// Closing notify-2 drops only notify-2; clicking notify-1 still resolves notify-1
	forget_notification_channel(mut st, 'notify-2')
	assert resolve_notification_channel(mut st, 'notify-1') == 'notify-1'
	assert resolve_notification_channel(mut st, 'notify-1') == ''
}
