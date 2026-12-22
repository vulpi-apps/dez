#!/usr/bin/env node

import { createHash } from 'node:crypto';
import { existsSync, readFileSync, statSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const LFS_POINTER_PREFIX = 'version https://git-lfs.github.com/spec/v1';
const root = resolve(dirname(fileURLToPath(import.meta.url)), '..');

function sha256File(path) {
  return createHash('sha256').update(readFileSync(path)).digest('hex');
}

function isGitLfsPointer(path) {
  const st = statSync(path);
  if (st.size === 0 || st.size > 1024) return false;
  const text = readFileSync(path, 'utf8');
  return text.startsWith(LFS_POINTER_PREFIX);
}

export function verifyManifestEntries(baseDir, manifestPath, { allowLfsPointers = false } = {}) {
  const failures = [];
  if (!existsSync(manifestPath)) {
    return { checked: 0, failures: [`Missing manifest: ${manifestPath}`] };
  }
  const doc = JSON.parse(readFileSync(manifestPath, 'utf8'));
  const raw = doc.fonts ?? doc.files;
  const entries = [];
  if (Array.isArray(raw)) {
    for (const item of raw) {
      entries.push([item.path || item.file, item]);
    }
  } else if (raw && typeof raw === 'object') {
    for (const [rel, meta] of Object.entries(raw)) {
      entries.push([meta.path || rel, meta]);
    }
  }
  if (entries.length === 0) {
    return { checked: 0, failures: [`Manifest has zero entries: ${manifestPath}`] };
  }

  let checked = 0;
  for (const [rel, meta] of entries) {
    const full = join(baseDir, rel);
    if (!existsSync(full)) {
      failures.push(`Missing shipped file: ${full}`);
      continue;
    }
    if (isGitLfsPointer(full)) {
      if (!allowLfsPointers) {
        failures.push(`Unresolved Git LFS pointer: ${full}`);
      }
      continue;
    }
    const st = statSync(full);
    if (typeof meta.size === 'number' && st.size !== meta.size) {
      failures.push(`Size mismatch for ${full}: got ${st.size}, want ${meta.size}`);
      continue;
    }
    if (typeof meta.sha256 === 'string' && meta.sha256.length > 0) {
      const actual = sha256File(full);
      if (actual !== meta.sha256.toLowerCase()) {
        failures.push(`SHA-256 mismatch for ${full}: got ${actual}, want ${meta.sha256}`);
        continue;
      }
    }
    checked++;
  }
  return { checked, failures };
}

export function checkShippedFiles(repoRoot = root, { allowLfsPointers = false } = {}) {
  const fontsRes = verifyManifestEntries(
    join(repoRoot, 'src-vulpi', 'fonts'),
    join(repoRoot, 'src-vulpi', 'fonts', 'manifest.json'),
    { allowLfsPointers }
  );
  const libsRes = verifyManifestEntries(
    join(repoRoot, 'src-vulpi', 'libs'),
    join(repoRoot, 'src-vulpi', 'libs', 'manifest.json'),
    { allowLfsPointers }
  );
  return {
    checked: fontsRes.checked + libsRes.checked,
    failures: [...fontsRes.failures, ...libsRes.failures]
  };
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const allowLfs = process.argv.includes('--allow-lfs');
  const res = checkShippedFiles(root, { allowLfsPointers: allowLfs });
  if (res.failures.length > 0) {
    console.error(`check-shipped-files failed (${res.failures.length} issue(s)):`);
    for (const f of res.failures) console.error(`  - ${f}`);
    process.exit(1);
  }
  console.log(`check-shipped-files: OK (${res.checked} files verified).`);
}
