import sbp from '@sbp/sbp'
import { Channel } from '@vulpi-apps/api'
import {
  createNativeHttpByteStream,
  type NativeHttpHeaders,
  type NativeHttpRequest,
  type NativeHttpResponseHead,
  type NativeHttpStreamEvent,
  type NativeHttpStreamResult,
} from '../utils/protocol/nativeHttp'
import { NativeHttpError } from '../utils/protocol/errors'

interface ActiveNativeHttpStream {
  byteStream: ReturnType<typeof createNativeHttpByteStream>
  rejectHeaders(reason: unknown): void
  channel: Channel<unknown>
}

function normalizeStreamHeaders (rawHeaders: unknown): NativeHttpHeaders {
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

function normalizeStreamEvent (raw: unknown): NativeHttpStreamEvent {
  const ev = raw as { kind: string; data?: unknown }
  if (ev.kind === 'Headers') {
    const head = (ev.data ?? {}) as { status?: number; statusText?: string; headers?: unknown }
    return {
      kind: 'Headers',
      data: {
        status: Number(head.status ?? 0),
        ...(head.statusText !== undefined ? { statusText: head.statusText } : {}),
        headers: normalizeStreamHeaders(head.headers),
      },
    }
  }
  if (ev.kind === 'Chunk') {
    const data = ev.data
    if (Array.isArray(data) || data instanceof Uint8Array) {
      return { kind: 'Chunk', data: { bytes: data } }
    }
    return ev as NativeHttpStreamEvent
  }
  if (ev.kind === 'Error') {
    if (typeof ev.data === 'string') {
      return { kind: 'Error', data: { message: ev.data } }
    }
    return ev as NativeHttpStreamEvent
  }
  return ev as NativeHttpStreamEvent
}

// V (http_bridge.v) only moves bytes. Provider requests are built and
// their replies parsed in TypeScript, behind dez.provider/* and this
// domain, so keep provider behavior out of native code.
const activeStreams = new Map<string, ActiveNativeHttpStream>()

export default sbp('sbp/selectors/register', {
  async 'dez.http/stream' (request: NativeHttpRequest, requestId = crypto.randomUUID()): Promise<NativeHttpStreamResult> {
    const channel = new Channel<unknown>(requestId, { stream: true })
    const byteStream = createNativeHttpByteStream()
    let response: NativeHttpResponseHead | null = null
    let headersReceived!: (value: NativeHttpResponseHead) => void
    let headersRejected!: (reason: unknown) => void
    const headersPromise = new Promise<NativeHttpResponseHead>((resolve, reject) => {
      headersReceived = resolve
      headersRejected = reject
    })
    activeStreams.set(requestId, {
      byteStream,
      rejectHeaders: headersRejected,
      channel,
    })

    channel.onmessage = (rawEvent) => {
      const event = normalizeStreamEvent(rawEvent)
      if (event.kind === 'Headers') {
        response = event.data
        headersReceived(response)
        return
      }

      if (event.kind === 'Error' && !response) {
        headersRejected(new NativeHttpError(event.data.message, event.data.status))
      }

      byteStream.pushEvent(event)

      if (event.kind === 'Done' || event.kind === 'Error') {
        activeStreams.delete(requestId)
        channel.close()
      }
    }

    channel.onerror = (error) => {
      if (!response) {
        headersRejected(new NativeHttpError(error.message))
      }
      byteStream.pushEvent({ kind: 'Error', data: { message: error.message } })
      activeStreams.delete(requestId)
      channel.close()
    }

    try {
      await sbp('dez.native/streamHttp', request, requestId, channel)
      response = await headersPromise
      return {
        requestId,
        response,
        chunks: byteStream.stream,
      }
    } catch (error) {
      byteStream.close()
      channel.close()
      activeStreams.delete(requestId)
      throw error
    }
  },

  async 'dez.http/cancelStream' (requestId: string): Promise<void> {
    const activeStream = activeStreams.get(requestId)
    activeStream?.byteStream.close()
    activeStream?.channel.close()
    activeStream?.rejectHeaders(new Error('HTTP stream cancelled'))
    activeStreams.delete(requestId)
    await sbp('dez.native/cancelHttpStream', requestId)
  },
})
