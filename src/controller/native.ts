import sbp from '@sbp/sbp'
import { Channel, invoke, invokeBinary } from '@vulpi-apps/api'
import { save, type SaveDialogOptions } from '@vulpi-apps/plugin-dialog'
import type {
  NativeDownloadRule,
  NativeHttpBody,
  NativeHttpDownload,
  NativeHttpHeaders,
  NativeHttpRequest,
  NativeHttpResponse,
  NativeHttpStreamEvent,
} from '../utils/protocol/nativeHttp'
import type { ConversationFile } from '../model/persistence/types'
import type {
  AppFileEntry,
  AppFileRef,
  AppFileRoot,
  BundledToolEnd,
  BundledToolEvent,
  BundledToolOutput,
  BundledToolRun,
  CopilotChatToken,
  CopilotDeviceFlowResponse,
  FileTree,
  LatestRelease,
} from './nativeTypes'
import { holdingCachePath } from './cacheHolds'

function decodeJsonValue<T> (raw: unknown, command: string): T {
  if (typeof raw !== 'string') return raw as T
  try {
    return JSON.parse(raw) as T
  } catch (error) {
    throw new Error(`Invalid JSON response from ${command}`, { cause: error })
  }
}

function decodeJsonObject<T extends object> (raw: unknown, command: string): T {
  const val = decodeJsonValue<unknown>(raw, command)
  if (!val || typeof val !== 'object' || Array.isArray(val)) {
    throw new Error(`Unexpected response from ${command}: expected object`)
  }
  return val as T
}

function decodeJsonArray<T> (raw: unknown, command: string): T[] {
  const val = decodeJsonValue<unknown>(raw, command)
  if (!Array.isArray(val)) {
    throw new Error(`Unexpected response from ${command}: expected array`)
  }
  return val as T[]
}

function unwrapJsonString (raw: string): string {
  if (raw.trimStart().startsWith('"')) {
    try {
      const parsed: unknown = JSON.parse(raw)
      if (typeof parsed === 'string') return parsed
    } catch {
      // Plain unquoted string that happens to start with `"`.
    }
  }
  return raw
}

function decodeString (raw: unknown, command: string): string {
  if (typeof raw === 'string') return unwrapJsonString(raw)
  throw new Error(`Unexpected response from ${command}: expected string`)
}

function decodeNullableString (raw: unknown, command: string): string | null {
  if (raw === null || raw === 'null') return null
  if (typeof raw === 'string') return unwrapJsonString(raw)
  throw new Error(`Unexpected response from ${command}: expected string or null`)
}

function decodeStringArray (raw: unknown, command: string): string[] {
  return decodeJsonArray<unknown>(raw, command).map((item) => {
    if (typeof item !== 'string') {
      throw new Error(`Unexpected response from ${command}: expected string array`)
    }
    return item
  })
}

function decodeBoolean (raw: unknown, command: string): boolean {
  if (typeof raw === 'boolean') return raw
  if (raw === 'true') return true
  if (raw === 'false') return false
  throw new Error(`Unexpected response from ${command}: expected boolean`)
}

function decodeNullableNumber (raw: unknown, command: string): number | null {
  if (raw === null || raw === 'null') return null
  if (typeof raw === 'number' && Number.isFinite(raw)) return raw
  if (typeof raw === 'string' && raw.trim() !== '') {
    const parsed = Number(raw)
    if (Number.isFinite(parsed)) return parsed
  }
  throw new Error(`Unexpected response from ${command}: expected number or null`)
}

function serializeHttpBody (body?: NativeHttpBody): NativeHttpBody | undefined {
  if (body === undefined) return undefined
  if (typeof body === 'string') return body
  return { base64: body.base64 }
}

function normalizeHttpHeaders (rawHeaders: unknown): NativeHttpHeaders {
  if (!Array.isArray(rawHeaders)) {
    return (rawHeaders && typeof rawHeaders === 'object' ? rawHeaders : {}) as NativeHttpHeaders
  }
  const out: NativeHttpHeaders = {}
  for (const pair of rawHeaders) {
    if (!Array.isArray(pair) || pair.length < 2) continue
    const key = String(pair[0])
    const val = String(pair[1])
    out[key] = key in out ? `${out[key]}, ${val}` : val
  }
  return out
}

function decodeBase64Bytes (b64: string): Uint8Array {
  const binary = atob(b64)
  const out = new Uint8Array(binary.length)
  for (let i = 0; i < binary.length; i++) out[i] = binary.charCodeAt(i)
  return out
}

function decodeHttpResponseBody (rawBody: unknown): Uint8Array {
  if (rawBody instanceof Uint8Array) return rawBody
  if (rawBody instanceof ArrayBuffer) return new Uint8Array(rawBody)
  if (typeof rawBody === 'string') return new TextEncoder().encode(rawBody)
  if (rawBody && typeof rawBody === 'object' && !Array.isArray(rawBody) && 'base64' in rawBody && typeof rawBody.base64 === 'string') {
    return decodeBase64Bytes(rawBody.base64)
  }
  if (Array.isArray(rawBody)) return new Uint8Array(rawBody)
  return new Uint8Array(0)
}

async function bytesFromInvokeResult (raw: unknown): Promise<Uint8Array> {
  if (raw instanceof Uint8Array) return raw
  if (raw instanceof ArrayBuffer) return new Uint8Array(raw)
  if (Array.isArray(raw)) return new Uint8Array(raw)
  if (typeof raw === 'string') {
    const unwrapped = unwrapJsonString(raw).trim()
    if (unwrapped.startsWith('vulpi://ipc-bin/') || /^https?:\/\/vulpi\.localhost\/ipc-bin\//i.test(unwrapped)) {
      const bridge = typeof window !== 'undefined' ? Reflect.get(window, '__vulpi__') : undefined
      const frameToken = typeof window !== 'undefined'
        ? (Reflect.get(window, '__vulpi_frame_token__') ?? (bridge && typeof bridge === 'object' ? Reflect.get(bridge, 'frameToken') : undefined))
        : undefined
      const resp = await fetch(
        unwrapped,
        typeof frameToken === 'string' && frameToken.length > 0 ? { headers: { 'X-Vulpi-Frame-Token': frameToken } } : undefined,
      )
      if (!resp.ok) throw new Error(`Failed to fetch binary payload (HTTP ${resp.status})`)
      return new Uint8Array(await resp.arrayBuffer())
    }
    if (unwrapped.startsWith('[')) {
      return new Uint8Array(decodeJsonArray<number>(unwrapped, 'load_app_file_bytes'))
    }
  }
  throw new Error('Unexpected binary response from load_app_file_bytes')
}

// TODO: in the future, use the star selector here to just directly invoke these
// without having to have a copy of every backend function here.

sbp('sbp/selectors/unsafe', ['dez.native/userIdleMs'])

export default sbp('sbp/selectors/register', {
  async 'dez.native/getProviderSecret' (providerId: string): Promise<string | null> {
    return decodeNullableString(await invoke<unknown>('get_provider_secret', { providerId }), 'get_provider_secret')
  },

  async 'dez.native/getCopilotChatToken' (): Promise<CopilotChatToken> {
    return decodeJsonObject<CopilotChatToken>(await invoke<unknown>('get_copilot_chat_token'), 'get_copilot_chat_token')
  },

  async 'dez.native/saveProviderSecret' (providerId: string, secret: string): Promise<void> {
    await invoke('save_provider_secret', { providerId, secret })
  },

  async 'dez.native/deleteProviderSecret' (providerId: string): Promise<void> {
    await invoke('delete_provider_secret', { providerId })
  },

  async 'dez.native/getConfiguredProviderIds' (): Promise<string[]> {
    return decodeStringArray(await invoke<unknown>('get_configured_provider_ids'), 'get_configured_provider_ids')
  },

  async 'dez.native/httpRequest' (request: NativeHttpRequest): Promise<NativeHttpResponse> {
    const raw = decodeJsonObject<{
      status: number
      statusText?: string
      headers: unknown
      body: unknown
    }>(await invoke<unknown>('http_request', {
      url: request.url,
      method: request.method,
      headers: request.headers ?? {},
      ...(request.body !== undefined ? { body: serializeHttpBody(request.body) } : {}),
      ...(request.timeoutMs !== undefined ? { timeoutMs: request.timeoutMs } : {}),
    }), 'http_request')
    return {
      status: raw.status,
      ...(raw.statusText !== undefined ? { statusText: raw.statusText } : {}),
      headers: normalizeHttpHeaders(raw.headers),
      body: decodeHttpResponseBody(raw.body),
    }
  },

  async 'dez.native/streamHttp' (request: NativeHttpRequest, requestId: string, onEvent: Channel<NativeHttpStreamEvent>): Promise<void> {
    await invoke('stream_http', {
      streamId: requestId,
      channelId: onEvent.id,
      url: request.url,
      method: request.method,
      headers: request.headers ?? {},
      ...(request.body !== undefined ? { body: serializeHttpBody(request.body) } : {}),
      ...(request.timeoutMs !== undefined ? { timeoutMs: request.timeoutMs } : {}),
    })
  },

  // Stops a `streamHttp` or a `downloadAppFile` request.
  async 'dez.native/cancelHttpStream' (requestId: string): Promise<void> {
    await invoke('cancel_http_stream', { streamId: requestId, requestId })
  },

  // Sends a request and writes the response body to `file`, so the bytes of
  // a clip do not pass through the webview. Only a response that the rule
  // accepts is saved (`download_app_file` in src-vulpi/http_bridge.v);
  // read `saved` of the result. Rejects on a network error, a body over
  // `rule.maxBytes`, and a cancel. A download into the cache root holds its
  // target while it runs, so that Delete Unreferenced Files does not take
  // its files (cacheHolds.ts); every download of a clip comes here, the
  // ones of the model layer too.
  'dez.native/downloadAppFile' (request: NativeHttpRequest, requestId: string, file: AppFileRef, rule: NativeDownloadRule): Promise<NativeHttpDownload> {
    const download = async (): Promise<NativeHttpDownload> => {
      const raw = decodeJsonObject<{
        status: number
        statusText?: string
        headers: unknown
        saved: boolean
        body: unknown
      }>(await invoke<unknown>('download_app_file', {
        requestId,
        url: request.url,
        method: request.method,
        headers: request.headers ?? {},
        ...(request.body !== undefined ? { body: serializeHttpBody(request.body) } : {}),
        root: file.root,
        path: file.path,
        save: true,
        ...(request.timeoutMs !== undefined ? { timeoutMs: request.timeoutMs } : {}),
        maxBytes: rule.maxBytes,
        ...(rule.contentTypes ? { contentTypes: rule.contentTypes } : {}),
      }), 'download_app_file')
      return {
        status: raw.status,
        ...(raw.statusText !== undefined ? { statusText: raw.statusText } : {}),
        headers: normalizeHttpHeaders(raw.headers),
        saved: raw.saved,
        body: decodeHttpResponseBody(raw.body),
      }
    }
    return file.root === 'cache' ? holdingCachePath(file.path, download) : download()
  },

  async 'dez.native/getLatestRelease' (): Promise<LatestRelease> {
    return decodeJsonObject<LatestRelease>(await invoke<unknown>('get_latest_release'), 'get_latest_release')
  },

  async 'dez.native/copilotStartDeviceFlow' (): Promise<CopilotDeviceFlowResponse> {
    const raw = decodeJsonObject<Record<string, unknown>>(await invoke<unknown>('copilot_start_device_flow'), 'copilot_start_device_flow')
    return {
      user_code: String(raw.user_code ?? raw.userCode ?? ''),
      verification_uri: String(raw.verification_uri ?? raw.verificationUri ?? ''),
      device_code: String(raw.device_code ?? raw.deviceCode ?? ''),
    }
  },

  async 'dez.native/copilotPollDeviceFlow' (deviceCode: string): Promise<boolean> {
    const raw = decodeJsonValue<boolean | { status?: string; error?: string | null }>(
      await invoke<unknown>('copilot_poll_device_flow', { deviceCode }),
      'copilot_poll_device_flow',
    )
    if (typeof raw === 'boolean') return raw
    if (raw && typeof raw === 'object') {
      if (raw.status === 'complete') return true
      if (raw.status === 'pending' || raw.status === 'slow_down') return false
      throw new Error(raw.error ?? 'Copilot authorization failed.')
    }
    throw new Error('Unexpected response from copilot_poll_device_flow')
  },

  async 'dez.native/saveConversationFile' (id: string, content: string): Promise<void> {
    await invoke('save_conversation_file', { id, content })
  },

  async 'dez.native/loadConversationFile' (id: string): Promise<string> {
    const raw = await invoke<unknown>('load_conversation_file', { id })
    if (raw === null || raw === 'null') return ''
    if (typeof raw === 'string') {
      const trimmed = raw.trimStart()
      if (trimmed.startsWith('{')) {
        const obj = decodeJsonObject<{ content?: unknown }>(raw, 'load_conversation_file')
        return typeof obj.content === 'string' ? obj.content : ''
      }
      return unwrapJsonString(raw)
    }
    if (typeof raw === 'object' && !Array.isArray(raw)) {
      const content = (raw as { content?: unknown }).content
      return typeof content === 'string' ? content : ''
    }
    throw new Error('Unexpected response from load_conversation_file')
  },

  async 'dez.native/listConversationFiles' (includeContent: boolean): Promise<ConversationFile[]> {
    return decodeJsonArray<ConversationFile>(await invoke<unknown>('list_conversation_files', { includeContent }), 'list_conversation_files')
  },

  async 'dez.native/deleteConversationFile' (id: string): Promise<void> {
    await invoke('delete_conversation_file', { id })
  },

  // `path` is relative to a root folder (the app folder when `root` is
  // missing), with `/` between folders (`assets/images/<uuid>.png`).
  async 'dez.native/saveAppFile' (path: string, content: string | Uint8Array, root: AppFileRoot = 'app'): Promise<void> {
    const body = typeof content === 'string' ? new TextEncoder().encode(content) : content
    await invokeBinary('save_app_file', body, 'application/octet-stream', { args: { root, path } })
  },

  // A missing file reads as ''.
  async 'dez.native/loadAppFile' (path: string): Promise<string> {
    try {
      return decodeNullableString(await invoke<unknown>('load_app_file', { root: 'app', path }), 'load_app_file') ?? ''
    } catch (error) {
      const msg = error instanceof Error ? error.message : String(error)
      if (msg.includes('File not found') || msg.includes('ENOENT')) return ''
      throw error
    }
  },

  // Rejects when the file is missing. In a place that programs own (the
  // cache root, and `apps/` and `work/` of the app root; `is_program_owned`
  // in src-vulpi/persistence.v) it also rejects for all that is no
  // regular file. It has no size limit: ask `dez.native/listFileTree` for
  // the size of a file that a program can have made.
  async 'dez.native/loadAppFileBytes' (path: string, root: AppFileRoot = 'app'): Promise<Uint8Array> {
    const canUseBinaryStore = typeof location !== 'undefined' && location.protocol === 'vulpi:'
    const raw = await invoke<unknown>('load_app_file_bytes', {
      root,
      path,
      ...(canUseBinaryStore ? { asBinaryUri: true } : {}),
    })
    return bytesFromInvokeResult(raw)
  },

  // A missing file is not an error. With `folder`, the path names a folder,
  // which goes with all that it holds; only a folder of the cache root, or
  // one below `apps/` or `work/` of the app root, can be deleted.
  async 'dez.native/deleteAppFile' (path: string, root: AppFileRoot = 'app', { folder = false }: { folder?: boolean } = {}): Promise<void> {
    await invoke('delete_app_file', { root, path, folder })
  },

  // Makes a folder that only the user can open, with the missing folders
  // above it. A folder that is there already is not an error. Only in the
  // cache root, and below `apps/` or `work/` of the app root. Make the
  // folder of an app with this: a save or a move makes a missing folder
  // that others can open.
  async 'dez.native/createFolder' (path: string, root: AppFileRoot = 'app'): Promise<void> {
    await invoke('create_folder', { root, path })
  },

  // Moves a file, also from one root to the other. A file at `to` is
  // replaced; a missing file at `from` rejects. Only the user can read the
  // file after the move.
  async 'dez.native/moveAppFile' (from: AppFileRef, to: AppFileRef): Promise<void> {
    await invoke('move_app_file', {
      fromRoot: from.root,
      fromPath: from.path,
      toRoot: to.root,
      toPath: to.path,
    })
  },

  // The files directly in a folder, or with `folders` the folders directly
  // in it, in no fixed order. A missing folder lists as empty. Left out: an
  // entry whose name is no valid path segment of the app-file selectors.
  async 'dez.native/listAppFiles' (path: string, root: AppFileRoot = 'app', { folders = false }: { folders?: boolean } = {}): Promise<AppFileEntry[]> {
    return decodeJsonArray<AppFileEntry>(await invoke<unknown>('list_app_files', { root, path, folders }), 'list_app_files')
  },

  // What is at a path and, for a folder, every entry below it at any depth
  // (`FileTree`). Unlike `dez.native/listAppFiles` it leaves nothing out,
  // and it follows no link. It lists at most `maxEntries` entries, so that a
  // folder which a program filled costs a known amount of work; with 0 it
  // tells only what the path is, and whether a folder holds anything.
  async 'dez.native/listFileTree' (path: string, maxEntries: number, root: AppFileRoot = 'app'): Promise<FileTree> {
    return decodeJsonObject<FileTree>(await invoke<unknown>('list_file_tree', { root, path, maxEntries }), 'list_file_tree')
  },

  // The absolute path of a root folder.
  async 'dez.native/getAppDir' (root: AppFileRoot = 'app'): Promise<string> {
    return decodeString(await invoke<unknown>('get_app_dir', { root }), 'get_app_dir')
  },

  // Runs a program that Dez ships (src-vulpi/bundled_tools.v) to its
  // end, and resolves with how it ended; only `exited` is an end that the
  // program chose. `onOutput` gets the output while the program runs, as
  // pieces of text in the order of each stream (a piece is not a line).
  'dez.native/runBundledTool' (run: BundledToolRun, runId: string, onOutput: (output: BundledToolOutput) => void): Promise<BundledToolEnd> {
    return new Promise((resolve, reject) => {
      let outputFailed = false
      let settled = false
      const channelId = `tool-${runId}`
      const onEvent = new Channel<BundledToolEvent>(channelId, { stream: true })
      onEvent.onmessage = (event) => {
        if (event.kind === 'end') {
          settled = true
          onEvent.close()
          resolve(event.data)
          return
        }
        if (outputFailed) return
        // A throw out of a channel handler stops the channel: it holds
        // every later event back, the end too. So a failure of `onOutput`
        // rejects the run here and stops the program, which has no reader
        // any more.
        try {
          onOutput(event.data)
        } catch (error) {
          outputFailed = true
          settled = true
          onEvent.close()
          console.error('The output handler of a bundled tool failed:', error)
          reject(error)
          invoke('cancel_bundled_tool', { runId }).catch((cancelError: unknown) => {
            console.error('Failed to stop a bundled tool:', cancelError)
          })
        }
      }
      onEvent.onerror = (error) => {
        if (settled) return
        settled = true
        onEvent.close()
        reject(error)
      }
      invoke('run_bundled_tool', {
        runId,
        channelId: onEvent.id,
        tool: run.tool,
        args: run.args,
        stdin: run.stdin,
        folder: run.folder,
        inputs: run.inputs,
        timeoutMs: run.timeoutMs,
        maxOutputBytes: run.maxOutputBytes,
        ...(run.appFolder !== undefined ? { appFolder: run.appFolder } : {}),
        ...(run.builtInApp !== undefined ? { builtInApp: run.builtInApp } : {}),
        ...(run.conversationFolder !== undefined ? { conversationFolder: run.conversationFolder } : {}),
        ...(run.nativeCanvas !== undefined ? { nativeCanvas: run.nativeCanvas } : {}),
        ...(run.timeZone !== undefined ? { timeZone: run.timeZone } : {}),
      }).catch((err) => {
        if (!settled) {
          settled = true
          onEvent.close()
          reject(err)
        }
      })
    })
  },

  // Stops a `runBundledTool` run, which then ends as `cancelled`.
  async 'dez.native/cancelBundledTool' (runId: string): Promise<void> {
    await invoke('cancel_bundled_tool', { runId })
  },

  // Writes `text` to the input of a `runBundledTool` run with `stdin`.
  async 'dez.native/writeBundledToolInput' (runId: string, text: string): Promise<void> {
    await invoke('write_bundled_tool_input', { runId, data: text })
  },

  // The canonical paths of the OS temp folders that exist
  // (src-vulpi/commands.v `temp_folders`).
  async 'dez.native/tempFolders' (): Promise<string[]> {
    return decodeStringArray(await invoke<unknown>('temp_folders'), 'temp_folders')
  },

  // The absolute path of a file with no symlink, `.`, or `..` in it. Rejects
  // for a missing file.
  async 'dez.native/canonicalPath' (path: string): Promise<string> {
    return decodeString(await invoke<unknown>('canonical_path', { path }), 'canonical_path')
  },

  // The paths of the files of the newest file drag on macOS (the drag
  // pasteboard); an empty list on other platforms.
  async 'dez.native/draggedFilePaths' (): Promise<string[]> {
    return decodeStringArray(await invoke<unknown>('dragged_file_paths'), 'dragged_file_paths')
  },

  // The user's home folder.
  async 'dez.native/homeDir' (): Promise<string> {
    return decodeString(await invoke<unknown>('home_dir'), 'home_dir')
  },

  // The absolute path of a file of the bundle's resource folder, from its
  // path in that folder, as in `fonts/NotoSans-Regular.ttf`.
  async 'dez.native/resourcePath' (relative: string): Promise<string> {
    return decodeString(await invoke<unknown>('resource_path', { relative }), 'resource_path')
  },

  async 'dez.native/isWindowFullscreen' (): Promise<boolean> {
    return decodeBoolean(await invoke<unknown>('is_window_fullscreen'), 'is_window_fullscreen')
  },

  // "x11", "wayland", or another GDK backend name on Linux; null on the other
  // platforms (src-vulpi/commands.v `gdk_backend`).
  async 'dez.native/gdkBackend' (): Promise<string | null> {
    const res = decodeNullableString(await invoke<unknown>('gdk_backend'), 'gdk_backend')
    return res === '' ? null : res
  },

  async 'dez.native/openDevtools' (): Promise<void> {
    await invoke('open_devtools')
  },

  // `onClick` gets one message when the user clicks the notification, after
  // the native layer brought the window to the front.
  async 'dez.native/showNotification' (title: string, body: string, onClick: Channel<null>): Promise<void> {
    await invoke('show_notification', { title, body, channelId: onClick.id })
  },

  // Milliseconds since the last user input anywhere on the computer, or null
  // when this desktop gives no idle time (src-vulpi/idle.v).
  async 'dez.native/userIdleMs' (): Promise<number | null> {
    return decodeNullableNumber(await invoke<unknown>('user_idle_ms'), 'user_idle_ms')
  },

  // Returns the chosen path, or null when the user cancels.
  async 'dez.native/showSaveDialog' (options: SaveDialogOptions): Promise<string | null> {
    const result = await save({ ...options, grant: true })
    return result.cancelled || !result.path ? null : result.path
  },

  async 'dez.native/writeTextFile' (path: string, content: string): Promise<void> {
    await invoke('export_file', { target: path, content })
  },

  // Copies the file at the absolute path `source` to `target`, as a file
  // of the user (src-vulpi/commands.v `export_file`).
  async 'dez.native/exportFile' (source: string, target: string): Promise<void> {
    await invoke('export_file', { source, target })
  },
})
