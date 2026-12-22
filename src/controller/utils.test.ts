import sbp from '@sbp/sbp'
import { beforeEach, describe, expect, it, vi } from 'vitest'
// Side-effect import: registers the selectors under test.
import './utils'

// What the stubs of the system do: the folder that each call made or
// opened, opened URLs, revealed paths, and the call that fails.
const system = vi.hoisted(() => ({
  made: [] as string[],
  opened: [] as string[],
  urls: [] as string[],
  revealed: [] as string[],
  failMake: false,
  failOpen: false,
  failUrl: false,
  failReveal: false,
}))

vi.mock('@vulpi-apps/api', () => ({
  invoke: async (command: string, args?: Record<string, unknown>): Promise<void> => {
    if (command === 'open_path') {
      if (system.failOpen) throw new Error('No file manager answered')
      system.opened.push(String(args?.path ?? ''))
      return
    }
    if (command === 'open_url') {
      if (system.failUrl) throw new Error('No browser answered')
      system.urls.push(String(args?.url ?? ''))
      return
    }
    if (command === 'reveal_path') {
      if (system.failReveal) throw new Error('No file manager answered')
      system.revealed.push(String(args?.path ?? ''))
      return
    }
    throw new Error(`Unexpected command: ${command}`)
  },
}))

const APP_DIR = '/home/ann/.config/dez'
const toasts: Array<{ title: string, message: string }> = []
sbp('sbp/selectors/register', {
  'dez.native/getAppDir' (): string {
    return APP_DIR
  },
  'dez.native/createFolder' (path: string): void {
    if (system.failMake) throw new Error(`Failed to make the folder ${path}: Not a directory`)
    system.made.push(path)
  },
  'dez.ui/toast' (_scope: string, toast: { title: string, message: string }): void {
    toasts.push({ title: toast.title, message: toast.message })
  },
})

describe('dez.controller/openAppFolder of a conversation', () => {
  beforeEach(() => {
    system.made.length = 0
    system.opened.length = 0
    system.urls.length = 0
    system.revealed.length = 0
    system.failMake = false
    system.failOpen = false
    system.failUrl = false
    system.failReveal = false
    toasts.length = 0
    vi.spyOn(console, 'error').mockImplementation(() => {})
  })

  it('names no folder to open by hand when Dez could not make it', async () => {
    system.failMake = true
    await sbp('dez.controller/openAppFolder', { conversation: 'c1' })
    expect(system.opened).toStrictEqual([])
    expect(toasts).toStrictEqual([{
      title: 'Could not open the work folder',
      message: 'Dez could not make the work folder of the conversation, so there is no folder to open. The details tell why. Fix that problem, then try again.\n\nDetails: Failed to make the folder work/c1: Not a directory',
    }])
  })

  it('names the made folder to open by hand when the system did not open it', async () => {
    system.failOpen = true
    await sbp('dez.controller/openAppFolder', { conversation: 'c1' })
    expect(system.made).toStrictEqual(['work/c1'])
    expect(toasts).toStrictEqual([{
      title: 'Could not open the work folder',
      message: `The system did not open the work folder of the conversation in a file manager. Open it by hand. It is at ${APP_DIR}/work/c1.\n\nDetails: No file manager answered`,
    }])
  })

  it('opens a folder via open_path', async () => {
    await sbp('dez.controller/openAppFolder', { conversation: 'c1' })
    expect(system.opened).toStrictEqual([`${APP_DIR}/work/c1`])
    expect(toasts).toStrictEqual([])
  })
})

describe('dez.controller/openUrl and revealInFileManager', () => {
  beforeEach(() => {
    system.urls.length = 0
    system.revealed.length = 0
    system.failUrl = false
    system.failReveal = false
    toasts.length = 0
    vi.spyOn(console, 'error').mockImplementation(() => {})
  })

  it('opens a URL via open_url', async () => {
    sbp('dez.controller/openUrl', 'https://example.com')
    await Promise.resolve()
    expect(system.urls).toStrictEqual(['https://example.com'])
  })

  it('reveals a file via reveal_path and shows a toast on error', async () => {
    await sbp('dez.controller/revealInFileManager', `${APP_DIR}/out.png`)
    expect(system.revealed).toStrictEqual([`${APP_DIR}/out.png`])
    expect(toasts).toStrictEqual([])

    system.failReveal = true
    await sbp('dez.controller/revealInFileManager', `${APP_DIR}/out.png`)
    expect(toasts).toStrictEqual([{
      title: 'Could not show the file',
      message: `The file manager did not show the file. Find it by hand: it is at ${APP_DIR}/out.png.\n\nDetails: No file manager answered`,
    }])
  })
})
