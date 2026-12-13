module main

import vulpi.plugins.idle

pub fn dez_user_idle_ms() !u64 {
	return idle.user_idle_ms() or { return error('Idle time is unavailable.') }
}
