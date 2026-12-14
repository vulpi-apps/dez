import { spawnSync } from 'node:child_process';
import {
  copyFileSync,
  cpSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  rmdirSync,
  rmSync,
  statSync,
  writeFileSync
} from 'node:fs';
import { tmpdir } from 'node:os';
import { basename, dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

// Makes the macOS DMG from the Dez.app that `vulpi bundle --format app`
// wrote, with dmgbuild and the files of src-vulpi/dmg/.
//
// Why: Apple has not notarized Dez, so macOS blocks the app of a downloaded
// DMG ("Not Opened", with no Open button). macOS 27 has one way past this
// with no Terminal and no administrator password: when the user opens a
// script document from a disk image, macOS asks "File Not Opened" with the
// checkbox "Don't warn me when opening applications on this disk image" and
// an Open Anyway button. After that, a Dez that the user drags out of the
// image opens with no warning. So the DMG holds "Allow Dez" (a compiled
// script with only comments), and its window background shows the steps.
// README.txt in the DMG tells the other ways.
//
// dmgbuild writes the Finder window layout (.DS_Store) itself without needing
// an interactive Finder session on CI. dmgbuild is Python: it runs in its own
// venv with the hash-pinned wheels of scripts/dmgbuild-requirements.txt.
//
// https://github.com/dmgbuild/dmgbuild
// https://support.apple.com/guide/mac-help/open-a-mac-app-from-an-unknown-developer-mh40616/mac

const root = join(dirname(fileURLToPath(import.meta.url)), '..');
const vulpiConfigPath = join(root, 'vulpi.config.json');
const vulpiDir = join(root, 'src-vulpi');
const dmgFiles = join(vulpiDir, 'dmg');
const requirementsFile = join(root, 'scripts', 'dmgbuild-requirements.txt');
const venvDir = join(root, 'node_modules', '.cache', 'dez-dmgbuild');
const venvStamp = join(venvDir, 'dez-stamp.txt');
// The oldest Python that the pinned dmgbuild, ds-store, and mac-alias take.
const minimumPython = [3, 11];
const supportedArchs = new Set(['aarch64', 'x86_64', 'universal']);

function fail(message) {
  console.error(`build-macos-dmg: ${message}`);
  process.exit(1);
}

function run(command, args, options = {}) {
  return spawnSync(command, args, { encoding: 'utf8', ...options });
}

function runOrFail(what, command, args) {
  const result = run(command, args, { stdio: ['ignore', 'pipe', 'pipe'] });
  if (result.error || result.status !== 0) {
    fail(`${what} failed.\n${result.error?.message || ''}${result.stdout || ''}${result.stderr || ''}`);
  }
  return result;
}

function normalizeArch(raw) {
  if (!raw) return null;
  const lower = String(raw).trim().toLowerCase();
  if (lower === 'arm64' || lower === 'aarch64') return 'aarch64';
  if (lower === 'x64' || lower === 'x86_64' || lower === 'amd64') return 'x86_64';
  if (lower === 'universal') return 'universal';
  return lower;
}

function parseArgs(argv) {
  const opts = {
    arch: null,
    app: null,
    output: null
  };
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    if (arg === '--arch' && i + 1 < argv.length) {
      opts.arch = argv[++i];
    } else if (arg.startsWith('--arch=')) {
      opts.arch = arg.slice('--arch='.length);
    } else if (arg === '--app' && i + 1 < argv.length) {
      opts.app = argv[++i];
    } else if (arg.startsWith('--app=')) {
      opts.app = arg.slice('--app='.length);
    } else if (arg === '--output' && i + 1 < argv.length) {
      opts.output = argv[++i];
    } else if (arg.startsWith('--output=')) {
      opts.output = arg.slice('--output='.length);
    } else if (arg === '--help' || arg === '-h') {
      console.log('Usage: node scripts/build-macos-dmg.js [--arch aarch64|x86_64|universal] [--app <path/to/Dez.app>] [--output <path/to/out.dmg>]');
      process.exit(0);
    } else {
      fail(`unknown argument: ${arg}`);
    }
  }
  return opts;
}

function loadVulpiConfig() {
  if (!existsSync(vulpiConfigPath)) {
    fail(`missing canonical config: ${vulpiConfigPath}`);
  }
  let config;
  try {
    config = JSON.parse(readFileSync(vulpiConfigPath, 'utf8'));
  } catch (error) {
    fail(`failed to parse ${vulpiConfigPath}: ${error.message}`);
  }
  const rawName = String(config.name || '').trim();
  const productName = String(config.window?.title || (rawName ? rawName[0].toUpperCase() + rawName.slice(1) : '')).trim();
  const version = String(config.version || '').trim();
  const identifier = String(config.bundle?.bundle_id || config.app_id || '').trim();
  if (!rawName || !productName) {
    fail(`${vulpiConfigPath} must define "name" (and optionally "window.title").`);
  }
  if (!version) {
    fail(`${vulpiConfigPath} must define "version".`);
  }
  if (!identifier) {
    fail(`${vulpiConfigPath} must define "bundle.bundle_id" or "app_id".`);
  }
  return {
    raw: config,
    executableName: rawName,
    productName,
    version,
    identifier,
    icnsPath: resolve(root, config.bundle?.icns || 'src-vulpi/icons/icon.icns'),
    entitlementsPath: config.bundle?.entitlements ? resolve(root, config.bundle.entitlements) : null,
    assetsCarPath: config.bundle?.assets_car ? resolve(root, config.bundle.assets_car) : null,
    signingIdentity: (process.env.APPLE_SIGNING_IDENTITY || config.bundle?.codesign_identity || '-').trim(),
    externalBins: Array.isArray(config.bundle?.external_bins) ? config.bundle.external_bins : [],
    resources: config.resources && typeof config.resources === 'object' && !Array.isArray(config.resources)
      ? config.resources
      : {},
    configuredArch: normalizeArch(config.bundle?.architecture)
  };
}

function resolveAppBundle(explicitApp, productName) {
  if (explicitApp) {
    const resolved = resolve(root, explicitApp);
    if (!existsSync(resolved)) {
      fail(`specified --app bundle does not exist: ${resolved}`);
    }
    return resolved;
  }
  const candidates = [
    join(root, 'target', 'bundle', `${productName}.app`),
    join(root, 'target', 'package', `${productName}.app`),
    join(root, 'target', 'release', 'bundle', 'macos', `${productName}.app`)
  ];
  for (const candidate of candidates) {
    if (existsSync(candidate)) {
      return candidate;
    }
  }
  fail(
    `${productName}.app is missing (checked: ${candidates.join(', ')}). ` +
    'Build it first with `npm run build:macos:app` (or `vulpi build --profile release && vulpi bundle --format app`).'
  );
}

// Merges custom Info.plist keys from src-vulpi/Info.plist (such as
// CFBundleIconName=Dez for macOS 26 Assets.car icons) into the bundle's
// Contents/Info.plist when not already present.
function mergeCustomInfoPlist(app) {
  const customPlist = join(vulpiDir, 'Info.plist');
  const bundlePlist = join(app, 'Contents', 'Info.plist');
  if (!existsSync(customPlist) || !existsSync(bundlePlist)) {
    return false;
  }
  const customJsonRes = run('plutil', ['-convert', 'json', '-o', '-', customPlist]);
  const bundleJsonRes = run('plutil', ['-convert', 'json', '-o', '-', bundlePlist]);
  if (customJsonRes.status !== 0 || bundleJsonRes.status !== 0) {
    return false;
  }
  const customKeys = JSON.parse(customJsonRes.stdout || '{}');
  const bundleKeys = JSON.parse(bundleJsonRes.stdout || '{}');
  let changed = false;
  for (const [key, value] of Object.entries(customKeys)) {
    if (bundleKeys[key] === value) continue;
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

// Ensures declared resources and Assets.car exist in Contents/Resources and
// returns true if any files were added or updated.
function ensureBundleResources(app, cfg) {
  let modified = false;
  const resourcesDir = join(app, 'Contents', 'Resources');
  mkdirSync(resourcesDir, { recursive: true });

  if (cfg.assetsCarPath && existsSync(cfg.assetsCarPath)) {
    const destCar = join(resourcesDir, basename(cfg.assetsCarPath));
    if (!existsSync(destCar)) {
      copyFileSync(cfg.assetsCarPath, destCar);
      modified = true;
    }
  }

  for (const [srcRel, destRel] of Object.entries(cfg.resources)) {
    const srcAbs = resolve(root, srcRel);
    const destAbs = join(resourcesDir, destRel);
    if (!existsSync(srcAbs)) {
      fail(`declared resource is missing: ${srcRel} (${srcAbs})`);
    }
    if (!existsSync(destAbs)) {
      mkdirSync(dirname(destAbs), { recursive: true });
      cpSync(srcAbs, destAbs, { recursive: true });
      modified = true;
    }
  }
  return modified;
}

function validateAppBundle(app, cfg) {
  const contentsDir = join(app, 'Contents');
  const macosDir = join(contentsDir, 'MacOS');
  const resourcesDir = join(contentsDir, 'Resources');
  const infoPlist = join(contentsDir, 'Info.plist');
  const mainBin = join(macosDir, cfg.executableName);

  if (!existsSync(mainBin) || !statSync(mainBin).isFile() || statSync(mainBin).size === 0) {
    fail(`${app} is missing its main executable: ${mainBin}`);
  }
  if (!existsSync(infoPlist) || !statSync(infoPlist).isFile()) {
    fail(`${app} is missing Contents/Info.plist`);
  }
  const plistJsonRes = runOrFail('plutil validate Info.plist', 'plutil', ['-convert', 'json', '-o', '-', infoPlist]);
  const plistData = JSON.parse(plistJsonRes.stdout || '{}');
  if (plistData.CFBundleIdentifier !== cfg.identifier) {
    fail(
      `${infoPlist} has CFBundleIdentifier="${plistData.CFBundleIdentifier || ''}", ` +
      `expected "${cfg.identifier}" (from vulpi.config.json).`
    );
  }
  if (!existsSync(resourcesDir) || readdirSync(resourcesDir).length === 0) {
    fail(`${app} has an empty or missing Contents/Resources directory.`);
  }
  const iconName = basename(cfg.icnsPath);
  if (!existsSync(join(resourcesDir, iconName))) {
    fail(`${app} is missing its app icon in Contents/Resources/${iconName}`);
  }
  if (cfg.assetsCarPath && existsSync(cfg.assetsCarPath)) {
    const carDest = join(resourcesDir, basename(cfg.assetsCarPath));
    if (!existsSync(carDest)) {
      fail(`${app} is missing compiled asset catalog Contents/Resources/${basename(cfg.assetsCarPath)}`);
    }
  }
  for (const binRel of cfg.externalBins) {
    const binBase = basename(binRel);
    const macosEntries = readdirSync(macosDir);
    const hasSidecar = macosEntries.some(
      (entry) => entry === binBase || entry.startsWith(`${binBase}-`)
    );
    if (!hasSidecar) {
      fail(
        `${app} is missing required sidecar binary "${binBase}" in Contents/MacOS/. ` +
        'Run `node scripts/fetch-programs.js --target <triple>` before bundling.'
      );
    }
  }
}

function signAppBundle(app, cfg) {
  if (!cfg.signingIdentity) {
    fail('no signing identity configured (set bundle.codesign_identity in vulpi.config.json or APPLE_SIGNING_IDENTITY).');
  }
  if (cfg.entitlementsPath && !existsSync(cfg.entitlementsPath)) {
    fail(`configured entitlements file is missing: ${cfg.entitlementsPath}`);
  }
  const args = ['--force', '--deep', '--options', 'runtime', '--sign', cfg.signingIdentity];
  if (cfg.entitlementsPath) {
    args.push('--entitlements', cfg.entitlementsPath);
  }
  args.push(app);
  runOrFail(`codesign (${cfg.signingIdentity})`, 'codesign', args);
}

// Gives what is wrong with the signature of `app`, or null.
//
// An unsigned build leaves only the ad-hoc signature that the linker puts on
// the binary: it names the binary, not the bundle, and it seals no resources.
// macOS then calls the downloaded app "damaged", with no way to open it.
// `bundle.codesign_identity` "-" in vulpi.config.json signs the whole bundle
// ad hoc, with the hardened runtime and src-vulpi/Entitlements.plist.
function signatureProblem(app, identifier) {
  const verify = run('codesign', ['--verify', '--deep', '--strict', app]);
  if (verify.error || verify.status !== 0) {
    return `codesign --verify --deep --strict refuses it.\n${verify.error?.message || verify.stderr}`;
  }
  // codesign -d writes its facts to stderr.
  const facts = run('codesign', ['-dv', '--verbose=4', app]).stderr || '';
  const lines = facts.split('\n');
  const problems = [];
  if (!lines.includes(`Identifier=${identifier}`)) problems.push(`its identifier is not ${identifier}`);
  if (!lines.some((line) => line.startsWith('Sealed Resources '))) problems.push('it seals no resources');
  if (!lines.some((line) => line.startsWith('Info.plist entries='))) problems.push('its Info.plist is not bound');
  if (problems.length === 0) return null;
  return `it has only the linker's signature (${problems.join(', ')}), and macOS would call it damaged. Ensure bundle.codesign_identity "-" is set in vulpi.config.json.\n${facts}`;
}

// dmgbuild copies the app into the image, and a Finder flag that it sets on
// the bundle is an xattr that `--strict` refuses. So the app in the DMG gets
// the same check as the built app.
//
// macOS 27 deprecates hdiutil for `diskutil image`. The build needs Xcode 26,
// so the Mac is macOS 15.6 or newer, which has `diskutil image`. Before macOS
// 27.2, `diskutil image attach` waits on a GUI prompt for an image with a
// license agreement; this DMG has none. An eject of the mount point ejects
// the whole image, but leaves the empty folder.
function appInDmgProblem(dmg, appName, identifier) {
  const mountPoint = mkdtempSync(join(tmpdir(), 'dez-dmg-check-'));
  const attach = run('diskutil', ['image', 'attach', '--readOnly', '--nobrowse', '--mountPoint', mountPoint, dmg]);
  if (attach.error || attach.status !== 0) {
    rmdirSync(mountPoint);
    return `diskutil image attach could not attach it.\n${attach.error?.message || attach.stderr}`;
  }
  const problem = signatureProblem(join(mountPoint, appName), identifier);
  const eject = run('diskutil', ['eject', mountPoint]);
  if (eject.error || eject.status !== 0) {
    console.error(`build-macos-dmg: diskutil could not eject ${mountPoint}; eject it by hand.\n${eject.error?.message || eject.stderr}`);
  } else {
    rmdirSync(mountPoint);
  }
  return problem;
}

// Gives the dmgbuild program of the venv, and makes the venv when it is
// missing or when the requirements or the Python changed since it was made.
function dmgbuildProgram() {
  if (!existsSync(requirementsFile)) {
    fail(`missing dmgbuild requirements file: ${requirementsFile}`);
  }
  // One JSON line: sys.version can hold a newline (the python3 of macOS puts
  // its compiler on a second line).
  const probe = run('python3', ['-c', 'import json, sys; print(json.dumps([sys.version_info[0], sys.version_info[1], sys.version, sys.executable]))']);
  if (probe.error || probe.status !== 0) {
    fail(`could not run python3. dmgbuild needs Python ${minimumPython.join('.')} or newer.\n${probe.error?.message || probe.stderr || ''}`);
  }
  const [major, minor, version, executable] = JSON.parse(probe.stdout);
  if (major < minimumPython[0] || (major === minimumPython[0] && minor < minimumPython[1])) {
    fail(`dmgbuild needs Python ${minimumPython.join('.')} or newer, and python3 (${executable}) is ${major}.${minor}. Install a newer Python (for example \`brew install python\`) and put it first in PATH.`);
  }

  const program = join(venvDir, 'bin', 'dmgbuild');
  const stamp = `${readFileSync(requirementsFile, 'utf8')}\n${version}\n${executable}\n`;
  if (existsSync(program) && existsSync(venvStamp) && readFileSync(venvStamp, 'utf8') === stamp) {
    return program;
  }

  rmSync(venvDir, { recursive: true, force: true });
  mkdirSync(dirname(venvDir), { recursive: true });
  runOrFail('python3 -m venv', 'python3', ['-m', 'venv', venvDir]);
  runOrFail('the install of dmgbuild', join(venvDir, 'bin', 'python'), [
    '-m', 'pip', 'install',
    '--quiet', '--disable-pip-version-check', '--no-input',
    '--only-binary', ':all:', '--require-hashes',
    '-r', requirementsFile
  ]);
  writeFileSync(venvStamp, stamp);
  return program;
}

// Draws background.svg into background.png and background@2x.png, which
// dmgbuild joins into one HiDPI TIFF. sips draws an SVG at the size of the
// width and height attributes of its <svg> element, so the 2x copy doubles
// both and keeps the viewBox.
function drawBackground(stage) {
  const svgFile = join(dmgFiles, 'background.svg');
  const svg = readFileSync(svgFile, 'utf8');
  const sizePattern = /(<svg\b[^>]*?\swidth=")(\d+)("\s+height=")(\d+)"/;
  if (!sizePattern.test(svg)) {
    fail(`${svgFile} needs width and height attributes, in that order, on its <svg> element.`);
  }
  const svg2x = svg.replace(sizePattern, (_, before, width, between, height) => `${before}${width * 2}${between}${height * 2}"`);
  const svg2xFile = join(stage, 'background@2x.svg');
  writeFileSync(svg2xFile, svg2x);

  runOrFail('sips (background.png)', 'sips', ['-s', 'format', 'png', svgFile, '--out', join(stage, 'background.png')]);
  runOrFail('sips (background@2x.png)', 'sips', ['-s', 'format', 'png', svg2xFile, '--out', join(stage, 'background@2x.png')]);
  rmSync(svg2xFile);
}

// AppKit from JXA: NSWorkspace writes the icon in every size, as a resource
// fork and a Finder flag. It sends no Apple event, so macOS asks for no
// permission.
const setIconScript = `
ObjC.import('AppKit');
function run(argv) {
  const image = $.NSImage.alloc.initWithContentsOfFile(argv[0]);
  if (image.isNil()) return 'no image';
  return $.NSWorkspace.sharedWorkspace.setIconForFileOptions(image, argv[1], 0) ? 'ok' : 'failed';
}`;

// Gives "Allow Dez" the key of allow-icon.svg as its icon, so that it does not
// look like a text file. dmgbuild copies the files with ditto, which keeps
// the icon.
function setAllowIcon(stage, file) {
  const png = join(stage, 'allow-icon.png');
  runOrFail('sips (allow-icon.png)', 'sips', ['-s', 'format', 'png', join(dmgFiles, 'allow-icon.svg'), '--out', png]);
  const result = runOrFail('osascript (the icon of Allow Dez)', 'osascript', ['-l', 'JavaScript', '-e', setIconScript, png, file]);
  if (result.stdout.trim() !== 'ok') {
    fail(`NSWorkspace could not set the icon of ${file}: ${result.stdout.trim()}`);
  }
}

function validateDmgAssets(cfg) {
  const requiredFiles = [
    join(dmgFiles, 'background.svg'),
    join(dmgFiles, 'Allow Dez.applescript'),
    join(dmgFiles, 'allow-icon.svg'),
    join(dmgFiles, 'README.txt'),
    join(dmgFiles, 'settings.py'),
    cfg.icnsPath
  ];
  for (const file of requiredFiles) {
    if (!existsSync(file)) {
      fail(`required DMG asset is missing: ${file}`);
    }
  }
}

if (process.platform !== 'darwin') {
  fail('the macOS DMG can only be made on macOS.');
}

const cliOpts = parseArgs(process.argv.slice(2));
const cfg = loadVulpiConfig();
const arch = normalizeArch(cliOpts.arch) || cfg.configuredArch || normalizeArch(process.arch);
if (!supportedArchs.has(arch)) {
  fail(`unsupported macOS architecture "${arch}"; expected one of: ${[...supportedArchs].join(', ')}`);
}

validateDmgAssets(cfg);
const app = resolveAppBundle(cliOpts.app, cfg.productName);
const output = cliOpts.output
  ? resolve(root, cliOpts.output)
  : join(root, 'target', 'package', `${cfg.productName}_${cfg.version}_${arch}.dmg`);

const plistUpdated = mergeCustomInfoPlist(app);
const resourcesUpdated = ensureBundleResources(app, cfg);
validateAppBundle(app, cfg);

if (plistUpdated || resourcesUpdated || signatureProblem(app, cfg.identifier)) {
  signAppBundle(app, cfg);
}

const builtAppProblem = signatureProblem(app, cfg.identifier);
if (builtAppProblem) {
  fail(`${app}: ${builtAppProblem}`);
}
const dmgbuild = dmgbuildProgram();

const stage = mkdtempSync(join(tmpdir(), 'dez-dmg-'));
// fail() exits the process, so the stage folder goes in an exit handler.
process.on('exit', () => rmSync(stage, { recursive: true, force: true }));
// Node runs no 'exit' handler when a signal stops it. With a listener, Ctrl-C
// stops only the program that runs (dmgbuild, codesign), and the script then
// fails and cleans up.
for (const [signal, code] of [['SIGINT', 130], ['SIGTERM', 143]]) {
  process.on(signal, () => process.exit(code));
}

drawBackground(stage);
// A compiled script, not the .applescript text: a code editor can take
// .applescript files, and then macOS asks no question.
const allowFile = join(stage, 'Allow Dez.scpt');
runOrFail('osacompile', 'osacompile', ['-o', allowFile, join(dmgFiles, 'Allow Dez.applescript')]);
setAllowIcon(stage, allowFile);
copyFileSync(join(dmgFiles, 'README.txt'), join(stage, 'README.txt'));

mkdirSync(dirname(output), { recursive: true });
rmSync(output, { force: true });
const result = spawnSync(dmgbuild, [
  '-s', join(dmgFiles, 'settings.py'),
  '-D', `app=${app}`,
  '-D', `stage=${stage}`,
  '-D', `volume_icon=${cfg.icnsPath}`,
  cfg.productName,
  output
], { stdio: 'inherit' });

if (result.error || result.status !== 0 || !existsSync(output)) {
  fail(`dmgbuild did not make the DMG (its output is above).${result.error ? `\n${result.error.message}` : ''}`);
}

const dmgProblem = appInDmgProblem(output, `${cfg.productName}.app`, cfg.identifier);
if (dmgProblem) {
  rmSync(output, { force: true });
  fail(`the ${cfg.productName}.app in the DMG: ${dmgProblem}`);
}

console.log(`build-macos-dmg: wrote ${output}`);
