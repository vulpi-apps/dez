# Packaging

Install dependencies and verify pinned assets before packaging:

```bash
npm ci
node scripts/check-shipped-files.js
```

Build a Linux AppImage on Linux for the current machine architecture:

```bash
npm run build:linux:appimage
```

The AppImage and `.deb` packages are staged under `target/package/` and written by the release pipeline under `release-assets/`. A local Linux build is native to the host machine, so run it on `x86_64` Linux for an `x86_64` AppImage or on `arm64` Linux for an `aarch64` AppImage.

The AppImage includes the GStreamer plugins of the build machine (`bundle.bundle_media_framework: true` and `bundle.appimage_full_bundle: true` in `vulpi.config.json`), so that notification sounds and media clips play cleanly across distributions. The build needs `patchelf` (Debian/Ubuntu: `sudo apt install patchelf`; Fedora: `sudo dnf install patchelf`) and the GStreamer base and good plugins.

The notification sound (`src/assets/sounds/ding.mp3`) and the fonts that Dez ships for ffmpeg's text filters and for the code that runs in Deno (`src-vulpi/fonts/`) are stored with [Git LFS](https://git-lfs.com/). Install Git LFS and run `git lfs pull` before you build. Without it, `scripts/check-shipped-files.js` and `src-vulpi/manifest_check_test.v` fail because small LFS pointer files sit in place of the real font binaries.

The programs that Dez ships (`dez-ffmpeg`, `dez-ffprobe`, and `dez-deno`) are not in Git. `node scripts/fetch-programs.js` downloads the programs for your machine into `src-vulpi/binaries/` from the URLs in `src-vulpi/binaries/manifest.json`. It accepts a file only when both its byte size and SHA-256 match the manifest. `scripts/vulpi.js` runs `fetch-programs.js` automatically before `build`, `dev`, or `bundle` (and skips downloads when all pinned files are already present). For another build target, pass `--target <target triple>`. Dez's ffmpeg is built from [dez-ffmpeg](https://github.com/taoeffect/dez-ffmpeg) with additional filters such as Rubber Band (`rubberband`) and vid.stab (`vidstabdetect`, `vidstabtransform`).

The libraries that Dez ships for Deno runs and embedded UI apps (`three`, `chart.js`, `fft.js`, `skia-canvas`, `wanim` with `numpy-ts` and `opentype.js`, and `dez-media`) live in `src-vulpi/libs/`, and the built-in apps (`dez-beats`, `dez-title`, and others) live in `src-vulpi/builtin-apps/`. Both are staged by `bundle.resources` in `vulpi.config.json`. `node scripts/update-libs.js` vendors the libraries, writes `src-vulpi/libs/import_map.json`, and updates `src-vulpi/libs/manifest.json` with SHA-256 pins. The native `src-vulpi/libs/skia-canvas/lib/skia.node` binary is fetched per target by `scripts/fetch-programs.js`.

License notices (`NOTICE.md` and `LICENSES.txt` in `src-vulpi/binaries/` and `src-vulpi/binaries/deno/`, font licenses in `src-vulpi/fonts/`, library licenses in `src-vulpi/libs/`, `NATIVE-LICENSES.txt` in `skia-canvas`, `BUNDLED-LICENSES.txt` in `wanim` and `opentype.js`, and top-level `LICENSE`) are bundled into every package and verified by `scripts/verify-packaged-artifacts.mjs`.

Build an Apple Silicon macOS DMG on macOS:

```bash
npm run build:macos:dmg
```

`build:macos:dmg` runs `build:macos:app` (which fetches macOS sidecars, compiles `Assets.car` with `scripts/build-macos-icon.js`, builds the release binary via `scripts/vulpi.js build --profile release`, creates `target/bundle/Dez.app` via `scripts/vulpi.js bundle --format app`, and runs `scripts/build-macos-app.js` for resource staging and inside-out signing), then runs `scripts/build-macos-dmg.js`.

`scripts/build-macos-dmg.js` builds the DMG using [dmgbuild](https://github.com/dmgbuild/dmgbuild) and `src-vulpi/dmg/` (`background.svg`, `settings.py`, `Allow Dez.applescript` compiled to `Allow Dez.scpt`, `allow-icon.svg`, and `README.txt`). dmgbuild runs in a virtualenv at `node_modules/.cache/dez-dmgbuild/` using hash-pinned wheels from `scripts/dmgbuild-requirements.txt` and requires `python3` 3.11 or newer.

macOS builds require Xcode 26 or newer (`xcrun actool --version`) so `scripts/build-macos-icon.js` can compile `src-vulpi/icons/Dez.icon` into `src-vulpi/icons/Assets.car`. If the default Xcode is older, select Xcode 26+ with `sudo xcode-select -s <path to Xcode.app>`.

Every macOS build signs inside-out with hardened runtime (`--options runtime`) and `bundle.codesign_identity` `-` (overridable via `APPLE_SIGNING_IDENTITY`):
- Native libraries (such as `Contents/Resources/libs/skia-canvas/lib/skia.node`) and `dez-ffmpeg` / `dez-ffprobe` are signed without JIT or library-validation entitlements.
- `dez-deno` alone receives `src-vulpi/DenoEntitlements.plist` (`com.apple.security.cs.allow-jit` for V8 JIT and `com.apple.security.cs.disable-library-validation` so Deno can load ad-hoc signed `skia.node` while still bounded by macOS Seatbelt confinement).
- The main `dez` executable and top-level `Dez.app` bundle are signed without `--deep` and without `disable-library-validation`.

To run the native desktop build for the current platform only:

```bash
npm run build:desktop
```

## What Dez needs to run

- Linux: WebKitGTK 2.46 or newer (`libwebkit2gtk-4.1-dev` to build). Non-AppImage builds use the system WebKitGTK; AppImage builds bundle media/GTK libraries from the build host.
- Linux: Landlock LSM (`/sys/kernel/security/lsm` containing `landlock`, Linux 5.13+) and Seccomp keep `dez-deno`, `dez-ffmpeg`, and `dez-ffprobe` inside Dez's scoped directories (`src-vulpi/confinement.v` via `vulpi.plugins.confinement`). Without Landlock, mandatory Deno runs fail cleanly rather than running unconfined.
- macOS: macOS 13.3 or newer for `WKContentRuleListStore` app-frame guards; bundled programs are confined with Seatbelt (`/usr/bin/sandbox-exec`).

## Tagged releases

First bump and verify versions across npm, Vulpi (`vulpi.config.json`, `vulpi.capabilities.json`, `v.mod`, `src-vulpi/commands.v`), and commit them. Then push a `v*` tag on that commit to trigger `.github/workflows/release-desktop.yml`:

```bash
npm run bump-version -- 0.70.0
git commit -m "v0.70.0" package.json package-lock.json vulpi.config.json vulpi.capabilities.json v.mod src-vulpi/commands.v
git tag v0.70.0
git push origin HEAD v0.70.0
```

The release workflow validates tag parity (`node scripts/bump-version.js --check`), gates on the 6-shard E2E suite, builds Linux (`x86_64` on Ubuntu 22.04 and `arm64` on Ubuntu 24.04-arm), macOS (`aarch64` on `macos-26`), and Windows (`x86_64` portable `.zip`), verifies every artifact outside the git tree with `scripts/verify-packaged-artifacts.mjs`, emits `SHA256SUMS.txt` and SLSA build provenance attestations (`actions/attest-build-provenance`), and publishes the GitHub Release.

## Installing the macOS app

Because the macOS DMG is ad-hoc signed and not Apple-notarized, macOS Gatekeeper blocks the downloaded `.app` on first launch until the disk image is approved:

1. Double-click "Allow Dez" in the DMG window. When macOS prompts "File Not Opened", check "Don't warn me when opening applications on this disk image" and click Open Anyway, then close Script Editor.
2. Drag `Dez.app` onto `Applications`.
3. Open Dez from `Applications`.

Alternatively, remove quarantine attributes in Terminal:

```bash
xattr -dr com.apple.quarantine /Applications/Dez.app
```
