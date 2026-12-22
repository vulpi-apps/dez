import { spawnSync } from 'node:child_process';
import {
  chmodSync,
  copyFileSync,
  cpSync,
  existsSync,
  mkdirSync,
  readdirSync,
  readFileSync,
  statSync
} from 'node:fs';
import { basename, dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

// Finalizes and signs Dez.app on macOS with inside-out codesigning, applying
// src-vulpi/DenoEntitlements.plist ONLY to dez-deno (never to the whole
// bundle, main binary, or ffmpeg/ffprobe).

const root = resolve(dirname(fileURLToPath(import.meta.url)), '..');
const vulpiConfigPath = join(root, 'vulpi.config.json');
const vulpiDir = join(root, 'src-vulpi');

function fail(message) {
  console.error(`build-macos-app: ${message}`);
  process.exit(1);
}

function runOrFail(what, command, args) {
  const result = spawnSync(command, args, { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] });
  if (result.error || result.status !== 0) {
    fail(`${what} failed.\n${result.error?.message || ''}${result.stdout || ''}${result.stderr || ''}`);
  }
  return result;
}

export function loadMacosConfig(repoRoot = root) {
  const cfgPath = join(repoRoot, 'vulpi.config.json');
  const config = JSON.parse(readFileSync(cfgPath, 'utf8'));
  const rawName = String(config.name || '').trim();
  const productName = String(config.window?.title || (rawName ? rawName[0].toUpperCase() + rawName.slice(1) : '')).trim();
  const identifier = String(config.bundle?.bundle_id || config.app_id || '').trim();
  const resourcesObj = config.bundle?.resources && typeof config.bundle.resources === 'object' && !Array.isArray(config.bundle.resources)
    ? config.bundle.resources
    : (config.resources && typeof config.resources === 'object' && !Array.isArray(config.resources) ? config.resources : {});
  const binEntitlements = config.bundle?.external_bin_entitlements && typeof config.bundle.external_bin_entitlements === 'object'
    ? config.bundle.external_bin_entitlements
    : {};
  const denoEntitlementsRel = binEntitlements['dez-deno'] || 'src-vulpi/DenoEntitlements.plist';
  return {
    executableName: rawName,
    productName,
    identifier,
    icnsPath: resolve(repoRoot, config.bundle?.icns || 'src-vulpi/icons/icon.icns'),
    assetsCarPath: config.bundle?.assets_car ? resolve(repoRoot, config.bundle.assets_car) : null,
    signingIdentity: (process.env.APPLE_SIGNING_IDENTITY || config.bundle?.codesign_identity || '-').trim(),
    externalBins: Array.isArray(config.bundle?.external_bins) ? config.bundle.external_bins : [],
    denoEntitlementsPath: resolve(repoRoot, denoEntitlementsRel),
    resources: resourcesObj
  };
}

function resolveAppBundle(explicitApp, productName) {
  if (explicitApp) {
    const resolved = resolve(root, explicitApp);
    if (!existsSync(resolved)) fail(`specified --app bundle does not exist: ${resolved}`);
    return resolved;
  }
  for (const cand of [
    join(root, 'target', 'bundle', `${productName}.app`),
    join(root, 'target', 'package', `${productName}.app`)
  ]) {
    if (existsSync(cand)) return cand;
  }
  fail(`${productName}.app not found. Run \`npx vulpi bundle --format app\` first.`);
}

export function mergeCustomInfoPlist(app) {
  const customPlist = join(vulpiDir, 'Info.plist');
  const bundlePlist = join(app, 'Contents', 'Info.plist');
  if (!existsSync(customPlist) || !existsSync(bundlePlist)) return false;
  const customJson = JSON.parse(runOrFail('plutil read custom Info.plist', 'plutil', ['-convert', 'json', '-o', '-', customPlist]).stdout || '{}');
  const bundleJson = JSON.parse(runOrFail('plutil read bundle Info.plist', 'plutil', ['-convert', 'json', '-o', '-', bundlePlist]).stdout || '{}');
  let changed = false;
  for (const [key, value] of Object.entries(customJson)) {
    if (bundleJson[key] === value) continue;
    if (typeof value === 'string') {
      runOrFail(`plutil set ${key}`, 'plutil', ['-replace', key, '-string', value, bundlePlist]);
      changed = true;
    } else if (typeof value === 'boolean') {
      runOrFail(`plutil set ${key}`, 'plutil', ['-replace', key, '-bool', value ? 'true' : 'false', bundlePlist]);
      changed = true;
    }
  }
  return changed;
}

export function stageBundleResourcesAndSidecars(app, cfg) {
  const contentsDir = join(app, 'Contents');
  const macosDir = join(contentsDir, 'MacOS');
  const resourcesDir = join(contentsDir, 'Resources');
  mkdirSync(macosDir, { recursive: true });
  mkdirSync(resourcesDir, { recursive: true });

  if (cfg.assetsCarPath && existsSync(cfg.assetsCarPath)) {
    copyFileSync(cfg.assetsCarPath, join(resourcesDir, basename(cfg.assetsCarPath)));
  }

  for (const [srcRel, dstRel] of Object.entries(cfg.resources)) {
    const srcAbs = resolve(root, srcRel);
    const dstAbs = join(resourcesDir, dstRel);
    if (!existsSync(srcAbs)) {
      fail(`declared resource missing: ${srcRel}`);
    }
    mkdirSync(dirname(dstAbs), { recursive: true });
    cpSync(srcAbs, dstAbs, { recursive: true, force: true });
  }

  for (const binRel of cfg.externalBins) {
    const binBase = basename(binRel);
    const dst = join(macosDir, binBase);
    if (!existsSync(dst)) {
      const tripleCand = resolve(root, `${binRel}-aarch64-apple-darwin`);
      const plainCand = resolve(root, binRel);
      const src = existsSync(plainCand) ? plainCand : tripleCand;
      if (!existsSync(src)) {
        fail(`missing sidecar binary for macOS: ${binRel}`);
      }
      copyFileSync(src, dst);
    }
    chmodSync(dst, 0o755);
  }
}

function walkMachoNestedFiles(dir, out = []) {
  if (!existsSync(dir)) return out;
  for (const entry of readdirSync(dir)) {
    const full = join(dir, entry);
    const st = statSync(full);
    if (st.isDirectory()) {
      walkMachoNestedFiles(full, out);
    } else if (st.isFile() && /\.(dylib|so|node)$/i.test(entry)) {
      out.push(full);
    }
  }
  return out;
}

export function buildCodesignCalls(app, cfg) {
  const calls = [];
  const baseFlags = ['--force', '--options', 'runtime', '--sign', cfg.signingIdentity];
  if (cfg.signingIdentity !== '-') {
    baseFlags.push('--timestamp');
  }

  // 1. Inside-out: native libraries and .node modules inside Resources/
  const nestedLibs = walkMachoNestedFiles(join(app, 'Contents', 'Resources'));
  nestedLibs.sort();
  for (const lib of nestedLibs) {
    calls.push([...baseFlags, lib]);
  }

  // 2. Sidecar binaries inside Contents/MacOS/ (DenoEntitlements.plist ONLY on dez-deno)
  const macosDir = join(app, 'Contents', 'MacOS');
  for (const binRel of cfg.externalBins) {
    const binName = basename(binRel);
    const binPath = join(macosDir, binName);
    if (!existsSync(binPath)) continue;
    if (binName === 'dez-deno') {
      if (!existsSync(cfg.denoEntitlementsPath)) {
        fail(`missing Deno entitlements plist: ${cfg.denoEntitlementsPath}`);
      }
      calls.push([...baseFlags, '--entitlements', cfg.denoEntitlementsPath, binPath]);
    } else {
      calls.push([...baseFlags, binPath]);
    }
  }

  // 3. Main executable and top-level .app bundle (no --deep, no bundle-wide entitlements)
  const mainBin = join(macosDir, cfg.executableName);
  if (existsSync(mainBin)) {
    calls.push([...baseFlags, mainBin]);
  }
  calls.push([...baseFlags, '--identifier', cfg.identifier, app]);
  return calls;
}

export function signMacosAppInsideOut(app, cfg) {
  for (const args of buildCodesignCalls(app, cfg)) {
    runOrFail(`codesign ${basename(args[args.length - 1])}`, 'codesign', args);
  }
  runOrFail('codesign --verify', 'codesign', ['--verify', '--deep', '--strict', app]);
}

function main() {
  if (process.platform !== 'darwin') {
    fail('macOS app finalization requires macOS.');
  }
  let explicitApp = null;
  const argv = process.argv.slice(2);
  for (let i = 0; i < argv.length; i++) {
    if (argv[i] === '--app' && i + 1 < argv.length) explicitApp = argv[++i];
    else if (argv[i].startsWith('--app=')) explicitApp = argv[i].slice('--app='.length);
  }
  const cfg = loadMacosConfig();
  const app = resolveAppBundle(explicitApp, cfg.productName);
  mergeCustomInfoPlist(app);
  stageBundleResourcesAndSidecars(app, cfg);
  signMacosAppInsideOut(app, cfg);
  console.log(`build-macos-app: finalized and signed ${app}`);
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  main();
}
