#!/usr/bin/env node

import { chmodSync, copyFileSync, cpSync, existsSync, mkdirSync } from 'node:fs'
import { dirname, join, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import { hostTriple, PROGRAM_MODE } from './bundled-programs.js'

const repoRoot = resolve(dirname(fileURLToPath(import.meta.url)), '..')
const targetDir = resolve(repoRoot, process.argv[2] ?? 'target/debug')
const vulpiDir = join(repoRoot, 'src-vulpi')
const triple = hostTriple(process.platform, process.arch)
if (!triple) {
  throw new Error(`stage-vulpi-debug: unsupported host ${process.platform}/${process.arch}`)
}
const exeSuffix = process.platform === 'win32' ? '.exe' : ''

mkdirSync(targetDir, { recursive: true })

for (const program of ['dez-ffmpeg', 'dez-ffprobe', 'dez-deno']) {
  const src = join(vulpiDir, 'binaries', `${program}-${triple}${exeSuffix}`)
  const dst = join(targetDir, `${program}${exeSuffix}`)
  if (!existsSync(src)) {
    throw new Error(`stage-vulpi-debug: missing fetched binary ${src}`)
  }
  copyFileSync(src, dst)
  if (process.platform !== 'win32') chmodSync(dst, PROGRAM_MODE)
}

for (const folder of ['libs', 'fonts', 'builtin-apps']) {
  const src = join(vulpiDir, folder)
  const dst = join(targetDir, folder)
  if (!existsSync(src)) {
    throw new Error(`stage-vulpi-debug: missing resource folder ${src}`)
  }
  cpSync(src, dst, { recursive: true, force: true })
}
