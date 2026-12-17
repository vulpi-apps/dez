import sbp from '@sbp/sbp'
import { isBridgeAvailable } from '@vulpi-apps/api'
import { getCurrentWindow, type MonitorInfo } from '@vulpi-apps/window'
import { debounce } from 'turtledash'
import type { SettingsSnapshot } from '../model/state'
import type { WindowGeometry } from '../model/state/settings'
import { isMacPlatform } from '../utils/platform'
import { fitWindowGeometry, workAreaInPoints, type Extent, type MonitorArea, type Point } from './windowFit'

// `minWidth` and `minHeight` of the main window in vulpi.config.json; the
// window API cannot read them.
const WINDOW_MIN_SIZE = { width: 600, height: 400 }

// The geometry to save while the window is maximized: the maximized size is
// not one to open with, and an unmaximize must return to this one.
let lastNormalGeometry: WindowGeometry | null = null
let stopWindowTracking: (() => void) | null = null

// With GTK client-side decorations (Linux, mostly Wayland), the size that
// `innerSize()` reads includes the invisible shadow and the header bar, but
// `setSize()` sets the size without the shadow. A saved read size would make
// the window larger at each launch. The difference between the size that the
// restore set and the first size that the tracker reads is that extent; it
// is 0 on the other platforms. The tracker takes it away before it saves.
let restoredSize: Extent | null = null
let decorationExtent: Extent | null = null

// GTK's shadow and header bar add well under this many logical px (+52 and
// +99 measured under kwin). A larger growth before the first tracker read
// is a resize by the user or by a tiling window manager, not a decoration;
// it gives no extent, so the window grows by the real extent once, at the
// next launch, instead of losing that resize from every save.
const MAX_DECORATION_EXTENT = 150

function decorationExtentOf (readLength: number, restoredLength: number | undefined): number {
  const growth = readLength - (restoredLength ?? readLength)
  return growth > 0 && growth <= MAX_DECORATION_EXTENT ? growth : 0
}

// The saved place of `geometry`, or null when it has none.
function positionOf (geometry: WindowGeometry | null): Point | null {
  return geometry?.x !== undefined && geometry.y !== undefined ? { x: geometry.x, y: geometry.y } : null
}

function toMonitorArea (monitor: MonitorInfo): MonitorArea {
  const wa = monitor.workArea?.width ? monitor.workArea : monitor.work_area
  const hasWorkArea = wa !== undefined && wa.width > 0 && wa.height > 0
  return {
    workArea: {
      position: { x: hasWorkArea ? wa.x : monitor.x, y: hasWorkArea ? wa.y : monitor.y },
      size: { width: hasWorkArea ? wa.width : monitor.width, height: hasWorkArea ? wa.height : monitor.height },
    },
    scaleFactor: monitor.scale_factor || 1,
  }
}

// GTK's Wayland backend gives no window positions: `outerPosition()` reads
// (0,0), `setPosition()` does nothing, and the compositor places the window.
// Under Wayland the tracker keeps the saved place, from an X11 run that
// shares app_state.json (an X11 session, or GDK_BACKEND=x11), instead of
// saving (0,0) over it.
// (0,0) is also a real X11 place, so the GDK backend tells the two apart,
// not the read.
// A failed read counts as no positions: a lost move is the smaller harm.
async function windowPositionsReadable (): Promise<boolean> {
  try {
    return await sbp('dez.native/gdkBackend') !== 'wayland'
  } catch (error) {
    console.error('Failed to read the GDK backend:', error)
    return false
  }
}

// `geometry` with the place that the store holds in place of its own, or
// with no place when the store holds none; the next restore then centers the
// window.
function withStoredPosition (geometry: WindowGeometry): WindowGeometry {
  const { width, height, maximized } = geometry
  const stored = positionOf((sbp('dez.model/settings/snapshot') as SettingsSnapshot).windowGeometry)
  return { width, height, ...stored, maximized }
}

export default sbp('sbp/selectors/register', {
  // The main window starts hidden (`visible: false` in vulpi.config.json), so
  // it never shows at the default size before it moves to the saved one; on
  // macOS only, main.v shows it at launch, so that it comes to the front.
  // The saved geometry can be from another screen setup, so it is fitted to
  // the monitors there are now. Every path shows the window, also when the
  // restore fails: a window that stays hidden looks like an app that does
  // not start. On Linux and Windows only this selector shows the window, so
  // when the frontend fails before `dez.controller/app/init` runs (for
  // example a compile error in `npm run vulpi dev`), no window shows; read
  // the Vite output. Wayland gives no window positions: there only the size
  // and maximized are restored, and the compositor places the window.
  async 'dez.controller/window/restore' (): Promise<void> {
    if (!isBridgeAvailable()) return
    const appWindow = getCurrentWindow()
    try {
      const saved = (sbp('dez.model/settings/snapshot') as SettingsSnapshot).windowGeometry
      const [rawMonitors, rawPrimary, scale, inner, outer] = await Promise.all([
        appWindow.availableMonitors(),
        appWindow.primaryMonitor(),
        appWindow.scaleFactor(),
        appWindow.innerSize(),
        appWindow.outerSize(),
      ])
      const monitors = rawMonitors.map(toMonitorArea)
      const primary = rawPrimary ? toMonitorArea(rawPrimary) : null
      // On Linux the frame is known only after the window is first shown;
      // until then GTK reports an unallocated 1x1 viewport while outer holds
      // the default window size. Guard against that unallocated read so it
      // never inflates the frame and shrinks the window to WINDOW_MIN_SIZE.
      const unallocated = inner.width <= 1 || inner.height <= 1
      const frame = unallocated || outer.width < inner.width || outer.height < inner.height
        ? { width: 0, height: 0 }
        : {
            width: (outer.width - inner.width) / scale,
            height: (outer.height - inner.height) / scale,
          }
      // The saved position is in logical points on macOS and in physical px
      // on the other platforms: each is the one space that the window system
      // uses for all screens. On macOS, `setPosition` converts physical px
      // with the scale factor of the screen that the window is on now, not
      // that of the saved place, and a window that was never shown reads a
      // scale factor of 1, also on a Retina screen: the window opened at
      // twice its saved position. Points need no scale factor.
      // With nothing saved, the default size from vulpi.config.json is centered.
      const placement = fitWindowGeometry(
        saved
          ? { width: saved.width, height: saved.height, position: positionOf(saved), maximized: saved.maximized }
          : {
              width: unallocated ? 900 : inner.width / scale,
              height: unallocated ? 700 : inner.height / scale,
              position: null,
              maximized: false,
            },
        {
          monitors: isMacPlatform ? monitors.map(workAreaInPoints) : monitors,
          primary: isMacPlatform && primary ? workAreaInPoints(primary) : primary,
          minSize: WINDOW_MIN_SIZE,
          frame,
        },
      )
      // The position goes after the size, so that a resize cannot move the
      // window after it is placed.
      await appWindow.setSize(placement.width, placement.height, true)
      restoredSize = { width: Math.round(placement.width), height: Math.round(placement.height) }
      decorationExtent = null
      if (placement.position) {
        const { x, y } = placement.position
        await appWindow.setPosition(x, y, isMacPlatform)
        lastNormalGeometry = { ...restoredSize, ...placement.position, maximized: false }
      }
      if (placement.maximized) await appWindow.maximize()
    } catch (error) {
      console.error('Failed to restore the window size and position:', error)
    } finally {
      try {
        await appWindow.show()
        await appWindow.setFocus()
      } catch (error) {
        console.error('Failed to show the window:', error)
      }
    }
  },

  // Saves the window geometry into the settings store once at the start, so
  // the store holds the real geometry after the restore, and then after each
  // move and resize; the settings persistence writes it to app_state.json.
  'dez.controller/window/startTracking' (): void {
    if (!isBridgeAvailable() || stopWindowTracking) return
    const appWindow = getCurrentWindow()
    const positionsReadable = windowPositionsReadable()
    const setWindowGeometry = async (geometry: WindowGeometry): Promise<void> => {
      sbp('dez.model/settings/setWindowGeometry', await positionsReadable ? geometry : withStoredPosition(geometry))
    }
    // A drag sends many events; only the geometry at its end is saved.
    const saveGeometry = debounce(async () => {
      try {
        // A fullscreen size is not one to open with, and the store already
        // holds the geometry from before it. `appWindow.isFullscreen()`
        // misses a fullscreen that the Linux window manager makes; see
        // `is_window_fullscreen` in commands.v. No e2e spec covers this:
        // only a window manager makes such a fullscreen, and CI has none.
        if (await appWindow.isMinimized() || await sbp('dez.native/isWindowFullscreen')) return
        if (await appWindow.isMaximized()) {
          if (lastNormalGeometry) await setWindowGeometry({ ...lastNormalGeometry, maximized: true })
          return
        }
        const [size, physicalPosition, scale] = await Promise.all([
          appWindow.innerSize(),
          appWindow.outerPosition(),
          appWindow.scaleFactor(),
        ])
        // macOS positions are in points times the window's scale factor,
        // so this division gives the points back.
        const position = isMacPlatform
          ? { x: physicalPosition.x / scale, y: physicalPosition.y / scale }
          : physicalPosition
        const width = Math.round(size.width / scale)
        const height = Math.round(size.height / scale)
        // The first read comes at least 500 ms after the restore showed the
        // window, when the window usually has the size that the restore set.
        // A window that opens maximized gets the extent at its unmaximize,
        // which returns it to that size. A smaller read (the window manager
        // made the window smaller) gives no extent.
        decorationExtent ??= {
          width: decorationExtentOf(width, restoredSize?.width),
          height: decorationExtentOf(height, restoredSize?.height),
        }
        lastNormalGeometry = {
          width: width - decorationExtent.width,
          height: height - decorationExtent.height,
          x: Math.round(position.x),
          y: Math.round(position.y),
          maximized: false,
        }
        await setWindowGeometry(lastNormalGeometry)
      } catch (error) {
        console.error('Failed to read the window size and position:', error)
      }
    }, 500)
    const unlisteners: Array<() => void> = []
    try {
      unlisteners.push(appWindow.onMoved(() => saveGeometry()))
      unlisteners.push(appWindow.onResized(() => saveGeometry()))
    } catch (error) {
      console.error('Failed to track the window size and position:', error)
    }
    saveGeometry()
    stopWindowTracking = () => {
      // A pending save is dropped, so a move just before quit can be lost.
      saveGeometry.clear()
      for (const unlisten of unlisteners) unlisten()
    }
  },

  'dez.controller/window/stopTracking' (): void {
    stopWindowTracking?.()
    stopWindowTracking = null
  },
})
