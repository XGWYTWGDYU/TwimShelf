// What the page may know about and ask of the desktop app (nothing more is exposed): the
// platform, the system's own menus (context menus and the menu bar, so they are the real ones),
// the window's chrome while the media viewer covers it, and showing a file in the file manager.
const { contextBridge, ipcRenderer } = require('electron');

const menuListeners = new Set();
ipcRenderer.on('app-menu', (_e, id) => { for (const f of menuListeners) f(id); });

const meta = ipcRenderer.sendSync('desktop-meta') || {};

contextBridge.exposeInMainWorld('twimshelf', {
  desktop: true,
  platform: process.platform,
  arch: meta.arch || 'x64',
  appVersion: meta.appVersion || '',
  updateRepo: meta.updateRepo || '',
  /** This app's icon as a data URL (web/electron/icon.png, committed beside main.cjs), or ''. */
  appIcon: meta.icon || '',
  /** A context menu at the pointer: [{id, label, enabled, checked, danger, children}] or 'separator'.
   *  Resolves to the chosen item's id, or null when the menu was dismissed. */
  popupMenu: (items, x, y) => ipcRenderer.invoke('popup-menu', items, x, y),
  /** The menu bar: [{label, items: [{id, label, accel, role, enabled, checked}]}]. */
  setAppMenu: (menus) => ipcRenderer.send('set-app-menu', menus),
  onAppMenu: (f) => { menuListeners.add(f); return () => menuListeners.delete(f); },
  /** The viewer covers the window: no window buttons (macOS); light ones where they are over the
   *  media, which is on black (Linux). */
  setViewerMode: (on, overMedia) => ipcRenderer.send('viewer-mode', !!on, !!overMedia),
  toggleFullScreen: () => ipcRenderer.send('toggle-fullscreen'),
  saveFile: (url, name, keepEarlier) => ipcRenderer.invoke('save-file', url, name, keepEarlier === true),
  showItemInFolder: (path) => ipcRenderer.send('show-item', String(path)),
  dragFiles: (paths, picture) => ipcRenderer.send('drag-files', Array.from(paths, String), String(picture)),
  openPath: (path) => ipcRenderer.invoke('open-path', String(path)),
  focusWindow: () => ipcRenderer.send('focus-window'),
  getMascotEnabled: () => ipcRenderer.invoke('get-mascot-enabled'),
  setMascotEnabled: (enabled) => ipcRenderer.invoke('set-mascot-enabled', !!enabled),
  getLoginItem: () => ipcRenderer.invoke('get-login-item'),
  setLoginItem: (enabled) => ipcRenderer.invoke('set-login-item', !!enabled),
  getKeepRunning: () => ipcRenderer.invoke('get-keep-running'),
  setKeepRunning: (on) => ipcRenderer.invoke('set-keep-running', !!on),
  getUpdatePrefs: () => ipcRenderer.invoke('get-update-prefs'),
  setUpdatePrefs: (prefs) => ipcRenderer.invoke('set-update-prefs', prefs),
  /** Puts a downloaded update in place: { replaced: true } when this AppImage was replaced
   *  (reopen to use it), else { replaced: false, path } (a file shown in the file manager). */
  installUpdate: (serverFile) => ipcRenderer.invoke('install-update', String(serverFile)),
  relaunch: () => ipcRenderer.invoke('relaunch'),
});
