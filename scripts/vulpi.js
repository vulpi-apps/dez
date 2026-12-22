#!/usr/bin/env node

import { spawnSync } from 'node:child_process';
import { existsSync, readFileSync } from 'node:fs';
import { homedir } from 'node:os';
import { delimiter, dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { hostTriple } from './bundled-programs.js';

const root = resolve(dirname(fileURLToPath(import.meta.url)), '..');
const pinPath = join(root, 'scripts', 'vulpi-pin.json');

export function loadVulpiPin(filePath = pinPath) {
  return JSON.parse(readFileSync(filePath, 'utf8'));
}

export function parseVModVersion(raw) {
  const match = /\bversion\s*:\s*['"]([^'"]+)['"]/.exec(raw);
  return match ? match[1].trim() : null;
}

export function resolveVulpiModuleDir(env = process.env, home = homedir()) {
  const candidates = [];
  if (env.VMODULES) {
    for (const dir of env.VMODULES.split(delimiter)) {
      if (dir.trim()) candidates.push(join(dir.trim(), 'vulpi'));
    }
  }
  candidates.push(join(home, '.vmodules', 'vulpi'));
  for (const cand of candidates) {
    if (existsSync(join(cand, 'v.mod'))) {
      return cand;
    }
  }
  return null;
}

export function checkPinnedVersions({ repoRoot = root, env = process.env, home = homedir(), checkModule = true } = {}) {
  const pin = loadVulpiPin(join(repoRoot, 'scripts', 'vulpi-pin.json'));
  const expected = pin.vulpiVersion;
  const cliPkgPath = join(repoRoot, 'node_modules', '@vulpi-apps', 'cli', 'package.json');
  if (existsSync(cliPkgPath)) {
    const cliPkg = JSON.parse(readFileSync(cliPkgPath, 'utf8'));
    if (cliPkg.version !== expected) {
      throw new Error(
        `@vulpi-apps/cli version mismatch: installed ${cliPkg.version}, expected ${expected} (scripts/vulpi-pin.json).`
      );
    }
  }
  if (checkModule) {
    const modDir = resolveVulpiModuleDir(env, home);
    if (modDir) {
      const vmodVer = parseVModVersion(readFileSync(join(modDir, 'v.mod'), 'utf8'));
      if (vmodVer && vmodVer !== expected) {
        throw new Error(
          `Vulpi V module version mismatch at ${modDir}: found ${vmodVer}, expected ${expected}. ` +
          `Clone ${pin.vulpiModuleRepo} at tag ${pin.vulpiTag} into ~/.vmodules/vulpi.`
        );
      }
    }
  }
  return pin;
}

export function resolveVulpiBinary(repoRoot = root) {
  const ext = process.platform === 'win32' ? '.cmd' : '';
  const localBin = join(repoRoot, 'node_modules', '.bin', `vulpi${ext}`);
  if (existsSync(localBin)) return localBin;
  return 'vulpi';
}

export function parseTargetOption(args) {
  for (let i = 0; i < args.length; i++) {
    if (args[i] === '--target' && i + 1 < args.length) return args[i + 1];
    if (args[i].startsWith('--target=')) return args[i].slice('--target='.length);
  }
  return null;
}

function maybeFetchPrograms(args) {
  const sub = args[0] || '';
  if (!['build', 'dev', 'bundle'].includes(sub)) return;
  if (args.includes('--skip-fetch') || process.env.DEZ_SKIP_FETCH === '1') return;
  const target = parseTargetOption(args) || hostTriple(process.platform, process.arch);
  if (!target) return;
  const res = spawnSync(process.execPath, [join(root, 'scripts', 'fetch-programs.js'), '--target', target], {
    cwd: root,
    stdio: 'inherit'
  });
  if (res.status !== 0) {
    process.exit(res.status ?? 1);
  }
}

function main() {
  const args = process.argv.slice(2);
  const sub = args[0] || '';
  const skipVersionCheck = args.includes('--allow-version-mismatch') || process.env.VULPI_ALLOW_VERSION_MISMATCH === '1';
  if (!skipVersionCheck) {
    checkPinnedVersions({ checkModule: !['--help', '-h', '--version', 'help'].includes(sub) });
  }

  const forwarded = args.filter(a => a !== '--skip-fetch');
  maybeFetchPrograms(forwarded);

  const bin = resolveVulpiBinary(root);
  const env = { ...process.env };
  if (!env.VJOBS) env.VJOBS = '1';

  const result = spawnSync(bin, forwarded, {
    cwd: root,
    env,
    stdio: 'inherit',
    shell: process.platform === 'win32'
  });
  if (result.error) {
    console.error(`vulpi wrapper failed to run "${bin}": ${result.error.message}`);
    process.exit(1);
  }
  process.exit(result.status ?? 1);
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  main();
}
