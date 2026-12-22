import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { describe, expect, it } from 'vitest';
import {
  checkPinnedVersions,
  loadVulpiPin,
  parseTargetOption,
  parseVModVersion,
  resolveVulpiModuleDir
} from './vulpi.js';

describe('scripts/vulpi', () => {
  it('pins 0.22.1 and valid V compiler revisions in scripts/vulpi-pin.json', () => {
    const pin = loadVulpiPin();
    expect(pin.vulpiVersion).toBe('0.22.1');
    expect(pin.vulpiTag).toBe('v0.22.1');
    expect(pin.vCompiler.rev).toMatch(/^[0-9a-f]{40}$/);
    expect(pin.vCompiler.vcRev).toMatch(/^[0-9a-f]{40}$/);
  });

  it('parses module version cleanly from v.mod', () => {
    expect(parseVModVersion("Module {\n  name: 'vulpi'\n  version: '0.22.1'\n}\n")).toBe('0.22.1');
    expect(parseVModVersion('Module { name: "vulpi" }')).toBeNull();
  });

  it('extracts --target flags', () => {
    expect(parseTargetOption(['build', '--target', 'linux-x86_64'])).toBe('linux-x86_64');
    expect(parseTargetOption(['bundle', '--target=darwin-arm64'])).toBe('darwin-arm64');
    expect(parseTargetOption(['check', '.'])).toBeNull();
  });

  it('rejects @vulpi-apps/cli or V module version mismatches', () => {
    const tmp = mkdtempSync(join(tmpdir(), 'dez-vulpi-pin-'));
    try {
      mkdirSync(join(tmp, 'scripts'), { recursive: true });
      mkdirSync(join(tmp, 'node_modules', '@vulpi-apps', 'cli'), { recursive: true });
      mkdirSync(join(tmp, 'vmods', 'vulpi'), { recursive: true });
      writeFileSync(
        join(tmp, 'scripts', 'vulpi-pin.json'),
        JSON.stringify({ vulpiVersion: '0.22.1', vulpiTag: 'v0.22.1', vulpiModuleRepo: 'https://example.com/v.git' })
      );
      writeFileSync(join(tmp, 'node_modules', '@vulpi-apps', 'cli', 'package.json'), JSON.stringify({ version: '0.22.1' }));
      writeFileSync(join(tmp, 'vmods', 'vulpi', 'v.mod'), "Module {\n  name: 'vulpi'\n  version: '0.22.1'\n}\n");

      const env = { VMODULES: join(tmp, 'vmods') };
      expect(resolveVulpiModuleDir(env, tmp)).toBe(join(tmp, 'vmods', 'vulpi'));
      const ok = checkPinnedVersions({ repoRoot: tmp, env, home: tmp });
      expect(ok.vulpiVersion).toBe('0.22.1');

      writeFileSync(join(tmp, 'vmods', 'vulpi', 'v.mod'), "Module {\n  name: 'vulpi'\n  version: '0.21.0'\n}\n");
      expect(() => checkPinnedVersions({ repoRoot: tmp, env, home: tmp })).toThrow(/module version mismatch/);

      writeFileSync(join(tmp, 'node_modules', '@vulpi-apps', 'cli', 'package.json'), JSON.stringify({ version: '0.20.1' }));
      expect(() => checkPinnedVersions({ repoRoot: tmp, env, home: tmp })).toThrow(/@vulpi-apps\/cli version mismatch/);
    } finally {
      rmSync(tmp, { recursive: true, force: true });
    }
  });
});
