module main

import os

fn test_manifest_validators_and_verification() {
	assert is_valid_sha256_hex('e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855')
	assert !is_valid_sha256_hex('short')
	assert !is_valid_sha256_hex('z'.repeat(64))

	assert is_safe_manifest_rel_path('three/three.min.js')
	assert !is_safe_manifest_rel_path('/etc/passwd')
	assert !is_safe_manifest_rel_path('../secret')

	assert is_git_lfs_pointer('${git_lfs_pointer_prefix}\noid sha256:0000\nsize 123\n'.bytes())
	assert is_git_lfs_pointer('${git_lfs_pointer_prefix}\r\noid sha256:0000\r\nsize 123\r\n'.bytes())
	assert !is_git_lfs_pointer('not a pointer'.bytes())

	tmp := os.join_path(os.temp_dir(), 'dez_manifest_test_${os.getpid()}')
	os.rmdir_all(tmp) or {}
	os.mkdir_all(tmp)!
	defer { os.rmdir_all(tmp) or {} }

	data := 'hello-manifest'.bytes()
	digest := sha256_hex(data)
	os.write_file_array(os.join_path(tmp, 'ok.txt'), data)!
	os.write_file_array(os.join_path(tmp, 'bad.txt'), 'tampered'.bytes())!
	os.write_file(os.join_path(tmp, 'lfs.ttf'), '${git_lfs_pointer_prefix}\noid sha256:0000\nsize 123\n')!

	// Standard "files" array manifest
	manifest_ok := '{"files":[{"path":"ok.txt","sha256":"${digest}","size":${data.len}}]}'
	mpath_ok := os.join_path(tmp, 'manifest_ok.json')
	os.write_file(mpath_ok, manifest_ok)!
	rep_ok := verify_manifest_dir(mpath_ok, tmp, false)!
	assert rep_ok.checked == 1
	assert rep_ok.skipped_lfs == 0
	assert rep_ok.failures.len == 0

	// Nested "fonts" object manifest (matches src-vulpi/fonts/manifest.json)
	manifest_fonts := '{"fonts":{"ok.txt":{"family":"Test","size":${data.len},"sha256":"${digest}"}}}'
	mpath_fonts := os.join_path(tmp, 'manifest_fonts.json')
	os.write_file(mpath_fonts, manifest_fonts)!
	rep_fonts := verify_manifest_dir(mpath_fonts, tmp, false)!
	assert rep_fonts.checked == 1
	assert rep_fonts.failures.len == 0

	// Negative tests (strict mode: skip_lfs_pointers = false):
	// corrupted hash/size, missing file, and unresolved Git LFS pointer must all fail closed.
	manifest_bad := '{"files":{"bad.txt":{"sha256":"${digest}","size":${data.len}},"missing.txt":{"sha256":"${digest}"},"lfs.ttf":{"sha256":"${digest}","size":123}}}'
	mpath_bad := os.join_path(tmp, 'manifest_bad.json')
	os.write_file(mpath_bad, manifest_bad)!
	rep_strict := verify_manifest_dir(mpath_bad, tmp, false)!
	assert rep_strict.checked == 0
	assert rep_strict.skipped_lfs == 0
	assert rep_strict.failures.len == 3
	assert rep_strict.failures.any(it.contains('bad.txt'))
	assert rep_strict.failures.any(it.contains('missing.txt') && it.contains('missing file'))
	assert rep_strict.failures.any(it.contains('lfs.ttf') && it.contains('Git LFS pointer'))

	// Explicit corrupted hash with matching byte length
	same_len_bad := 'X'.repeat(data.len)
	os.write_file(os.join_path(tmp, 'corrupt_hash.txt'), same_len_bad)!
	mpath_corrupt := os.join_path(tmp, 'manifest_corrupt.json')
	os.write_file(mpath_corrupt, '{"files":{"corrupt_hash.txt":{"sha256":"${digest}","size":${data.len}}}}')!
	rep_corrupt := verify_manifest_dir(mpath_corrupt, tmp, false)!
	assert rep_corrupt.checked == 0
	assert rep_corrupt.failures.len == 1
	assert rep_corrupt.failures[0].contains('sha256 mismatch')

	// Non-strict dev mode skips LFS pointers while still failing bad/missing files
	rep_dev := verify_manifest_dir(mpath_bad, tmp, true)!
	assert rep_dev.skipped_lfs == 1
	assert rep_dev.failures.len == 2

	// Empty manifests must fail closed (never silently pass with 0 entries)
	for empty_json in ['{}', '{"files":[]}', '{"files":{}}', '{"fonts":{}}'] {
		mut rejected := false
		parse_manifest_entries(empty_json) or { rejected = true }
		assert rejected, 'expected empty manifest to be rejected: ${empty_json}'
	}

	// Missing required manifests in verify_all_resource_manifests must fail closed
	empty_res := os.join_path(tmp, 'empty_res')
	os.mkdir_all(empty_res)!
	rep_missing := verify_all_resource_manifests(empty_res, false)!
	assert rep_missing.failures.len == 2
	assert rep_missing.failures.any(it.contains('fonts/manifest.json'))
	assert rep_missing.failures.any(it.contains('libs/manifest.json'))
}

fn test_bundled_libs_and_fonts_manifests() {
	src_vulpi_dir := os.dir(@FILE)
	libs_manifest := os.join_path(src_vulpi_dir, 'libs', 'manifest.json')
	assert os.is_file(libs_manifest), 'required libs/manifest.json is missing'
	rep_libs := verify_manifest_dir(libs_manifest, os.join_path(src_vulpi_dir, 'libs'), false)!
	assert rep_libs.failures.len == 0, 'libs manifest failures: ${rep_libs.failures}'
	assert rep_libs.checked > 0, 'libs manifest checked zero entries'

	fonts_manifest := os.join_path(src_vulpi_dir, 'fonts', 'manifest.json')
	assert os.is_file(fonts_manifest), 'required fonts/manifest.json is missing'
	rep_fonts := verify_manifest_dir(fonts_manifest, os.join_path(src_vulpi_dir, 'fonts'), false)!
	assert rep_fonts.failures.len == 0, 'fonts manifest failures: ${rep_fonts.failures}'
	assert rep_fonts.checked > 0, 'fonts manifest checked zero entries'
	assert rep_fonts.skipped_lfs == 0, 'fonts manifest must not skip LFS pointers in strict verification'

	// Full aggregate verification
	rep_all := verify_all_resource_manifests(src_vulpi_dir, false)!
	assert rep_all.failures.len == 0, 'resource manifest failures: ${rep_all.failures}'
	assert rep_all.checked == rep_libs.checked + rep_fonts.checked
	assert rep_all.checked > 0
}
