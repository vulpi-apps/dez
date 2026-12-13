module main

import os

fn test_manifest_validators_and_verification() {
	assert is_valid_sha256_hex('e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855')
	assert !is_valid_sha256_hex('short')
	assert !is_valid_sha256_hex('z'.repeat(64))

	assert is_safe_manifest_rel_path('three/three.min.js')
	assert !is_safe_manifest_rel_path('/etc/passwd')
	assert !is_safe_manifest_rel_path('../secret')

	tmp := os.join_path(os.temp_dir(), 'dez_manifest_test_${os.getpid()}')
	os.rmdir_all(tmp) or {}
	os.mkdir_all(tmp)!
	defer { os.rmdir_all(tmp) or {} }

	data := 'hello-manifest'.bytes()
	digest := sha256_hex(data)
	os.write_file_array(os.join_path(tmp, 'ok.txt'), data)!
	os.write_file_array(os.join_path(tmp, 'bad.txt'), 'tampered'.bytes())!
	os.write_file(os.join_path(tmp, 'lfs.ttf'), '${git_lfs_pointer_prefix}oid sha256:0000\nsize 123\n')!

	manifest_ok := '{"files":[{"path":"ok.txt","sha256":"${digest}","size":${data.len}}]}'
	mpath_ok := os.join_path(tmp, 'manifest_ok.json')
	os.write_file(mpath_ok, manifest_ok)!
	rep_ok := verify_manifest_dir(mpath_ok, tmp, true)!
	assert rep_ok.checked == 1
	assert rep_ok.failures.len == 0

	manifest_bad := '{"files":{"bad.txt":{"sha256":"${digest}","size":${data.len}},"missing.txt":{"sha256":"${digest}"},"lfs.ttf":{"sha256":"${digest}","size":123}}}'
	mpath_bad := os.join_path(tmp, 'manifest_bad.json')
	os.write_file(mpath_bad, manifest_bad)!
	rep_bad := verify_manifest_dir(mpath_bad, tmp, true)!
	assert rep_bad.skipped_lfs == 1
	assert rep_bad.failures.len == 2
}

fn test_bundled_libs_and_fonts_manifests() {
	src_vulpi_dir := os.dir(@FILE)
	libs_manifest := os.join_path(src_vulpi_dir, 'libs', 'manifest.json')
	if os.is_file(libs_manifest) {
		rep := verify_manifest_dir(libs_manifest, os.join_path(src_vulpi_dir, 'libs'), true)!
		assert rep.failures.len == 0, 'libs manifest failures: ${rep.failures}'
	}
	fonts_manifest := os.join_path(src_vulpi_dir, 'fonts', 'manifest.json')
	if os.is_file(fonts_manifest) {
		rep := verify_manifest_dir(fonts_manifest, os.join_path(src_vulpi_dir, 'fonts'), true)!
		assert rep.failures.len == 0, 'fonts manifest failures: ${rep.failures}'
	}
}
