import { createHash } from 'node:crypto';
import { mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { describe, expect, it } from 'vitest';
import { checkShippedFiles, verifyManifestEntries } from './check-shipped-files.js';

describe('scripts/check-shipped-files', () => {
  it('detects tampering, missing files, and unresolved Git LFS pointers', () => {
    const tmp = mkdtempSync(join(tmpdir(), 'dez-shipped-'));
    try {
      const content = Buffer.from('hello-shipped-asset');
      const hash = createHash('sha256').update(content).digest('hex');
      writeFileSync(join(tmp, 'ok.bin'), content);
      writeFileSync(join(tmp, 'bad.bin'), 'tampered');
      writeFileSync(join(tmp, 'ptr.ttf'), 'version https://git-lfs.github.com/spec/v1\noid sha256:0\nsize 10\n');

      const okManifest = join(tmp, 'ok.json');
      writeFileSync(okManifest, JSON.stringify({ files: { 'ok.bin': { size: content.length, sha256: hash } } }));
      const okRes = verifyManifestEntries(tmp, okManifest);
      expect(okRes.checked).toBe(1);
      expect(okRes.failures).toEqual([]);

      const badManifest = join(tmp, 'bad.json');
      writeFileSync(badManifest, JSON.stringify({
        files: {
          'bad.bin': { size: content.length, sha256: hash },
          'ptr.ttf': { size: 10, sha256: hash },
          'missing.bin': { size: 5, sha256: hash }
        }
      }));
      const strictRes = verifyManifestEntries(tmp, badManifest);
      expect(strictRes.failures).toHaveLength(3);

      const devRes = verifyManifestEntries(tmp, badManifest, { allowLfsPointers: true });
      expect(devRes.failures).toHaveLength(2);
    } finally {
      rmSync(tmp, { recursive: true, force: true });
    }
  });

  it('verifies repo fonts and libs manifests (allowing LFS pointers in unpulled checkouts)', () => {
    const res = checkShippedFiles(undefined, { allowLfsPointers: true });
    expect(res.failures).toEqual([]);
    expect(res.checked).toBeGreaterThan(0);
  });
});
