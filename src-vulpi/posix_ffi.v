module main

$if !windows {
	#include <errno.h>
	#include <fcntl.h>
	#include <signal.h>
	#include <string.h>
	#include <sys/stat.h>
	#include <sys/wait.h>
	#include <unistd.h>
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
	$if !windows {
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
	return error('Unsupported OS')
}

fn posix_stat(path string) !PosixStat {
	$if !windows {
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
	return error('Unsupported OS')
}
