module main

$if windows {
	#include <windows.h>

	fn C.GetFileAttributesExW(lpFileName &u16, fInfoLevelId int, lpFileInformation voidptr) int
	fn C.CreateFileW(lpFileName &u16, dwDesiredAccess u32, dwShareMode u32, lpSecurityAttributes voidptr, dwCreationDisposition u32, dwFlagsAndAttributes u32, hTemplateFile voidptr) voidptr
	fn C.GetFileInformationByHandle(hFile voidptr, lpFileInformation voidptr) int
	fn C.CloseHandle(hObject voidptr) int
	fn C.GetLastError() u32
	fn C.MoveFileExW(lpExistingFileName &u16, lpNewFileName &u16, dwFlags u32) int
} $else {
	#include <errno.h>
	#include <fcntl.h>
	#include <signal.h>
	#include <string.h>
	#include <sys/stat.h>
	#include <sys/wait.h>
	#include <unistd.h>
}

const win32_file_attribute_directory = u32(0x00000010)
const win32_file_attribute_reparse_point = u32(0x00000400)
const win32_get_file_ex_info_standard = int(0)
const win32_error_file_not_found = u32(2)
const win32_error_path_not_found = u32(3)
const win32_error_invalid_name = u32(123)
const win32_file_share_all = u32(0x00000007)
const win32_open_existing = u32(3)
const win32_file_flag_backup_semantics = u32(0x02000000)
const win32_movefile_replace_existing = u32(0x00000001)
const win32_movefile_copy_allowed = u32(0x00000002)
const win32_movefile_write_through = u32(0x00000008)
const win32_filetime_epoch_diff = u64(116444736000000000)
const win32_filetime_ticks_per_sec = u64(10000000)

struct Win32FileTime {
	low_date_time  u32
	high_date_time u32
}

struct Win32FileAttributeData {
mut:
	file_attributes u32
	creation_time   Win32FileTime
	last_access     Win32FileTime
	last_write      Win32FileTime
	file_size_high  u32
	file_size_low   u32
}

struct Win32ByHandleFileInfo {
mut:
	file_attributes u32
	creation_time   Win32FileTime
	last_access     Win32FileTime
	last_write      Win32FileTime
	volume_serial   u32
	file_size_high  u32
	file_size_low   u32
	number_of_links u32
	file_index_high u32
	file_index_low  u32
}

fn win32_filetime_to_unix_secs(ft Win32FileTime) u64 {
	ticks := (u64(ft.high_date_time) << 32) | u64(ft.low_date_time)
	if ticks <= win32_filetime_epoch_diff {
		return u64(0)
	}
	return (ticks - win32_filetime_epoch_diff) / win32_filetime_ticks_per_sec
}

fn win32_is_missing_error(code u32) bool {
	return code == win32_error_file_not_found || code == win32_error_path_not_found
		|| code == win32_error_invalid_name
}

fn win32_normalize_path(path string) string {
	return path.replace('/', '\\')
}

fn win32_lstat(path string) !PosixStat {
	$if windows {
		if path.len == 0 {
			return PosixStat{
				exists: false
			}
		}
		norm := win32_normalize_path(path)
		wpath := norm.to_wide()
		defer {
			unsafe { free(wpath) }
		}
		mut fad := Win32FileAttributeData{}
		ok := C.GetFileAttributesExW(wpath, win32_get_file_ex_info_standard, voidptr(&fad))
		if ok == 0 {
			code := C.GetLastError()
			if win32_is_missing_error(code) {
				return PosixStat{
					exists: false
				}
			}
			return error('Failed to stat path (win32 error ${code})')
		}
		is_lnk := (fad.file_attributes & win32_file_attribute_reparse_point) != 0
		is_dir := (fad.file_attributes & win32_file_attribute_directory) != 0
		is_reg := !is_dir && !is_lnk
		size := (u64(fad.file_size_high) << 32) | u64(fad.file_size_low)
		mtime := win32_filetime_to_unix_secs(fad.last_write)
		return PosixStat{
			exists: true
			is_reg: is_reg
			is_dir: is_dir
			is_lnk: is_lnk
			size:   size
			mtime:  mtime
		}
	}
	return error('win32_lstat is only available on Windows')
}

fn win32_stat(path string) !PosixStat {
	$if windows {
		lst := win32_lstat(path)!
		if !lst.exists || !lst.is_lnk {
			return lst
		}
		norm := win32_normalize_path(path)
		wpath := norm.to_wide()
		defer {
			unsafe { free(wpath) }
		}
		handle := C.CreateFileW(wpath, u32(0), win32_file_share_all, unsafe { nil }, win32_open_existing,
			win32_file_flag_backup_semantics, unsafe { nil })
		invalid_handle := unsafe { voidptr(isize(-1)) }
		if handle == invalid_handle || handle == unsafe { nil } {
			code := C.GetLastError()
			if win32_is_missing_error(code) {
				return PosixStat{
					exists: false
				}
			}
			return error('Failed to open path for stat (win32 error ${code})')
		}
		defer {
			C.CloseHandle(handle)
		}
		mut info := Win32ByHandleFileInfo{}
		if C.GetFileInformationByHandle(handle, voidptr(&info)) == 0 {
			code := C.GetLastError()
			return error('Failed to query file metadata (win32 error ${code})')
		}
		is_dir := (info.file_attributes & win32_file_attribute_directory) != 0
		is_reg := !is_dir
		size := (u64(info.file_size_high) << 32) | u64(info.file_size_low)
		mtime := win32_filetime_to_unix_secs(info.last_write)
		return PosixStat{
			exists: true
			is_reg: is_reg
			is_dir: is_dir
			is_lnk: false
			size:   size
			mtime:  mtime
		}
	}
	return error('win32_stat is only available on Windows')
}

fn win32_replace_file(src string, dst string) ! {
	$if windows {
		wsrc := win32_normalize_path(src).to_wide()
		wdst := win32_normalize_path(dst).to_wide()
		defer {
			unsafe { free(wsrc) }
			unsafe { free(wdst) }
		}
		flags := win32_movefile_replace_existing | win32_movefile_copy_allowed | win32_movefile_write_through
		if C.MoveFileExW(wsrc, wdst, flags) == 0 {
			code := C.GetLastError()
			return error('Failed to move file (win32 error ${code})')
		}
		return
	}
	return error('win32_replace_file is only available on Windows')
}

$if !windows {
	struct C.stat {
		st_mode  u32
		st_size  i64
		st_mtime i64
	}

	fn C.open(pathname &char, flags int, mode int) int
	fn C.close(fd int) int
	fn C.read(fd int, buf voidptr, count uint) int
	fn C.write(fd int, buf voidptr, count uint) int
	fn C.fstat(fd int, buf &C.stat) int
	fn C.lstat(pathname &char, buf &C.stat) int
	fn C.stat(pathname &char, buf &C.stat) int
	fn C.chmod(pathname &char, mode u32) int
	fn C.fchmod(fd int, mode u32) int
	fn C.fsync(fd int) int
	fn C.mkdir(pathname &char, mode u32) int
	fn C.rename(oldpath &char, newpath &char) int
	fn C.unlink(pathname &char) int
	fn C.kill(pid int, sig int) int
	fn C.killpg(pgrp int, sig int) int
	fn C.waitpid(pid int, status &int, options int) int
	fn C.getpid() int
	fn C.strerror(errnum int) &char
	fn C.S_ISREG(mode u32) bool
	fn C.S_ISDIR(mode u32) bool
	fn C.S_ISLNK(mode u32) bool
}

fn posix_errno() int {
	$if !windows {
		return C.errno
	}
	return 0
}

fn posix_err_msg(prefix string, errnum int) string {
	$if !windows {
		cstr := C.strerror(errnum)
		if cstr != unsafe { nil } {
			return '${prefix}: ${unsafe { cstring_to_vstring(cstr) }}'
		}
	}
	return '${prefix} (errno ${errnum})'
}

struct PosixStat {
	exists bool
	is_reg bool
	is_dir bool
	is_lnk bool
	size   u64
	mtime  u64
}

fn posix_lstat(path string) !PosixStat {
	$if windows {
		return win32_lstat(path)
	} $else {
		mut st := C.stat{}
		rc := C.lstat(&char(path.str), &st)
		if rc != 0 {
			err := posix_errno()
			if err == C.ENOENT {
				return PosixStat{
					exists: false
				}
			}
			return error(posix_err_msg('Failed to stat path', err))
		}
		mtime := if st.st_mtime > 0 { u64(st.st_mtime) } else { u64(0) }
		size := if st.st_size > 0 { u64(st.st_size) } else { u64(0) }
		return PosixStat{
			exists: true
			is_reg: C.S_ISREG(st.st_mode)
			is_dir: C.S_ISDIR(st.st_mode)
			is_lnk: C.S_ISLNK(st.st_mode)
			size:   size
			mtime:  mtime
		}
	}
}

fn posix_stat(path string) !PosixStat {
	$if windows {
		return win32_stat(path)
	} $else {
		mut st := C.stat{}
		rc := C.stat(&char(path.str), &st)
		if rc != 0 {
			err := posix_errno()
			if err == C.ENOENT {
				return PosixStat{
					exists: false
				}
			}
			return error(posix_err_msg('Failed to stat path', err))
		}
		mtime := if st.st_mtime > 0 { u64(st.st_mtime) } else { u64(0) }
		size := if st.st_size > 0 { u64(st.st_size) } else { u64(0) }
		return PosixStat{
			exists: true
			is_reg: C.S_ISREG(st.st_mode)
			is_dir: C.S_ISDIR(st.st_mode)
			is_lnk: C.S_ISLNK(st.st_mode)
			size:   size
			mtime:  mtime
		}
	}
}
