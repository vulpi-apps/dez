#ifndef DEZ_OPENER_CALLS_H
#define DEZ_OPENER_CALLS_H

#ifdef __APPLE__
#include <CoreFoundation/CoreFoundation.h>
#include <stddef.h>
#include <string.h>

/*
 * Returns 1 if `path` is a macOS file package (bundle) or cannot be checked
 * (fail closed), and 0 only when CoreFoundation confirms it is not a package.
 */
static inline int dez_is_file_package(const char *path) {
	if (path == NULL || path[0] == '\0') {
		return 1;
	}
	CFURLRef url = CFURLCreateFromFileSystemRepresentation(
		NULL,
		(const UInt8 *)path,
		(CFIndex)strlen(path),
		(Boolean)1
	);
	if (url == NULL) {
		return 1;
	}
	CFBooleanRef is_pkg = NULL;
	Boolean ok = CFURLCopyResourcePropertyForKey(url, kCFURLIsPackageKey, &is_pkg, NULL);
	CFRelease(url);
	if (!ok || is_pkg == NULL) {
		return 1;
	}
	int result = CFEqual((CFTypeRef)is_pkg, (CFTypeRef)kCFBooleanTrue) ? 1 : 0;
	CFRelease(is_pkg);
	return result;
}
#else
static inline int dez_is_file_package(const char *path) {
	(void)path;
	return 0;
}
#endif

#endif
