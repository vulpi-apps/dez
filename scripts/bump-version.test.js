import { describe, expect, it } from 'vitest';
import { bumpedFiles, parseArgs, versionMismatches } from './bump-version.js';

const json = data => `${JSON.stringify(data, null, 2)}\n`;

// Short copies of the six version files, all at `version`.
function versionFiles(version) {
  return {
    'package.json': json({ name: 'dez', version }),
    'package-lock.json': json({ name: 'dez', version, packages: { '': { name: 'dez', version } } }),
    'vulpi.config.json': json({ name: 'dez', version }),
    'vulpi.capabilities.json': json({ name: 'Dez', version }),
    'v.mod': `Module {\n\tname: 'dez'\n\tversion: '${version}'\n}\n`,
    'src-vulpi/commands.v': `module main\npub const dez_app_version = '${version}'\n`
  };
}

describe('versionMismatches', () => {
  it('lists every file when the tag is newer than the files, as for v0.12.1', () => {
    expect(versionMismatches('0.12.1', versionFiles('0.12.0'))).toEqual([
      { path: 'package.json', found: ['0.12.0'] },
      { path: 'package-lock.json', found: ['0.12.0', '0.12.0'] },
      { path: 'vulpi.config.json', found: ['0.12.0'] },
      { path: 'vulpi.capabilities.json', found: ['0.12.0'] },
      { path: 'v.mod', found: ['0.12.0'] },
      { path: 'src-vulpi/commands.v', found: ['0.12.0'] }
    ]);
  });

  it('finds one stale field in a file whose other field matches', () => {
    const files = versionFiles('0.12.1');
    files['package-lock.json'] = json({ version: '0.12.1', packages: { '': { version: '0.12.0' } } });
    expect(versionMismatches('0.12.1', files)).toEqual([
      { path: 'package-lock.json', found: ['0.12.1', '0.12.0'] }
    ]);
  });

  it('reports a file with no version line, which a bump refuses to update', () => {
    const files = versionFiles('0.12.1');
    files['v.mod'] = "Module {\n\tname: 'dez'\n}\n";
    expect(versionMismatches('0.12.1', files)).toEqual([
      { path: 'v.mod', found: [undefined] }
    ]);
    expect(() => bumpedFiles('0.12.2', files)).toThrow(/Could not update v\.mod/);
  });
});

describe('bumpedFiles', () => {
  it('updates every file so that the check passes, and keeps other v.mod fields intact', () => {
    const files = { ...versionFiles('0.12.0'), ...bumpedFiles('0.12.1', versionFiles('0.12.0')) };
    expect(versionMismatches('0.12.1', files)).toEqual([]);
    expect(files['v.mod']).toContain("name: 'dez'");
  });
});

describe('parseArgs', () => {
  it('takes --check before or after the version, so a check never writes', () => {
    expect(parseArgs(['--check', 'v0.6.1'])).toEqual({ check: true, version: '0.6.1' });
    expect(parseArgs(['0.6.1', '--check'])).toEqual({ check: true, version: '0.6.1' });
    expect(parseArgs(['0.6.1'])).toEqual({ check: false, version: '0.6.1' });
  });

  it('refuses anything but one valid version and the flag', () => {
    expect(() => parseArgs(['--check'])).toThrow('Expected one version, got: (none)');
    expect(() => parseArgs(['0.6.1', '0.6.2'])).toThrow('Expected one version, got: 0.6.1 0.6.2');
    expect(() => parseArgs(['0.6.1', '--chek'])).toThrow('Expected one version, got: 0.6.1 --chek');
    expect(() => parseArgs(['0.6'])).toThrow('Invalid version: 0.6');
  });
});
