import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { describe, expect, it } from 'vitest';
import { buildCodesignCalls } from './build-macos-app.js';

describe('scripts/build-macos-app', () => {
  it('signs inside-out without --deep and applies DenoEntitlements.plist only to dez-deno', () => {
    const tmp = mkdtempSync(join(tmpdir(), 'dez-macos-sign-'));
    try {
      const app = join(tmp, 'Dez.app');
      const macos = join(app, 'Contents', 'MacOS');
      const skiaDir = join(app, 'Contents', 'Resources', 'libs', 'skia-canvas', 'lib');
      mkdirSync(macos, { recursive: true });
      mkdirSync(skiaDir, { recursive: true });

      const skia = join(skiaDir, 'skia.node');
      const ffmpeg = join(macos, 'dez-ffmpeg');
      const ffprobe = join(macos, 'dez-ffprobe');
      const deno = join(macos, 'dez-deno');
      const mainBin = join(macos, 'dez');
      const entitlements = join(tmp, 'DenoEntitlements.plist');

      for (const f of [skia, ffmpeg, ffprobe, deno, mainBin, entitlements]) {
        writeFileSync(f, 'stub');
      }

      const calls = buildCodesignCalls(app, {
        executableName: 'dez',
        identifier: 'com.taoeffect.dez',
        signingIdentity: '-',
        externalBins: [
          'src-vulpi/binaries/dez-ffmpeg',
          'src-vulpi/binaries/dez-ffprobe',
          'src-vulpi/binaries/dez-deno'
        ],
        denoEntitlementsPath: entitlements
      });

      expect(calls).toHaveLength(6);
      // 1. skia.node signed first without entitlements or --deep
      expect(calls[0]).not.toContain('--deep');
      expect(calls[0]).not.toContain('--entitlements');
      expect(calls[0][calls[0].length - 1]).toBe(skia);
      // 2. ffmpeg and ffprobe signed without entitlements
      expect(calls[1]).not.toContain('--entitlements');
      expect(calls[1][calls[1].length - 1]).toBe(ffmpeg);
      expect(calls[2]).not.toContain('--entitlements');
      expect(calls[2][calls[2].length - 1]).toBe(ffprobe);
      // 3. dez-deno gets DenoEntitlements.plist
      expect(calls[3]).toContain('--entitlements');
      expect(calls[3]).toContain(entitlements);
      expect(calls[3][calls[3].length - 1]).toBe(deno);
      // 4. main binary and .app bundle signed last without --deep or entitlements
      expect(calls[4]).not.toContain('--entitlements');
      expect(calls[4][calls[4].length - 1]).toBe(mainBin);
      expect(calls[5]).not.toContain('--deep');
      expect(calls[5]).not.toContain('--entitlements');
      expect(calls[5]).toContain('com.taoeffect.dez');
      expect(calls[5][calls[5].length - 1]).toBe(app);
    } finally {
      rmSync(tmp, { recursive: true, force: true });
    }
  });
});
