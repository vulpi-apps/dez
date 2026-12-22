#!/usr/bin/env node

// Verifies a packaged Dez release artifact (.deb, .AppImage, .app, .dmg, .zip)
// completely outside the git repository by extracting/mounting it in an isolated
// temporary directory and checking:
//   - artifact exists, is non-empty, and reports SHA-256 checksum
//   - binary executability and native executable magic bytes (ELF / Mach-O / PE)
//   - required sidecars (dez-ffmpeg, dez-ffprobe, dez-deno) on Linux & macOS
//   - macOS Info.plist CFBundleIdentifier / CFBundleShortVersionString + codesign
//   - Debian control metadata (Package / Version / Architecture)
//   - required runtime resources (frontend dist/, fonts + SHA-256 manifest,
//     JS libs + import_map, all built-in apps, icons, LICENSE, ffmpeg/deno notices)
//   - zero unresolved Git LFS pointer files anywhere in the extracted tree

import { createHash } from 'node:crypto';
import { spawnSync } from 'node:child_process';
import {
  chmodSync,
  copyFileSync,
  existsSync,
  lstatSync,
  mkdirSync,
  mkdtempSync,
  openSync,
  readdirSync,
  readFileSync,
  readSync,
  closeSync,
  rmSync,
  statSync
} from 'node:fs';
import { tmpdir } from 'node:os';
import { basename, join, resolve } from 'node:path';

const LFS_POINTER_PREFIX = 'version https://git-lfs.github.com/spec/v1';

const EXPECTED_BUILTIN_APPS = [
  'dez-align',
  'dez-beats',
  'dez-captions',
  'dez-chart',
  'dez-cuts',
  'dez-font-preview',
  'dez-onsets',
  'dez-sync',
  'dez-title'
];

const EXPECTED_LIB_DIRS = [
  'chart.js',
  'dez-media',
  'fft.js',
  'numpy-ts',
  'opentype.js',
  'skia-canvas',
  'three',
  'wanim'
];

const EXPECTED_SIDECARS = ['dez-ffmpeg', 'dez-ffprobe', 'dez-deno'];

function parseArgs(argv) {
  const opts = {
    platform: '',
    format: '',
    artifact: '',
    expectedVersion: '',
    expectedBundleId: 'com.taoeffect.dez',
    expectedArch: '',
    requireSidecars: null
  };
  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i];
    const next = () => {
      if (i + 1 >= argv.length) {
        throw new Error(`Missing value for ${arg}`);
      }
      i += 1;
      return argv[i];
    };
    switch (arg) {
      case '--platform':
        opts.platform = next();
        break;
      case '--format':
        opts.format = next();
        break;
      case '--artifact':
        opts.artifact = next();
        break;
      case '--expected-version':
        opts.expectedVersion = next().replace(/^v/i, '');
        break;
      case '--expected-bundle-id':
        opts.expectedBundleId = next();
        break;
      case '--expected-arch':
        opts.expectedArch = next();
        break;
      case '--require-sidecars':
        opts.requireSidecars = next() === 'true';
        break;
      case '--help':
      case '-h':
        console.log(`Usage: node scripts/verify-packaged-artifacts.mjs \\
  --platform <linux|macos|windows> \\
  --format <deb|appimage|app|dmg|zip> \\
  --artifact <path> \\
  --expected-version <semver> \\
  [--expected-bundle-id com.dez.app] \\
  [--expected-arch <amd64|arm64|x86_64|aarch64>] \\
  [--require-sidecars <true|false>]`);
        process.exit(0);
      default:
        throw new Error(`Unknown argument: ${arg}`);
    }
  }
  if (!opts.platform || !opts.format || !opts.artifact || !opts.expectedVersion) {
    throw new Error('Required arguments: --platform, --format, --artifact, --expected-version');
  }
  if (opts.requireSidecars === null) {
    opts.requireSidecars = opts.platform !== 'windows';
  }
  return opts;
}

function sha256File(filePath) {
  const hash = createHash('sha256');
  const buf = readFileSync(filePath);
  hash.update(buf);
  return hash.digest('hex');
}

function readMagic(filePath, length = 8) {
  const fd = openSync(filePath, 'r');
  try {
    const buf = Buffer.alloc(length);
    const bytesRead = readSync(fd, buf, 0, length, 0);
    return buf.subarray(0, bytesRead);
  } finally {
    closeSync(fd);
  }
}

function runCmd(cmd, args, options = {}) {
  const res = spawnSync(cmd, args, { encoding: 'utf8', ...options });
  if (res.error || res.status !== 0) {
    const detail = [res.error?.message, res.stdout, res.stderr].filter(Boolean).join('\n').trim();
    throw new Error(`Command failed (${cmd} ${args.join(' ')}): ${detail}`);
  }
  return res;
}

function assertFile(failures, filePath, label, minBytes = 1) {
  if (!existsSync(filePath)) {
    failures.push(`Missing ${label}: ${filePath}`);
    return false;
  }
  const st = statSync(filePath);
  if (!st.isFile()) {
    failures.push(`Not a regular file (${label}): ${filePath}`);
    return false;
  }
  if (st.size < minBytes) {
    failures.push(`File too small (${label}): ${filePath} (${st.size} bytes < ${minBytes})`);
    return false;
  }
  return true;
}

function assertExecutable(failures, filePath, label, platform, minBytes = 102400) {
  if (!assertFile(failures, filePath, label, minBytes)) {
    return;
  }
  const st = statSync(filePath);
  if (platform !== 'windows' && (st.mode & 0o111) === 0) {
    failures.push(`Binary not executable (${label}): ${filePath} (mode ${st.mode.toString(8)})`);
  }
  const magic = readMagic(filePath, 4);
  if (platform === 'linux') {
    const isElf = magic.length >= 4 && magic[0] === 0x7f && magic[1] === 0x45 && magic[2] === 0x4c && magic[3] === 0x46;
    if (!isElf) {
      failures.push(`Binary is not an ELF executable (${label}): ${filePath} (magic ${magic.toString('hex')})`);
    }
  } else if (platform === 'macos') {
    const hex = magic.toString('hex');
    const validMachO = new Set(['cffaedfe', 'feedfacf', 'cefaedfe', 'feedface', 'cafebabe', 'bebafeca']);
    if (!validMachO.has(hex)) {
      failures.push(`Binary is not a Mach-O executable (${label}): ${filePath} (magic ${hex})`);
    }
  } else if (platform === 'windows') {
    const isPe = magic.length >= 2 && magic[0] === 0x4d && magic[1] === 0x5a;
    if (!isPe) {
      failures.push(`Binary is not a PE/MZ executable (${label}): ${filePath} (magic ${magic.toString('hex')})`);
    }
  }
}

function scanForLfsPointers(rootDir, failures) {
  let fileCount = 0;
  function walk(dir) {
    for (const entry of readdirSync(dir)) {
      const full = join(dir, entry);
      const st = lstatSync(full);
      if (st.isSymbolicLink()) {
        continue;
      }
      if (st.isDirectory()) {
        walk(full);
      } else if (st.isFile()) {
        fileCount += 1;
        if (st.size > 0 && st.size <= 512) {
          const head = readMagic(full, LFS_POINTER_PREFIX.length).toString('utf8');
          if (head === LFS_POINTER_PREFIX) {
            failures.push(`Unresolved Git LFS pointer found in bundle: ${full}`);
          }
        }
      }
    }
  }
  walk(rootDir);
  return fileCount;
}

function verifyResources(failures, resRoot, distDir, platform) {
  // 1. Frontend dist assets
  assertFile(failures, join(distDir, 'index.html'), 'frontend index.html', 64);
  const assetsDir = join(distDir, 'assets');
  if (!existsSync(assetsDir) || !statSync(assetsDir).isDirectory()) {
    failures.push(`Missing frontend assets directory: ${assetsDir}`);
  } else {
    const entries = readdirSync(assetsDir);
    if (!entries.some(f => f.endsWith('.js'))) {
      failures.push(`No .js bundle found in frontend assets: ${assetsDir}`);
    }
    if (!entries.some(f => f.endsWith('.css'))) {
      failures.push(`No .css bundle found in frontend assets: ${assetsDir}`);
    }
  }

  // 2. Fonts + cryptographic manifest verification
  const fontsDir = join(resRoot, 'fonts');
  const fontsManifestPath = join(fontsDir, 'manifest.json');
  if (assertFile(failures, fontsManifestPath, 'fonts manifest.json', 32)) {
    const manifest = JSON.parse(readFileSync(fontsManifestPath, 'utf8'));
    const fontEntries = Object.entries(manifest.fonts || {});
    if (fontEntries.length === 0) {
      failures.push(`fonts/manifest.json has no font entries: ${fontsManifestPath}`);
    }
    for (const [fontName, meta] of fontEntries) {
      const fontPath = join(fontsDir, fontName);
      if (!assertFile(failures, fontPath, `font ${fontName}`, 1024)) {
        continue;
      }
      const st = statSync(fontPath);
      if (typeof meta.size === 'number' && st.size !== meta.size) {
        failures.push(`Font size mismatch for ${fontName}: got ${st.size}, want ${meta.size}`);
      }
      if (typeof meta.sha256 === 'string' && meta.sha256.length > 0) {
        const actual = sha256File(fontPath);
        if (actual !== meta.sha256.toLowerCase()) {
          failures.push(`Font SHA-256 mismatch for ${fontName}: got ${actual}, want ${meta.sha256}`);
        }
      }
      if (typeof meta.licenseFile === 'string' && meta.licenseFile.length > 0) {
        assertFile(failures, join(fontsDir, meta.licenseFile), `font license ${meta.licenseFile}`, 32);
      }
    }
  }

  // 3. JS libs
  const libsDir = join(resRoot, 'libs');
  assertFile(failures, join(libsDir, 'import_map.json'), 'libs/import_map.json', 16);
  assertFile(failures, join(libsDir, 'manifest.json'), 'libs/manifest.json', 32);
  for (const dirName of EXPECTED_LIB_DIRS) {
    const dirPath = join(libsDir, dirName);
    if (!existsSync(dirPath) || !statSync(dirPath).isDirectory() || readdirSync(dirPath).length === 0) {
      failures.push(`Missing or empty JS library directory: ${dirPath}`);
    }
  }
  if (platform !== 'windows') {
    assertFile(failures, join(libsDir, 'skia-canvas', 'lib', 'skia.node'), 'skia-canvas native skia.node', 102400);
  }

  // 4. Built-in apps
  const appsDir = join(resRoot, 'builtin-apps');
  for (const appName of EXPECTED_BUILTIN_APPS) {
    const appPath = join(appsDir, appName);
    if (!existsSync(appPath) || !statSync(appPath).isDirectory() || readdirSync(appPath).length === 0) {
      failures.push(`Missing or empty built-in app: ${appPath}`);
    }
  }

  // 5. Licenses and third-party notices
  assertFile(failures, join(resRoot, 'LICENSE'), 'top-level LICENSE', 100);
  assertFile(failures, join(resRoot, 'ffmpeg', 'NOTICE.md'), 'ffmpeg/NOTICE.md', 64);
  assertFile(failures, join(resRoot, 'ffmpeg', 'LICENSES.txt'), 'ffmpeg/LICENSES.txt', 1000);
  assertFile(failures, join(resRoot, 'deno', 'NOTICE.md'), 'deno/NOTICE.md', 64);
  assertFile(failures, join(resRoot, 'deno', 'LICENSES.txt'), 'deno/LICENSES.txt', 1000);
}

function verifyMacosApp(failures, appPath, opts) {
  const macosDir = join(appPath, 'Contents', 'MacOS');
  const resDir = join(appPath, 'Contents', 'Resources');
  const plistPath = join(appPath, 'Contents', 'Info.plist');

  assertExecutable(failures, join(macosDir, 'dez'), 'macOS main binary', 'macos', 102400);
  if (opts.requireSidecars) {
    for (const sidecar of EXPECTED_SIDECARS) {
      assertExecutable(failures, join(macosDir, sidecar), `macOS sidecar ${sidecar}`, 'macos', 1024 * 1024);
    }
  }

  // Verify Info.plist bundle ID, version, and executable
  if (assertFile(failures, plistPath, 'macOS Info.plist', 64)) {
    const plist = readFileSync(plistPath, 'utf8');
    const bundleIdPattern = new RegExp(
      `<key>CFBundleIdentifier</key>\\s*<string>${opts.expectedBundleId.replace(/\./g, '\\.')}</string>`
    );
    if (!bundleIdPattern.test(plist)) {
      failures.push(`Info.plist CFBundleIdentifier does not match ${opts.expectedBundleId}`);
    }
    const versionPattern = new RegExp(
      `<key>CFBundleShortVersionString</key>\\s*<string>${opts.expectedVersion.replace(/\./g, '\\.')}</string>`
    );
    if (!versionPattern.test(plist)) {
      failures.push(`Info.plist CFBundleShortVersionString does not match ${opts.expectedVersion}`);
    }
    if (!/<key>CFBundleExecutable<\/key>\s*<string>dez<\/string>/.test(plist)) {
      failures.push('Info.plist CFBundleExecutable is not dez');
    }
  }

  // Verify ICNS icon
  const icnsPath = join(resDir, 'icon.icns');
  if (assertFile(failures, icnsPath, 'macOS icon.icns', 1024)) {
    const magic = readMagic(icnsPath, 4).toString('ascii');
    if (magic !== 'icns') {
      failures.push(`Invalid icon.icns magic: ${magic}`);
    }
  }

  // Verify codesign on macOS host
  if (process.platform === 'darwin') {
    const cs = spawnSync('codesign', ['--verify', '--deep', '--strict', appPath], { encoding: 'utf8' });
    if (cs.error || cs.status !== 0) {
      failures.push(`codesign --verify --deep --strict failed: ${cs.error?.message || cs.stderr}`);
    }
    const mainEnt = spawnSync('codesign', ['-d', '--entitlements', ':-', join(macosDir, 'dez')], { encoding: 'utf8' });
    const mainEntText = `${mainEnt.stdout || ''}${mainEnt.stderr || ''}`;
    if (mainEntText.includes('com.apple.security.cs.disable-library-validation')) {
      failures.push('Main dez executable must not carry disable-library-validation entitlement');
    }
    if (opts.requireSidecars) {
      const denoEnt = spawnSync('codesign', ['-d', '--entitlements', ':-', join(macosDir, 'dez-deno')], { encoding: 'utf8' });
      const denoEntText = `${denoEnt.stdout || ''}${denoEnt.stderr || ''}`;
      if (!denoEntText.includes('com.apple.security.cs.disable-library-validation')) {
        failures.push('Sidecar dez-deno must carry DenoEntitlements.plist disable-library-validation entitlement');
      }
    }
  }

  verifyResources(failures, resDir, join(resDir, 'dist'), 'macos');
}

function main() {
  const opts = parseArgs(process.argv.slice(2));
  const artifactPath = resolve(opts.artifact);
  if (!existsSync(artifactPath)) {
    console.error(`verify-packaged-artifacts: artifact does not exist: ${artifactPath}`);
    process.exit(1);
  }

  const artStat = statSync(artifactPath);
  const isDirArtifact = opts.format === 'app';
  if (!isDirArtifact) {
    if (!artStat.isFile() || artStat.size === 0) {
      console.error(`verify-packaged-artifacts: artifact is empty or not a file: ${artifactPath}`);
      process.exit(1);
    }
    const digest = sha256File(artifactPath);
    console.log(`Artifact: ${basename(artifactPath)} (${artStat.size} bytes, sha256=${digest})`);
  } else {
    if (!artStat.isDirectory()) {
      console.error(`verify-packaged-artifacts: .app artifact is not a directory: ${artifactPath}`);
      process.exit(1);
    }
    console.log(`Artifact: ${basename(artifactPath)} (directory bundle)`);
  }

  // Always verify in a clean temporary directory completely disconnected from the git repo.
  const workDir = mkdtempSync(join(tmpdir(), 'dez-pkg-verify-'));
  const extractDir = join(workDir, 'extracted');
  mkdirSync(extractDir, { recursive: true });
  let mountedDmg = null;

  const failures = [];
  let scannedFiles = 0;

  try {
    if (opts.format === 'deb') {
      const control = runCmd('dpkg-deb', ['-f', artifactPath]).stdout;
      if (!/^Package:\s*dez$/m.test(control)) {
        failures.push(`Debian control Package is not 'dez':\n${control}`);
      }
      const verRe = new RegExp(`^Version:\\s*${opts.expectedVersion.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')}$`, 'm');
      if (!verRe.test(control)) {
        failures.push(`Debian control Version does not match ${opts.expectedVersion}:\n${control}`);
      }
      if (opts.expectedArch) {
        const archRe = new RegExp(`^Architecture:\\s*${opts.expectedArch}$`, 'm');
        if (!archRe.test(control)) {
          failures.push(`Debian control Architecture does not match ${opts.expectedArch}:\n${control}`);
        }
      }

      runCmd('dpkg-deb', ['-x', artifactPath, extractDir]);
      assertExecutable(failures, join(extractDir, 'usr', 'bin', 'dez'), 'Linux .deb main binary', 'linux', 102400);
      if (opts.requireSidecars) {
        for (const sidecar of EXPECTED_SIDECARS) {
          assertExecutable(failures, join(extractDir, 'usr', 'bin', sidecar), `Linux .deb sidecar ${sidecar}`, 'linux', 1024 * 1024);
        }
      }
      const desktopPath = join(extractDir, 'usr', 'share', 'applications', 'dez.desktop');
      if (assertFile(failures, desktopPath, 'dez.desktop', 32)) {
        const desktop = readFileSync(desktopPath, 'utf8');
        if (!/^Exec=dez\b/m.test(desktop)) {
          failures.push(`dez.desktop missing Exec=dez:\n${desktop}`);
        }
      }
      const iconPath = join(extractDir, 'usr', 'share', 'icons', 'hicolor', '256x256', 'apps', 'icon.png');
      if (assertFile(failures, iconPath, 'Linux .deb icon.png', 256)) {
        const png = readMagic(iconPath, 8);
        if (!png.equals(Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]))) {
          failures.push(`Invalid PNG magic in ${iconPath}`);
        }
      }
      const resRoot = join(extractDir, 'usr', 'share', 'dez');
      verifyResources(failures, resRoot, join(resRoot, 'dist'), 'linux');
      scannedFiles = scanForLfsPointers(extractDir, failures);
    } else if (opts.format === 'appimage') {
      assertExecutable(failures, artifactPath, 'Linux .AppImage', 'linux', 1024 * 1024);
      const copied = join(workDir, 'dez.AppImage');
      copyFileSync(artifactPath, copied);
      chmodSync(copied, 0o755);
      runCmd(copied, ['--appimage-extract'], {
        cwd: extractDir,
        env: { ...process.env, APPIMAGE_EXTRACT_AND_RUN: '1' }
      });
      const squashRoot = join(extractDir, 'squashfs-root');
      if (!existsSync(squashRoot)) {
        failures.push(`AppImage extraction did not produce squashfs-root in ${extractDir}`);
      } else {
        assertFile(failures, join(squashRoot, 'AppRun'), 'AppImage AppRun', 32);
        if ((statSync(join(squashRoot, 'AppRun')).mode & 0o111) === 0) {
          failures.push('AppImage AppRun is not executable');
        }
        assertFile(failures, join(squashRoot, 'dez.desktop'), 'AppImage dez.desktop', 32);
        assertExecutable(failures, join(squashRoot, 'usr', 'bin', 'dez'), 'AppImage main binary', 'linux', 102400);
        if (opts.requireSidecars) {
          for (const sidecar of EXPECTED_SIDECARS) {
            assertExecutable(failures, join(squashRoot, 'usr', 'bin', sidecar), `AppImage sidecar ${sidecar}`, 'linux', 1024 * 1024);
          }
        }
        const iconPath = join(squashRoot, 'usr', 'share', 'icons', 'hicolor', '256x256', 'apps', 'icon.png');
        if (assertFile(failures, iconPath, 'AppImage icon.png', 256)) {
          const png = readMagic(iconPath, 8);
          if (!png.equals(Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]))) {
            failures.push(`Invalid PNG magic in ${iconPath}`);
          }
        }
        const resRoot = join(squashRoot, 'usr', 'share', 'dez');
        verifyResources(failures, resRoot, join(resRoot, 'dist'), 'linux');
        scannedFiles = scanForLfsPointers(squashRoot, failures);
      }
    } else if (opts.format === 'app') {
      const copiedApp = join(extractDir, 'Dez.app');
      runCmd('cp', ['-R', artifactPath, copiedApp]);
      verifyMacosApp(failures, copiedApp, opts);
      scannedFiles = scanForLfsPointers(copiedApp, failures);
    } else if (opts.format === 'dmg') {
      const mountPoint = join(workDir, 'dmg-mount');
      mkdirSync(mountPoint, { recursive: true });
      runCmd('hdiutil', ['attach', '-readonly', '-nobrowse', '-mountpoint', mountPoint, artifactPath]);
      mountedDmg = mountPoint;
      const appInDmg = join(mountPoint, 'Dez.app');
      if (!existsSync(appInDmg)) {
        failures.push(`Mounted DMG does not contain Dez.app at ${mountPoint}`);
      } else {
        verifyMacosApp(failures, appInDmg, opts);
        scannedFiles = scanForLfsPointers(appInDmg, failures);
      }
    } else if (opts.format === 'zip') {
      if (process.platform === 'win32') {
        runCmd('tar', ['-xf', artifactPath, '-C', extractDir]);
      } else {
        runCmd('unzip', ['-q', artifactPath, '-d', extractDir]);
      }
      assertExecutable(failures, join(extractDir, 'dez.exe'), 'Windows main binary dez.exe', 'windows', 102400);
      assertFile(failures, join(extractDir, 'icon.ico'), 'Windows icon.ico', 256);
      verifyResources(failures, extractDir, join(extractDir, 'resources', 'dist'), 'windows');
      scannedFiles = scanForLfsPointers(extractDir, failures);
    } else {
      throw new Error(`Unsupported format: ${opts.format}`);
    }
  } finally {
    if (mountedDmg) {
      const det = spawnSync('hdiutil', ['detach', mountedDmg], { encoding: 'utf8' });
      if (det.status !== 0) {
        spawnSync('hdiutil', ['detach', '-force', mountedDmg], { encoding: 'utf8' });
      }
    }
    rmSync(workDir, { recursive: true, force: true });
  }

  if (failures.length > 0) {
    console.error(`FAIL: Packaged artifact verification failed (${failures.length} issue(s)):`);
    for (const msg of failures) {
      console.error(`  - ${msg}`);
    }
    process.exit(1);
  }

  console.log(
    `PASS: Verified ${opts.platform}/${opts.format} artifact (${scannedFiles} extracted files scanned, 0 LFS pointers, all required binaries & resources present).`
  );
}

main();
