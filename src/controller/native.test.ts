import sbp from '@sbp/sbp'
import { beforeEach, describe, expect, it, vi } from 'vitest'
// Side-effect import: registers the selectors under test.
import './native'

const mocks = vi.hoisted(() => ({
  calls: [] as Array<{ kind: 'invoke' | 'binary' | 'save', command: string, args: unknown }>,
  invokeHandler: null as ((command: string, args: unknown) => unknown) | null,
}))

vi.mock('@vulpi-apps/api', () => {
  class MockChannel<T> {
    id: string
    onmessage: ((data: T) => void) | null = null
    onerror: ((err: Error) => void) | null = null
    onend: (() => void) | null = null
    constructor(id = 'chan-1') {
      this.id = id
    }
    close(): void {}
  }
  return {
    Channel: MockChannel,
    invoke: async (command: string, args?: unknown): Promise<unknown> => {
      mocks.calls.push({ kind: 'invoke', command, args })
      if (mocks.invokeHandler) return mocks.invokeHandler(command, args)
      return null
    },
    invokeBinary: async (command: string, body: Uint8Array, mime: string, opts: unknown): Promise<void> => {
      mocks.calls.push({ kind: 'binary', command, args: { body, mime, opts } })
    },
  }
})

vi.mock('@vulpi-apps/plugin-dialog', () => ({
  save: async (options: unknown): Promise<{ cancelled: boolean, path?: string }> => {
    mocks.calls.push({ kind: 'save', command: 'save', args: options })
    return { cancelled: false, path: '/home/ann/out.md' }
  },
}))

describe('dez.native IPC commands and typed decoders', () => {
  beforeEach(() => {
    mocks.calls.length = 0
    mocks.invokeHandler = null
  })

  it('migrates homeDir, resourcePath, and writeTextFile to Dez IPC commands', async () => {
    mocks.invokeHandler = (command) => {
      if (command === 'home_dir') return '/home/ann'
      if (command === 'resource_path') return '/app/resources/fonts/NotoSans-Regular.ttf'
      return null
    }

    expect(await sbp('dez.native/homeDir')).toBe('/home/ann')
    expect(await sbp('dez.native/resourcePath', 'fonts/NotoSans-Regular.ttf')).toBe('/app/resources/fonts/NotoSans-Regular.ttf')
    await sbp('dez.native/writeTextFile', '/home/ann/chat.md', '# Hello')

    expect(mocks.calls).toStrictEqual([
      { kind: 'invoke', command: 'home_dir', args: undefined },
      { kind: 'invoke', command: 'resource_path', args: { relative: 'fonts/NotoSans-Regular.ttf' } },
      { kind: 'invoke', command: 'export_file', args: { target: '/home/ann/chat.md', content: '# Hello' } },
    ])
  })

  it('keeps JSON file content as a string in loadAppFile, loadConversationFile, and getProviderSecret', async () => {
    const jsonText = '{"hello": "world", "n": 42}'
    mocks.invokeHandler = (command) => {
      if (command === 'load_app_file') return jsonText
      if (command === 'load_conversation_file') return { id: 'c1', content: jsonText, updatedAt: 100 }
      if (command === 'get_provider_secret') return jsonText
      return null
    }

    expect(await sbp('dez.native/loadAppFile', 'work/data.json')).toBe(jsonText)
    expect(await sbp('dez.native/loadConversationFile', 'c1')).toBe(jsonText)
    expect(await sbp('dez.native/getProviderSecret', 'openai')).toBe(jsonText)
  })

  it('decodes HTTP responses as Uint8Array without number-array conversion', async () => {
    const payload = new TextEncoder().encode('{"ok":true}')
    mocks.invokeHandler = (command) => {
      if (command === 'http_request') {
        return { status: 200, statusText: 'OK', headers: [['content-type', 'application/json']], body: payload }
      }
      if (command === 'download_app_file') {
        return { status: 200, headers: {}, saved: true, body: { base64: '' } }
      }
      return null
    }

    const resp = await sbp('dez.native/httpRequest', { method: 'POST', url: 'https://api.example/v1', body: 'hi' }) as { body: unknown }
    expect(resp.body).toBeInstanceOf(Uint8Array)
    expect(Array.from(resp.body as Uint8Array)).toStrictEqual(Array.from(payload))

    const dl = await sbp('dez.native/downloadAppFile', { method: 'GET', url: 'https://cdn.example/a.mp4' }, 'req-1', { root: 'app', path: 'assets/generated/video/a.mp4' }, { maxBytes: 1024 }) as { body: unknown, saved: boolean }
    expect(dl.saved).toBe(true)
    expect(dl.body).toBeInstanceOf(Uint8Array)
    expect((dl.body as Uint8Array).byteLength).toBe(0)
  })

  it('decodes explicit typed results for booleans, numbers, arrays, and nullables', async () => {
    mocks.invokeHandler = (command) => {
      if (command === 'is_window_fullscreen') return true
      if (command === 'user_idle_ms') return null
      if (command === 'gdk_backend') return ''
      if (command === 'get_configured_provider_ids') return ['openai', 'venice']
      return null
    }

    expect(await sbp('dez.native/isWindowFullscreen')).toBe(true)
    expect(await sbp('dez.native/userIdleMs')).toBeNull()
    expect(await sbp('dez.native/gdkBackend')).toBeNull()
    expect(await sbp('dez.native/getConfiguredProviderIds')).toStrictEqual(['openai', 'venice'])
  })

  it('unwraps JSON-quoted string literals and null from commands.v wire replies', async () => {
    const jsonText = '{"checkForUpdates":false}'
    const fetchedBytes = new Uint8Array([137, 80, 78, 71])
    const fetchSpy = vi.fn(async () => new Response(fetchedBytes, { status: 200 }))
    vi.stubGlobal('fetch', fetchSpy)

    try {
      mocks.invokeHandler = (command) => {
        if (command === 'resource_path') return JSON.stringify('/app/resources/fonts/NotoSans-Regular.ttf')
        if (command === 'home_dir') return JSON.stringify('/home/ann')
        if (command === 'get_app_dir') return JSON.stringify('/home/ann/.config/dez')
        if (command === 'canonical_path') return JSON.stringify('/home/ann/real/pic.png')
        if (command === 'load_app_file') return JSON.stringify(jsonText)
        if (command === 'get_provider_secret') return 'null'
        if (command === 'gdk_backend') return 'null'
        if (command === 'load_app_file_bytes') return JSON.stringify('vulpi://ipc-bin/123')
        return null
      }

      expect(await sbp('dez.native/resourcePath', 'fonts/NotoSans-Regular.ttf')).toBe('/app/resources/fonts/NotoSans-Regular.ttf')
      expect(await sbp('dez.native/homeDir')).toBe('/home/ann')
      expect(await sbp('dez.native/getAppDir')).toBe('/home/ann/.config/dez')
      expect(await sbp('dez.native/canonicalPath', '/home/ann/pic.png')).toBe('/home/ann/real/pic.png')
      expect(await sbp('dez.native/loadAppFile', 'app_state.json')).toBe(jsonText)
      expect(await sbp('dez.native/getProviderSecret', 'openai')).toBeNull()
      expect(await sbp('dez.native/gdkBackend')).toBeNull()

      const bytes = await sbp('dez.native/loadAppFileBytes', 'assets/images/pic.png') as Uint8Array
      expect(Array.from(bytes)).toStrictEqual(Array.from(fetchedBytes))
      expect(fetchSpy).toHaveBeenCalledWith('vulpi://ipc-bin/123', undefined)

      // Empty file ('""') and missing/null ('null') decode to ''.
      mocks.invokeHandler = (command) => (command === 'load_app_file' ? '""' : null)
      expect(await sbp('dez.native/loadAppFile', 'missing.json')).toBe('')
      mocks.invokeHandler = (command) => (command === 'load_app_file' ? 'null' : null)
      expect(await sbp('dez.native/loadAppFile', 'null.json')).toBe('')
      // JSON-quoted literal "null" secret remains string "null", not null.
      mocks.invokeHandler = (command) => (command === 'get_provider_secret' ? '"null"' : null)
      expect(await sbp('dez.native/getProviderSecret', 'openai')).toBe('null')
    } finally {
      vi.unstubAllGlobals()
    }
  })
})
