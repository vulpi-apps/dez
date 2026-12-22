import fs from 'node:fs'
import http from 'node:http'
import path from 'node:path'
import { fileURLToPath } from 'node:url'
import { resolveBinary, startApp, type AppOptions, type RunningApp } from './app'

const repoRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../../..')
const DEV_PAGE_PORT = 1420
const DEV_PAGE_URL = `http://localhost:${DEV_PAGE_PORT}/index.html`

const MIME_BY_EXTENSION: Readonly<Record<string, string>> = {
  '.html': 'text/html; charset=utf-8',
  '.js': 'text/javascript; charset=utf-8',
  '.mjs': 'text/javascript; charset=utf-8',
  '.css': 'text/css; charset=utf-8',
  '.json': 'application/json; charset=utf-8',
  '.svg': 'image/svg+xml',
  '.png': 'image/png',
  '.woff2': 'font/woff2',
  '.wasm': 'application/wasm',
}

function resolveDistDir (): string {
  const binaryDir = path.dirname(resolveBinary())
  const candidates = [
    path.join(binaryDir, 'resources', 'dist'),
    path.join(binaryDir, 'dist'),
    path.join(repoRoot, 'dist'),
  ]
  for (const candidate of candidates) {
    if (fs.existsSync(path.join(candidate, 'index.html'))) return candidate
  }
  throw new Error(
    `Built frontend dist/index.html not found in ${candidates.join(', ')}. `
    + 'Run `npm run build` before running the dev-page E2E audit.',
  )
}

/**
 * Resolves a request URL to a file inside `distDir`. Malformed URLs, NUL
 * bytes, and paths escaping `distDir` (including encoded slashes like `..%2f`)
 * return `null` so the server replies 404 without throwing.
 */
export function pageFile (distDir: string, reqUrl: string | undefined): string | null {
  const resolvedRoot = path.resolve(distDir)
  let pathname: string
  try {
    const parsed = new URL(reqUrl || '/', `http://localhost:${DEV_PAGE_PORT}`)
    pathname = decodeURIComponent(parsed.pathname)
  } catch {
    return null
  }
  if (pathname.includes('\0')) return null
  const rel = pathname === '/' ? 'index.html' : pathname.replace(/^\/+/, '')
  const resolved = path.resolve(resolvedRoot, rel)
  if (resolved !== resolvedRoot && !resolved.startsWith(`${resolvedRoot}${path.sep}`)) {
    return null
  }
  return resolved
}

function listenOnHost (distDir: string, host: string): Promise<http.Server> {
  return new Promise((resolve, reject) => {
    const server = http.createServer((request, response) => {
      const target = pageFile(distDir, request.url)
      if (!target) {
        response.writeHead(404, { 'Content-Type': 'text/plain; charset=utf-8' })
        response.end('Not found')
        return
      }
      fs.promises.stat(target)
        .then((stat) => (stat.isFile() ? fs.promises.readFile(target) : Promise.reject(new Error('Not a file'))))
        .then((bytes) => {
          const ext = path.extname(target).toLowerCase()
          const contentType = MIME_BY_EXTENSION[ext] ?? 'application/octet-stream'
          response.writeHead(200, { 'Content-Type': contentType })
          response.end(bytes)
        })
        .catch(() => {
          response.writeHead(404, { 'Content-Type': 'text/plain; charset=utf-8' })
          response.end('Not found')
        })
    })
    server.once('error', reject)
    server.listen(DEV_PAGE_PORT, host, () => resolve(server))
  })
}

async function closeServers (servers: readonly http.Server[]): Promise<void> {
  await Promise.all(servers.map((server) => new Promise<void>((resolve) => {
    server.closeAllConnections()
    server.close(() => resolve())
  })))
}

/**
 * Starts the built frontend over plain HTTP on `http://localhost:1420` without
 * a Content-Security-Policy header (`VULPI_DEV_URL`), so `app-frames.e2e.ts`
 * can run its CSP-unencumbered controls (`runProbesInDez`, `schemeAnswer`, and
 * `MOVE_TO_DEZ`) alongside the built `vulpi://app` page suite.
 */
export async function startAppOnDevPage (options: AppOptions = {}): Promise<RunningApp> {
  const distDir = resolveDistDir()
  const ipv4Server = await listenOnHost(distDir, '127.0.0.1')
  const ipv6Server = await listenOnHost(distDir, '::1').catch(() => null)
  const servers = [ipv4Server, ipv6Server].filter((s): s is http.Server => s !== null)

  let app: RunningApp | undefined
  try {
    app = await startApp({
      ...options,
      env: {
        ...options.env,
        VULPI_DEV_URL: DEV_PAGE_URL,
      },
    })
  } catch (error) {
    await closeServers(servers)
    throw error
  }

  return {
    ...app,
    stop: async () => {
      try {
        await app?.stop()
      } finally {
        await closeServers(servers)
      }
    },
  }
}
