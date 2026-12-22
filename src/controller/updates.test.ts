import sbp from '@sbp/sbp'
import { afterEach, beforeEach, describe, expect, it, vi, type MockInstance } from 'vitest'
import './updates'

interface Toast {
  title?: string
  message: string
  variant?: string
  actionLabel?: string
  sbpInvocation?: unknown[]
}

const CHECK_ERROR = 'Failed to check for updates: error sending request'

let getLatestRelease: () => Promise<{ version: string, url: string }>
let toasts: Toast[] = []
let consoleError: MockInstance<typeof console.error>

sbp('sbp/selectors/register', {
  async 'dez.native/getLatestRelease' (): Promise<{ version: string, url: string }> {
    return getLatestRelease()
  },
  'dez.ui/toast' (_area: string, toast: Toast): void {
    toasts.push(toast)
  },
})

beforeEach(() => {
  getLatestRelease = async () => { throw CHECK_ERROR }
  toasts = []
  consoleError = vi.spyOn(console, 'error').mockImplementation(() => {})
})

afterEach(() => {
  consoleError.mockRestore()
})

describe('dez.controller/checkForUpdates', () => {
  it('tells why a check that the user asked for failed', async () => {
    await sbp('dez.controller/checkForUpdates')

    expect(consoleError).toHaveBeenCalledWith('Update check failed', CHECK_ERROR)
    expect(toasts).toStrictEqual([{
      title: 'Update check failed',
      message: 'Dez could not get the latest version from GitHub. The network or GitHub failed: the details tell which. '
        + `Try again later, or look for a new version at https://github.com/vulpi-apps/dez/releases.\n\nDetails: ${CHECK_ERROR}`,
      variant: 'error',
    }])
  })

  // A background check runs again later by itself; a toast each time the
  // computer is offline would only disturb the user.
  it('only logs the failure of a check in the background', async () => {
    await sbp('dez.controller/checkForUpdates', { notifyWhenCurrent: false })

    expect(consoleError).toHaveBeenCalledWith('Update check failed', CHECK_ERROR)
    expect(toasts).toStrictEqual([])
  })

  it('offers to open a release URL inside the vulpi-apps/dez repository', async () => {
    const releaseUrl = 'https://github.com/vulpi-apps/dez/releases/tag/v99.0.0'
    getLatestRelease = async () => ({ version: '99.0.0', url: releaseUrl })

    await sbp('dez.controller/checkForUpdates')

    expect(toasts).toStrictEqual([{
      title: 'Update available',
      message: 'Dez 99.0.0 is available.',
      variant: 'default',
      actionLabel: 'View latest release',
      sbpInvocation: ['dez.controller/openUrl', releaseUrl],
    }])
  })

  it('rejects a release URL whose origin/repo only shares the repository prefix', async () => {
    for (const evilUrl of [
      'https://github.com/vulpi-apps/dez-evil/releases/tag/v99.0.0',
      'https://github.com/taoeffect/dez-evil/releases/tag/v99.0.0',
    ]) {
      toasts = []
      getLatestRelease = async () => ({ version: '99.0.0', url: evilUrl })

      await sbp('dez.controller/checkForUpdates')

      expect(toasts).toStrictEqual([{
        title: 'Update check error',
        message: `The GitHub API named a release page outside the Dez repository ("${evilUrl}"), so Dez does not open it. Get the new version from https://github.com/vulpi-apps/dez/releases.`,
        variant: 'error',
      }])
    }
  })
})
