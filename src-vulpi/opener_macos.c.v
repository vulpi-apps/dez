module main

#flag darwin -framework CoreFoundation
#include "opener_calls.h"

fn C.dez_is_file_package(path &char) int

fn macos_is_file_package(path string) bool {
	$if macos {
		if path.len == 0 || path.contains('\0') {
			return true
		}
		return C.dez_is_file_package(&char(path.str)) != 0
	}
	return false
}
