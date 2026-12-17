import sbp from '@sbp/sbp'
import { watch } from 'vue'
import { isBridgeAvailable, type Unsubscribe } from '@vulpi-apps/api'
import {
  Menu,
  PredefinedMenuItem,
  onMenuAction,
  popupMenu,
  setAccelerator,
  type MenuItem,
} from '@vulpi-apps/plugin-menu'
import { getCurrentWindow } from '@vulpi-apps/window'
import type { AssetExport } from '../model/chat/assetExport'
import type { ConversationInfo } from '../model/state'
import { currentShortcutPlatform, findShortcut, shortcutAccelerator, type Shortcut, type ShortcutId } from '../model/shortcuts'
import { conversationWorkFolder } from '../model/tools/conversationWork'
import { isMacPlatform } from '../utils/platform'
import { DEZ_REPO_URL } from '../utils/dezLinks'

// The item of the asset menu and of the tab menu that shows a file.
const REVEAL_ITEM = 'Reveal in File Manager'

interface MenuItemHandleOptions {
  text: string
  accelerator?: string
  enabled?: boolean
  action?: () => void
}

interface MenuItemHandle {
  id: string
  item: MenuItem
}

let nextMenuItemSeq = 0
const menuItemActions = new Map<string, () => void>()
let lastPopupActionIds: string[] = []
let menuActionUnsubscribe: Unsubscribe | null = null

function ensureMenuActionListener (): void {
  if (menuActionUnsubscribe) return
  menuActionUnsubscribe = onMenuAction((ev) => {
    menuItemActions.get(ev.id)?.()
  })
}

function createMenuItemHandle (options: MenuItemHandleOptions, trackPopup = false): MenuItemHandle {
  const id = `dez-menu-${++nextMenuItemSeq}`
  if (options.action) {
    menuItemActions.set(id, options.action)
    if (trackPopup) lastPopupActionIds.push(id)
  }
  return {
    id,
    item: {
      kind: 'action',
      id,
      label: options.text,
      enabled: options.enabled ?? true,
      ...(options.accelerator ? { accelerator: options.accelerator } : {}),
    },
  }
}

// The menu items of the editable shortcuts, with the accelerator that each
// one has now, so that a key change can update them.
const shortcutMenuItems = new Map<ShortcutId, { id: string, accelerator: string | null }>()

// Set while a row of Settings › Shortcuts records a key. On Linux GTK takes
// a menu accelerator before the page sees the key, so every shortcut item
// then has no accelerator, and the recorder gets Ctrl+W instead of the menu
// closing the tab.
let acceleratorsSuspended = false

// The menu accelerator of the key that action `id` has now. The create path
// and the update path both use it, so they always agree.
function menuAccelerator (shortcuts: readonly Shortcut[], id: ShortcutId): string | null {
  return shortcutAccelerator(findShortcut(shortcuts, id).key, currentShortcutPlatform)
}

// A menu item that runs an editable shortcut, with the shortcut's key as its
// accelerator. A key that a menu cannot take gets none (see
// `shortcutAccelerator`): bare Esc, for example, stops the stream on the
// page, but on Linux GTK would take it before the page, so Esc could no
// longer close find, the dropdowns or the modals.
function shortcutMenuItem (shortcuts: readonly Shortcut[], id: ShortcutId, options: Omit<MenuItemHandleOptions, 'accelerator'>): MenuItem {
  const accelerator = menuAccelerator(shortcuts, id)
  const handle = createMenuItemHandle(accelerator ? { ...options, accelerator } : options)
  shortcutMenuItems.set(id, { id: handle.id, accelerator })
  return handle.item
}

// Gives each shortcut menu item the accelerator of its action's current key.
// It runs in an event queue, so that updates apply in order. A failed set
// can leave the old key on the item, so the item then gets no accelerator;
// the page handlers still run the action with the new key.
async function updateAccelerators (): Promise<void> {
  const shortcuts = sbp('dez.model/settings/shortcuts') as readonly Shortcut[]
  for (const [id, entry] of shortcutMenuItems) {
    const accelerator = acceleratorsSuspended ? null : menuAccelerator(shortcuts, id)
    if (accelerator === entry.accelerator) continue
    try {
      await setAccelerator(entry.id, accelerator ?? '')
      entry.accelerator = accelerator
    } catch (error) {
      console.error(`Failed to set the menu accelerator ${accelerator} of the "${id}" shortcut:`, error)
      await setAccelerator(entry.id, '').catch((clearError: unknown) => {
        console.error(`Failed to clear the menu accelerator of the "${id}" shortcut:`, clearError)
      })
      entry.accelerator = null
    }
  }
}

let menuInstalled = false

// Pops up a context menu of `items` at the pointer. The popups take turns
// in one queue. `name` names the menu in the log of a failure.
function popupContextMenu (name: string, optionsList: Array<MenuItemHandleOptions | 'separator'>): Promise<void> {
  return sbp('okTurtles.eventQueue/queueEvent', 'dez.controller/menu/context', async () => {
    ensureMenuActionListener()
    for (const oldId of lastPopupActionIds) {
      menuItemActions.delete(oldId)
    }
    lastPopupActionIds = []
    const items: MenuItem[] = optionsList.map((entry) =>
      entry === 'separator' ? PredefinedMenuItem.Separator() : createMenuItemHandle(entry, true).item
    )
    try {
      await popupMenu(items)
    } catch (error) {
      console.error(`Failed to show the ${name} menu:`, error)
    }
  })
}

export default sbp('sbp/selectors/register', {
  // The native menubar, with an item for every app shortcut. Each item calls
  // the same selector as its key handler (`useKeyboardShortcuts.ts` or an
  // editor keymap through `dez.editor/runKeyBinding`), so a key does the
  // same thing whichever path gets it: on Linux a menu accelerator takes the
  // key before the page sees it; on macOS the page sees it first and the
  // menu gets only keys that the page did not handle. The keys are the
  // current keys of `dez.model/settings/shortcuts`, and the accelerators
  // follow a key change; Settings › Shortcuts lists every action of the
  // registry (`src/model/shortcuts.ts`) by itself.
  async 'dez.controller/menu/install' (): Promise<void> {
    // `npm run dev` runs in a plain browser, which has no native menu.
    if (menuInstalled || !isBridgeAvailable()) return
    menuInstalled = true
    ensureMenuActionListener()
    const checkForUpdates = createMenuItemHandle({
      text: 'Check for Updates…',
      action: () => void sbp('dez.controller/checkForUpdates'),
    }).item
    // macOS gets no icon: AppKit's About panel shows the app icon by itself.
    const aboutIconPath = isMacPlatform
      ? undefined
      : await (sbp('dez.native/resourcePath', 'icons/128x128.png') as Promise<string>).catch(() => 'src-vulpi/icons/128x128.png')
    const about = PredefinedMenuItem.About({
      label: 'About Dez',
      appName: 'Dez',
      version: __APP_VERSION__,
      website: DEZ_REPO_URL,
      ...(aboutIconPath ? { iconPath: aboutIconPath } : {}),
    })

    try {
      shortcutMenuItems.clear()
      const shortcuts = sbp('dez.model/settings/shortcuts') as readonly Shortcut[]
      const settings = shortcutMenuItem(shortcuts, 'settings', {
        text: 'Settings…',
        action: () => sbp('dez.model/settings/toggle'),
      })
      const help: MenuItem = {
        kind: 'submenu',
        id: 'help-menu',
        label: 'Help',
        role: 'help_menu',
        children: [
          createMenuItemHandle({ text: 'Dez Help', action: () => sbp('dez.model/settings/helpOpen') }).item,
          createMenuItemHandle({ text: 'Keyboard Shortcuts', action: () => sbp('dez.model/settings/open', 'shortcuts') }).item,
          createMenuItemHandle({ text: 'Dez on GitHub', action: () => sbp('dez.controller/openUrl', DEZ_REPO_URL) }).item,
          PredefinedMenuItem.Separator(),
          createMenuItemHandle({
            text: 'Developer Console',
            action: () => {
              sbp('dez.native/openDevtools').catch((error: unknown) => console.error('Failed to open the developer console:', error))
            },
          }).item,
          ...(isMacPlatform ? [] : [PredefinedMenuItem.Separator(), checkForUpdates, about]),
        ],
      }
      const windowMenu: MenuItem = {
        kind: 'submenu',
        id: 'window-menu',
        label: 'Window',
        role: 'window_menu',
        children: [
          ...(isMacPlatform
            ? [
                createMenuItemHandle({ text: 'Minimize', action: () => void getCurrentWindow().minimize() }).item,
                createMenuItemHandle({ text: 'Zoom', action: () => void getCurrentWindow().maximize() }).item,
                PredefinedMenuItem.Separator(),
              ]
            : []),
          shortcutMenuItem(shortcuts, 'previousTab', { text: 'Previous Tab', action: () => sbp('dez.controller/goToTab', { step: -1 }) }),
          shortcutMenuItem(shortcuts, 'nextTab', { text: 'Next Tab', action: () => sbp('dez.controller/goToTab', { step: 1 }) }),
          PredefinedMenuItem.Separator(),
          ...([1, 2, 3, 4, 5, 6, 7, 8, 9] as const).map((n) => shortcutMenuItem(shortcuts, `goToTab${n}`, {
            text: `Tab ${n}`,
            action: () => sbp('dez.controller/goToTab', { index: n - 1 }),
          })),
        ],
      }
      const items: MenuItem[] = [
        ...(isMacPlatform
          ? [{
              kind: 'submenu' as const,
              id: 'app-menu',
              label: 'Dez',
              children: [
                about,
                checkForUpdates,
                PredefinedMenuItem.Separator(),
                settings,
                PredefinedMenuItem.Separator(),
                PredefinedMenuItem.Services(),
                PredefinedMenuItem.Separator(),
                PredefinedMenuItem.Hide('Hide Dez'),
                PredefinedMenuItem.HideOthers(),
                PredefinedMenuItem.ShowAll(),
                PredefinedMenuItem.Separator(),
                PredefinedMenuItem.Quit('Quit Dez'),
              ],
            }]
          : []),
        {
          kind: 'submenu',
          id: 'file-menu',
          label: 'File',
          children: [
            shortcutMenuItem(shortcuts, 'newTab', { text: 'New Tab', action: () => sbp('dez.controller/newTab') }),
            shortcutMenuItem(shortcuts, 'reopenClosedTab', { text: 'Reopen Closed Tab', action: () => sbp('dez.model/tabs/reopenClosed') }),
            PredefinedMenuItem.Separator(),
            shortcutMenuItem(shortcuts, 'saveAs', {
              text: 'Save As Markdown…',
              action: () => void sbp('dez.controller/saveConversationAs', sbp('dez.model/tabs/activeId')),
            }),
            PredefinedMenuItem.Separator(),
            shortcutMenuItem(shortcuts, 'closeTab', {
              text: 'Close Tab',
              action: () => void sbp('dez.controller/closeTab', sbp('dez.model/tabs/activeId'), { panelFirst: true }),
            }),
            // Closing the last window exits, as the window close button does.
            ...(isMacPlatform
              ? []
              : [
                  PredefinedMenuItem.Separator(),
                  shortcutMenuItem(shortcuts, 'quit', {
                    text: 'Quit',
                    action: () => {
                      getCurrentWindow().close().catch((error) => console.error('Failed to close the window:', error))
                    },
                  }),
                ]),
          ],
        },
        {
          kind: 'submenu',
          id: 'edit-menu',
          label: 'Edit',
          children: [
            shortcutMenuItem(shortcuts, 'undo', { text: 'Undo', action: () => sbp('dez.editor/runKeyBinding', 'undo', 'undo') }),
            shortcutMenuItem(shortcuts, 'redo', { text: 'Redo', action: () => sbp('dez.editor/runKeyBinding', 'redo', 'redo') }),
            PredefinedMenuItem.Separator(),
            PredefinedMenuItem.Cut(),
            PredefinedMenuItem.Copy(),
            shortcutMenuItem(shortcuts, 'copyMarkdown', { text: 'Copy Markdown', action: () => sbp('dez.editor/copyMarkdown') }),
            PredefinedMenuItem.Paste(),
            isMacPlatform
              ? PredefinedMenuItem.SelectAll()
              : shortcutMenuItem(shortcuts, 'selectAll', {
                  text: 'Select All',
                  action: () => sbp('dez.editor/runKeyBinding', 'selectAll', 'selectAll'),
                }),
            PredefinedMenuItem.Separator(),
            shortcutMenuItem(shortcuts, 'deleteLine', {
              text: 'Delete Line',
              action: () => sbp('dez.editor/runKeyBinding', 'deleteLine', 'none'),
            }),
            shortcutMenuItem(shortcuts, 'duplicateLine', {
              text: 'Duplicate Line',
              action: () => sbp('dez.editor/runKeyBinding', 'duplicateLine', 'none'),
            }),
            PredefinedMenuItem.Separator(),
            shortcutMenuItem(shortcuts, 'find', { text: 'Find…', action: () => sbp('dez.editor/openFind') }),
            shortcutMenuItem(shortcuts, 'findNext', { text: 'Find Next', action: () => sbp('dez.editor/selectFindMatch', 'next') }),
            shortcutMenuItem(shortcuts, 'findPrevious', { text: 'Find Previous', action: () => sbp('dez.editor/selectFindMatch', 'previous') }),
            ...(isMacPlatform ? [] : [PredefinedMenuItem.Separator(), settings]),
          ],
        },
        {
          kind: 'submenu',
          id: 'conversation-menu',
          label: 'Conversation',
          children: [
            shortcutMenuItem(shortcuts, 'submit', { text: 'Send', action: () => sbp('dez.editor/runKeyBinding', 'submit') }),
            shortcutMenuItem(shortcuts, 'stop', { text: 'Stop', action: () => sbp('dez.stream/stop', sbp('dez.model/tabs/activeId')) }),
            shortcutMenuItem(shortcuts, 'newMessage', {
              text: 'New Message',
              action: () => sbp('dez.editor/runKeyBinding', 'newMessage', 'insertLineBreak'),
            }),
            PredefinedMenuItem.Separator(),
            shortcutMenuItem(shortcuts, 'addCursorAbove', {
              text: 'Add Cursor Above',
              action: () => sbp('dez.editor/runKeyBinding', 'addCursorAbove', 'none'),
            }),
            shortcutMenuItem(shortcuts, 'addCursorBelow', {
              text: 'Add Cursor Below',
              action: () => sbp('dez.editor/runKeyBinding', 'addCursorBelow', 'none'),
            }),
          ],
        },
        {
          kind: 'submenu',
          id: 'view-menu',
          label: 'View',
          children: [
            shortcutMenuItem(shortcuts, 'history', { text: 'History', action: () => sbp('dez.model/settings/historyToggle') }),
            PredefinedMenuItem.Separator(),
            shortcutMenuItem(shortcuts, 'increaseFontSize', {
              text: 'Increase Font Size',
              action: () => sbp('dez.model/settings/changeEditorFontSize', 1),
            }),
            shortcutMenuItem(shortcuts, 'decreaseFontSize', {
              text: 'Decrease Font Size',
              action: () => sbp('dez.model/settings/changeEditorFontSize', -1),
            }),
          ],
        },
        windowMenu,
        help,
      ]
      const menu = await Menu.new(items)
      await menu.setAsAppMenu()
      // `immediate` also applies a key change made while the menu was built.
      watch(() => sbp('dez.model/settings/shortcuts') as readonly Shortcut[], () => {
        void sbp('okTurtles.eventQueue/queueEvent', 'dez.controller/menu/accelerators', updateAccelerators)
      }, { immediate: true })
    } catch (error) {
      menuInstalled = false
      console.error('Failed to install the app menu:', error)
    }
  },

  // Removes every shortcut menu accelerator while `suspended` is true, and
  // gives them back after; see `acceleratorsSuspended`. Without the menu
  // (`npm run dev`) there is nothing to change.
  'dez.controller/menu/suspendAccelerators' (suspended: boolean): Promise<void> {
    acceleratorsSuspended = suspended
    return sbp('okTurtles.eventQueue/queueEvent', 'dez.controller/menu/accelerators', updateAccelerators)
  },

  // The context menu of an image, a clip, a font, or an app in the editor,
  // at the pointer.
  'dez.controller/menu/popupAsset' ({ file, export: asset }: { file: string | null, export?: AssetExport | null }): Promise<void> {
    if (!isBridgeAvailable()) return Promise.resolve()
    const items: MenuItemHandleOptions[] = [file === null
      ? { text: REVEAL_ITEM, enabled: false }
      : { text: REVEAL_ITEM, action: () => void sbp('dez.controller/revealInFileManager', file) }]
    if (asset !== undefined) {
      items.push(asset === null
        ? { text: 'Export…', enabled: false }
        : { text: 'Export…', action: () => void sbp('dez.controller/exportAsset', asset) })
    }
    return popupContextMenu('asset', items)
  },

  // The context menu of a tab, at the pointer.
  'dez.controller/menu/popupTab' (tabId: string): Promise<void> {
    if (!isBridgeAvailable()) return Promise.resolve()
    const conversation = sbp('dez.model/tabs/conversationInfo', tabId) as ConversationInfo | null
    const openWork = 'Open Work Folder'
    const remove = 'Delete…'
    return popupContextMenu('tab', conversation === null
      ? [{ text: REVEAL_ITEM, enabled: false }, { text: openWork, enabled: false }, 'separator', { text: remove, enabled: false }]
      : [
          { text: REVEAL_ITEM, action: () => void sbp('dez.controller/revealConversation', tabId) },
          conversationWorkFolder(conversation.id) === null
            ? { text: openWork, enabled: false }
            : { text: openWork, action: () => void sbp('dez.controller/openAppFolder', { conversation: conversation.id }) },
          'separator',
          { text: remove, action: () => void sbp('dez.controller/deleteConversation', conversation.id, { confirmTitle: conversation.title }) },
        ])
  },
})
