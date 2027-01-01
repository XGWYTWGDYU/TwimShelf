// The TwimShelf desktop app (Linux; a macOS build exists for testing only): starts the bundled
// TwimShelf server on 127.0.0.1 with a token only this app knows, and shows the React app the
// server serves. The window and the web page are the same code; only the server is local.
const { app, BrowserWindow, Menu, dialog, ipcMain, nativeImage, nativeTheme, powerMonitor, screen, session, shell } = require('electron');
const { spawn } = require('node:child_process');
const crypto = require('node:crypto');
const fs = require('node:fs');
const net = require('node:net');
const os = require('node:os');
const path = require('node:path');
const { Readable } = require('node:stream');
const { pipeline } = require('node:stream/promises');

// what the app is called, its id and its version: package.json (builder.cjs adds updateRepo to a
// packaged one); icon.png is committed beside this file
const product = require('./package.json');
const name = product.productName;
const icon = path.join(__dirname, 'icon.png');
app.setName(name);
if (process.platform === 'linux') app.setDesktopName(`${product.appId}.desktop`);
app.setAboutPanelOptions({
  applicationName: name,
  applicationVersion: app.getVersion(),
  ...(fs.existsSync(icon) ? { iconPath: icon } : {}),
});

if (!app.requestSingleInstanceLock()) app.exit(0);

let server = null;
let win = null;
/** The library's log of the app's problems (it is in the diagnostics the user can export). */
let problemLog = '';

/** Writes a problem of the desktop app down, as the core writes the page's. */
function recordProblem(area, message) {
  console.error(`${area}: ${message}`);
  if (!problemLog) return;
  try {
    fs.mkdirSync(path.dirname(problemLog), { recursive: true });
    fs.appendFileSync(problemLog, `${JSON.stringify({ t: Date.now() / 1000, level: 'error', cat: area, msg: String(message).slice(0, 4000) })}\n`);
  } catch { /* nowhere to write it */ }
}
process.on('unhandledRejection', (e) => recordProblem('desktop', e?.stack ?? e));
// (Electron shows its own message for an uncaught error only while nothing listens)
process.on('uncaughtException', (e) => {
  recordProblem('desktop', e?.stack ?? e);
  dialog.showErrorBox(name, e?.message ?? String(e));
});
app.on('child-process-gone', (_e, d) => { if (d.reason !== 'clean-exit') recordProblem('desktop', `${d.type} process ended: ${d.reason} (${d.exitCode})`); });

/** Where the data lives. Linux: where the Flutter app kept it, so an upgrade finds the library. */
function dataPaths() {
  // development and tests: a library given explicitly
  if (process.env.TL_DATA) return { TL_DATA: process.env.TL_DATA };
  if (process.platform === 'linux') {
    const share = process.env.XDG_DATA_HOME || path.join(os.homedir(), '.local', 'share');
    // the Flutter app's data: the folder its owner chose (location.json), or its default one
    let flutter = path.join(share, product.appId);
    try {
      const config = process.env.XDG_CONFIG_HOME || path.join(os.homedir(), '.config');
      const chosen = JSON.parse(fs.readFileSync(path.join(config, 'twimshelf', 'location.json'), 'utf8')).path;
      if (typeof chosen === 'string' && fs.existsSync(path.join(chosen, 'Library'))) flutter = chosen;
    } catch { /* no folder was chosen */ }
    const data = path.join(share, 'TwimShelf');
    const env = { TL_DATA: data };
    if (flutter && fs.existsSync(path.join(flutter, 'Library'))) {
      env.TL_LIBRARY = path.join(flutter, 'Library');
      if (fs.existsSync(path.join(flutter, 'Models'))) env.TL_MODELS = path.join(flutter, 'Models');
    }
    return env;
  }
  // the macOS test build: a folder of its own, never the native app's library
  return { TL_DATA: path.join(app.getPath('appData'), 'TwimShelf Electron Test') };
}

function freePort(wanted = 0) {
  return new Promise((resolve, reject) => {
    const s = net.createServer();
    s.once('error', reject);
    s.listen(wanted, '127.0.0.1', () => { const { port } = s.address(); s.close(() => resolve(port)); });
  });
}

/** The same port as last time when it is free: the page's settings (kept per address) and the
 *  browser extension's pairing stay valid from one start to the next. */
async function steadyPort(data) {
  const file = path.join(data, 'desktop-port');
  let last = 0;
  try { last = Number(fs.readFileSync(file, 'utf8')) || 0; } catch { /* the first start */ }
  const port = last >= 1024 && last <= 65535 ? await freePort(last).catch(() => freePort()) : await freePort();
  if (port !== last) fs.writeFileSync(file, String(port));
  return port;
}

function serverBinary() {
  if (process.env.TL_SERVER_BIN) return process.env.TL_SERVER_BIN;
  const name = process.platform === 'win32' ? 'twimshelf-server.exe' : 'twimshelf-server';
  return path.join(process.resourcesPath, 'server', name);
}

function webFolder() {
  return process.env.TL_WEB || path.join(process.resourcesPath, 'web');
}

/** What the app takes besides the library, for 存储空间. */
function applicationPaths() {
  const runtime = process.platform === 'darwin'
    ? [path.resolve(process.execPath, '../../..')]
    : [process.execPath, process.resourcesPath];
  if (!app.isPackaged) return [...runtime, app.getAppPath(), serverBinary(), webFolder()];
  if (process.platform !== 'linux') return runtime;
  // (with the page's own storage and caches, which Chromium keeps outside the data folder)
  return [...(process.env.APPIMAGE ? [process.env.APPIMAGE] : runtime), app.getPath('userData')];
}

async function startServer() {
  const paths = dataPaths();
  fs.mkdirSync(paths.TL_DATA, { recursive: true });
  problemLog = path.join(paths.TL_LIBRARY ?? path.join(paths.TL_DATA, 'library'), 'logs', 'app.log');
  const port = await steadyPort(paths.TL_DATA);
  const token = crypto.randomBytes(32).toString('hex');
  const env = {
    ...process.env, ...paths, TL_PORT: String(port), TL_WEB: webFolder(), TL_DESKTOP_TOKEN: token,
    TL_DESKTOP_APP_PATHS: JSON.stringify(applicationPaths()),
    TL_DEVICE_NAME: `TwimShelf · ${os.hostname()}`,
  };
  const log = fs.openSync(path.join(env.TL_DATA, 'desktop-server.log'), 'a');
  // its standard input stays open while this app lives: the server ends when it closes
  server = spawn(serverBinary(), [], { env, stdio: ['pipe', log, log] });
  fs.closeSync(log);
  // the binary missing or blocked (an antivirus): said, instead of an uncaught error
  server.on('error', (e) => {
    recordProblem('desktop', `server could not start: ${e.message}`);
    server = null;
    if (!app.isQuitting) { dialog.showErrorBox('TwimShelf', e.message); app.isQuitting = true; app.quit(); }
  });
  server.on('exit', (code) => {
    server = null;
    if (!app.isQuitting) { recordProblem('desktop', `server ended (${code})`); app.quit(); }
  });
  const base = `http://127.0.0.1:${port}`;
  for (let i = 0; i < 200; i++) {
    // answered with this start's token: our server, not something else on that port
    try { const r = await fetch(`${base}/api/info`, { headers: { cookie: `tl_desktop=${token}` } }); if (r.ok) return { base, token }; } catch { /* not yet */ }
    await new Promise((r) => setTimeout(r, 50));
  }
  throw new Error('the server did not start');
}

const startedHidden = process.argv.includes('--autostart');

function boundsFile() { return path.join(dataPaths().TL_DATA, 'window-bounds.json'); }

function loadBounds() {
  try {
    const b = JSON.parse(fs.readFileSync(boundsFile(), 'utf8'));
    if (!b || !Number.isFinite(b.width) || !Number.isFinite(b.height)) return null;
    const width = Math.max(720, Math.round(b.width));
    const height = Math.max(480, Math.round(b.height));
    if (Number.isFinite(b.x) && Number.isFinite(b.y)) {
      const rect = { x: Math.round(b.x), y: Math.round(b.y), width, height };
      const area = screen.getDisplayMatching(rect).workArea;
      const visible = rect.x + rect.width > area.x + 80 && rect.x < area.x + area.width - 80
        && rect.y + rect.height > area.y + 80 && rect.y < area.y + area.height - 80;
      if (visible) return { ...rect, maximized: !!b.maximized };
    }
    return { width, height, maximized: !!b.maximized };
  } catch { return null; }
}

function saveBounds(w) {
  if (!w || w.isDestroyed() || w.isFullScreen()) return;
  try {
    const maximized = w.isMaximized();
    const rect = maximized ? w.getNormalBounds() : w.getBounds();
    fs.writeFileSync(boundsFile(), JSON.stringify({ ...rect, maximized }));
  } catch { /* ignore */ }
}

// Launch at Login: Linux uses an XDG autostart .desktop entry (~/.config/autostart/);
// macOS test builds fall back to Electron's openAtLogin. Never used in Docker/Web.
function autostartFile() {
  const config = process.env.XDG_CONFIG_HOME || path.join(os.homedir(), '.config');
  const id = product.appId;
  return path.join(config, 'autostart', `${id}.desktop`);
}

function getLoginItem() {
  if (process.platform === 'linux') return fs.existsSync(autostartFile());
  if (process.platform === 'darwin') return app.getLoginItemSettings().openAtLogin;
  return false;
}

function setLoginItem(enabled) {
  if (process.platform === 'linux') {
    const file = autostartFile();
    if (!enabled) {
      fs.rmSync(file, { force: true });
      return false;
    }
    fs.mkdirSync(path.dirname(file), { recursive: true });
    const execPath = (process.env.APPIMAGE || process.execPath).replace(/(["\\`$])/g, '\\$1');
    const id = product.appId;
    const desktop = [
      '[Desktop Entry]',
      'Type=Application',
      `Name=${name}`,
      `Exec="${execPath}" --autostart`,
      `Icon=${id}`,
      'Terminal=false',
      'X-GNOME-Autostart-enabled=true',
      '',
    ].join('\n');
    fs.writeFileSync(file, desktop, 'utf8');
    return true;
  }
  if (process.platform === 'darwin') {
    app.setLoginItemSettings({ openAtLogin: !!enabled, openAsHidden: true });
    return app.getLoginItemSettings().openAtLogin;
  }
  return false;
}

/** 关闭窗口后继续运行. Before it had a switch, it came with opening at login: that is what it starts as. */
function keepRunningFile() { return path.join(dataPaths().TL_DATA, 'keep-running'); }
function keepRunning() {
  try { return fs.readFileSync(keepRunningFile(), 'utf8') === 'true'; } catch { return setKeepRunning(getLoginItem()); }
}
function setKeepRunning(on) {
  try { fs.writeFileSync(keepRunningFile(), String(on)); } catch (e) { recordProblem('desktop', `keep running: ${e.message}`); }
  return on;
}

/** Tells the server how long nobody has touched the keyboard and the mouse (仅在空闲时标记): often while
 *  that is wanted, so that tagging makes way at once. Chromium asks X11 or the Wayland desktop. */
function reportIdle(base, token) {
  const report = async () => {
    let wanted = false;
    try {
      const r = await fetch(`${base}/api/ai/idle`, {
        method: 'POST', headers: { cookie: `tl_desktop=${token}`, 'content-type': 'application/json' },
        body: JSON.stringify({ seconds: Math.max(0, Math.floor(powerMonitor.getSystemIdleTime())) }),
      });
      wanted = r.ok && (await r.json()).wanted === true;
    } catch { /* asked again */ }
    if (!app.isQuitting) setTimeout(report, wanted ? 2000 : 15_000);
  };
  void report();
}

/** The Linux window controls drawn over the toolbar: no plate of their own, symbols in the text colour. */
/** The window's buttons are over the viewer's black. */
let buttonsOnBlack = false;
function overlayColors() {
  return { color: '#00000000', symbolColor: buttonsOnBlack || nativeTheme.shouldUseDarkColors ? '#e8e8ec' : '#1d1d1f', height: 52 };
}

async function createWindow() {
  const { base, token } = await startServer();
  reportIdle(base, token);
  keepRunning();
  await session.defaultSession.cookies.set({ url: base, name: 'tl_desktop', value: token, httpOnly: true, sameSite: 'strict' });
  const mac = process.platform === 'darwin';
  const saved = loadBounds();
  win = new BrowserWindow({
    // as the native window (MacRootViewController: 1180 × 820, the content at least 480 wide)
    width: saved?.width ?? 1180, height: saved?.height ?? 820,
    ...(saved?.x !== undefined && saved?.y !== undefined ? { x: saved.x, y: saved.y } : {}),
    minWidth: 720, minHeight: 480, show: false,
    title: name,
    ...(process.platform !== 'darwin' && fs.existsSync(icon) ? { icon } : {}),
    // No title bar of its own: the page runs up to the window's top edge (浏览's cards scroll
    // under the toolbar). macOS puts its traffic lights in the toolbar; Linux draws the window
    // controls over the toolbar's right end (the page keeps clear of them: Toolbar.css).
    backgroundColor: '#111113',
    titleBarStyle: 'hidden',
    ...(mac ? { trafficLightPosition: { x: 18, y: 18 } } : { autoHideMenuBar: true, titleBarOverlay: overlayColors() }),
    webPreferences: { preload: path.join(__dirname, 'preload.cjs'), contextIsolation: true, sandbox: true, spellcheck: false },
  });
  if (!mac) nativeTheme.on('updated', () => { if (!win.isDestroyed()) win.setTitleBarOverlay(overlayColors()); });
  let saveTimer = null;
  const queueSave = () => {
    clearTimeout(saveTimer);
    saveTimer = setTimeout(() => saveBounds(win), 300);
  };
  win.on('resize', queueSave);
  win.on('move', queueSave);
  win.on('maximize', queueSave);
  win.on('unmaximize', queueSave);
  win.on('close', (e) => {
    clearTimeout(saveTimer);
    saveBounds(win);
    // the local server goes on without the window; opening TwimShelf again shows it
    if (!app.isQuitting && keepRunning()) {
      e.preventDefault();
      win.hide();
    }
  });
  win.once('ready-to-show', () => {
    if (saved?.maximized) win.maximize();
    if (!startedHidden) win.show();
  });
  // an app, not a page: no pinch zoom of the whole window (and the menu bar has no zoom items)
  // the page's process ended (a crash, or no memory left): the page comes back instead of staying white
  let gone = 0;
  win.webContents.on('render-process-gone', (_e, d) => {
    recordProblem('desktop', `page ended: ${d.reason} (${d.exitCode})`);
    if (d.reason !== 'clean-exit' && Date.now() - gone > 10_000) { gone = Date.now(); win?.webContents.reload(); }
  });
  win.on('unresponsive', () => recordProblem('desktop', 'the page stopped answering'));
  win.webContents.on('did-finish-load', () => { win.webContents.setVisualZoomLevelLimits(1, 1); win.webContents.setZoomLevel(0); });
  // links leave the app for the browser; the app stays on its own server
  win.webContents.setWindowOpenHandler(({ url }) => { if (/^https?:/.test(url)) void shell.openExternal(url); return { action: 'deny' }; });
  const stayHere = (e, url) => {
    let origin = '';
    try { origin = new URL(url).origin; } catch { /* not an address */ }
    if (origin !== base) { e.preventDefault(); if (/^https?:/.test(url)) void shell.openExternal(url); }
  };
  win.webContents.on('will-navigate', stayHere);
  win.webContents.on('will-redirect', stayHere);
  await win.loadURL(`${base}/`);
}

/** Whether a message comes from the app's own page. */
const fromPage = (e) => !!win && e.sender === win.webContents;
/** A file that is there and not empty (one that cannot be looked at counts as such). */
const holdsSomething = (file) => fs.promises.stat(file).then((s) => s.size > 0, (error) => error?.code !== 'ENOENT');
ipcMain.handle('save-file', async (e, input, name, keepEarlier) => {
  if (!fromPage(e) || e.senderFrame !== e.sender.mainFrame || typeof input !== 'string' || typeof name !== 'string') {
    throw new Error('common.notDone');
  }
  const url = new URL(input, e.sender.getURL());
  if (url.origin !== new URL(e.sender.getURL()).origin || !url.pathname.startsWith('/f/')) {
    throw new Error('common.notDone');
  }
  const safeName = name.replace(/[\\/:*?"<>|\x00-\x1f]/g, '_');
  const fileName = !safeName || safeName === '.' || safeName === '..' ? 'download' : safeName;
  const { canceled, filePath } = await dialog.showSaveDialog(win, {
    defaultPath: path.join(app.getPath('downloads'), fileName),
  });
  if (canceled || !filePath) return null;
  // an incomplete backup never replaces a file already there (as the core does it: core/src/export.rs)
  if (keepEarlier && await holdsSomething(filePath)) return { kept: true };

  const temporary = path.join(path.dirname(filePath), `.twimshelf-${crypto.randomUUID()}.tmp`);
  try {
    const response = await e.sender.session.fetch(url.href, { credentials: 'include', redirect: 'error' });
    if (!response.ok || !response.body) throw new Error('Download failed');
    await pipeline(Readable.fromWeb(response.body), fs.createWriteStream(temporary, { flags: 'wx' }));
    await fs.promises.rename(temporary, filePath);
    return path.basename(filePath);
  } catch (error) {
    recordProblem('desktop', `save: ${error?.stack ?? error}`);
    throw new Error('common.notDone');
  } finally {
    await fs.promises.rm(temporary, { force: true }).catch(() => {});
  }
});

/** The system menu items the page may ask for. */
const ROLES = new Set(['about', 'hide', 'hideOthers', 'unhide', 'quit', 'close', 'undo', 'redo', 'cut', 'copy', 'paste', 'selectAll', 'minimize', 'zoom', 'front', 'togglefullscreen', 'windowMenu', 'appMenu', 'editMenu', 'viewMenu', 'fileMenu']);
const role = (r) => (ROLES.has(r) ? r : undefined);

// The system's own menus, built from what the page sends (it has the strings in the user's language).
function menuItems(items, resolve) {
  return items.map((it) => {
    if (it === 'separator') return { type: 'separator' };
    const o = { label: String(it.label ?? ''), enabled: it.enabled !== false };
    if (it.checked !== undefined) { o.type = 'checkbox'; o.checked = !!it.checked; }
    if (it.children) o.submenu = menuItems(it.children, resolve);
    else o.click = () => resolve(it.id);
    return o;
  });
}

// The local server uses a different port on each launch, so its browser storage has a new origin.
function mascotPreferenceFile() { return path.join(dataPaths().TL_DATA, 'mascot.enabled'); }
ipcMain.handle('get-mascot-enabled', (e) => {
  if (win?.webContents !== e.sender) return false;
  try { return fs.readFileSync(mascotPreferenceFile(), 'utf8') === 'true'; } catch { return false; }
});
ipcMain.handle('set-mascot-enabled', (e, enabled) => {
  if (win?.webContents !== e.sender || typeof enabled !== 'boolean') return;
  fs.writeFileSync(mascotPreferenceFile(), String(enabled));
});

ipcMain.handle('popup-menu', (e, items, x, y) => new Promise((resolve) => {
  if (!fromPage(e) || !Array.isArray(items) || !Number.isFinite(x) || !Number.isFinite(y)) { resolve(null); return; }
  let chosen = null;
  try {
    const menu = Menu.buildFromTemplate(menuItems(items, (id) => { chosen = id; }));
    menu.popup({ window: win, x: Math.round(x), y: Math.round(y), callback: () => setTimeout(() => resolve(chosen), 0) });
  } catch { resolve(null); }
}));

ipcMain.on('set-app-menu', (e, menus) => {
  if (!fromPage(e) || !Array.isArray(menus)) return;
  const send = (id) => e.sender.send('app-menu', id);
  try {
  const template = menus.map((m) => ({
    label: m.label,
    role: role(m.role),
    submenu: m.items.map((it) => {
      if (it === 'separator') return { type: 'separator' };
      if (it.role) return { role: role(it.role), label: it.label, accelerator: it.accel };
      const o = { label: it.label, accelerator: it.accel, enabled: it.enabled !== false, click: () => send(it.id) };
      if (it.checked !== undefined) { o.type = 'checkbox'; o.checked = !!it.checked; }
      return o;
    }),
  }));
  Menu.setApplicationMenu(Menu.buildFromTemplate(template));
  } catch (error) { console.error(error); }
});

ipcMain.on('viewer-mode', (e, on, overMedia) => {
  if (!fromPage(e)) return;
  const w = win;
  if (w && process.platform !== 'darwin') {
    buttonsOnBlack = !!on && !!overMedia;
    w.setTitleBarOverlay(overlayColors());
  }
  if (w && process.platform === 'darwin') {
    w.setWindowButtonVisibility(!on);
    // showing them again puts them back at the default place: keep them in the 52 pt toolbar
    if (!on && w.setWindowButtonPosition) w.setWindowButtonPosition({ x: 18, y: 18 });
  }
});
ipcMain.on('toggle-fullscreen', (e) => { if (fromPage(e)) win.setFullScreen(!win.isFullScreen()); });
// only what belongs to the app
ipcMain.on('show-item', (e, p) => {
  if (!fromPage(e) || typeof p !== 'string' || !fs.existsSync(p)) return;
  const real = fs.realpathSync(p);
  const inside = Object.values(dataPaths()).some((d) => fs.existsSync(d) && real.startsWith(fs.realpathSync(d) + path.sep));
  if (inside) shell.showItemInFolder(real);
});
// media dragged out of a grid: the system's own drag of the files
ipcMain.on('drag-files', (e, paths, picture) => {
  if (!fromPage(e) || !Array.isArray(paths) || typeof picture !== 'string') return;
  const roots = Object.values(dataPaths()).filter((d) => fs.existsSync(d)).map((d) => fs.realpathSync(d) + path.sep);
  const files = paths.filter((p) => typeof p === 'string' && fs.existsSync(p)).map((p) => fs.realpathSync(p)).filter((p) => roots.some((d) => p.startsWith(d)) && fs.statSync(p).isFile());
  if (!files.length || files.length !== paths.length) return;
  let icon = picture.startsWith('data:image/png;') ? nativeImage.createFromDataURL(picture) : nativeImage.createEmpty();
  if (icon.isEmpty()) icon = nativeImage.createFromPath(path.join(__dirname, 'icon.png')).resize({ width: 64 });
  try { e.sender.startDrag({ file: files[0], files, icon }); } catch (error) { recordProblem('desktop', `drag: ${error?.stack ?? error}`); }
});
ipcMain.handle('open-path', async (e, p) => {
  if (!fromPage(e) || typeof p !== 'string' || !fs.existsSync(p)) return false;
  const real = fs.realpathSync(p);
  const inside = Object.values(dataPaths()).some((d) => fs.existsSync(d) && (real === fs.realpathSync(d) || real.startsWith(fs.realpathSync(d) + path.sep)));
  if (!inside) return false;
  return (await shell.openPath(real)) === '';
});
ipcMain.on('focus-window', (e) => {
  if (!fromPage(e) || !win) return;
  if (!win.isVisible()) win.show();
  if (win.isMinimized()) win.restore();
  win.focus();
});

ipcMain.on('desktop-meta', (e) => {
  e.returnValue = {
    updateRepo: product.updateRepo || process.env.TL_UPDATE_REPO || '',
    appVersion: app.getVersion(),
    arch: process.arch === 'arm64' ? 'arm64' : 'x64',
    // the desktop app's own bundled icon for the About page
    icon: fs.existsSync(icon) ? `data:image/png;base64,${fs.readFileSync(icon).toString('base64')}` : '',
  };
});

ipcMain.handle('get-login-item', (e) => (fromPage(e) ? getLoginItem() : false));
ipcMain.handle('get-keep-running', (e) => (fromPage(e) ? keepRunning() : false));
ipcMain.handle('set-keep-running', (e, on) => (fromPage(e) ? setKeepRunning(on === true) : false));
ipcMain.handle('set-login-item', (e, enabled) => (fromPage(e) ? setLoginItem(!!enabled) : false));

function updatePrefsFile() { return path.join(dataPaths().TL_DATA, 'update.json'); }
ipcMain.handle('get-update-prefs', (e) => {
  if (!fromPage(e)) return {};
  try { return JSON.parse(fs.readFileSync(updatePrefsFile(), 'utf8')); } catch { return {}; }
});
ipcMain.handle('set-update-prefs', (e, prefs) => {
  if (!fromPage(e) || !prefs || typeof prefs !== 'object') return;
  try { fs.writeFileSync(updatePrefsFile(), JSON.stringify(prefs)); } catch { /* ignore */ }
});

ipcMain.handle('install-update', async (e, serverFile) => {
  if (!fromPage(e) || typeof serverFile !== 'string' || !fs.existsSync(serverFile)) {
    throw new Error('common.notDone');
  }
  const real = fs.realpathSync(serverFile);
  const inside = Object.values(dataPaths()).some((d) => fs.existsSync(d) && real.startsWith(fs.realpathSync(d) + path.sep));
  if (!inside) throw new Error('common.notDone');
  // An AppImage replaces itself where it is (as mature apps update): the new file next to it,
  // made executable, then renamed over it. The running copy is not disturbed (it keeps the old
  // file open); reopening starts the new one.
  const current = process.platform === 'linux' ? process.env.APPIMAGE : null;
  if (current && real.endsWith('.AppImage') && fs.existsSync(current)) {
    const dir = path.dirname(current);
    const staged = path.join(dir, `.${path.basename(current)}.update-${crypto.randomUUID()}`);
    try {
      await fs.promises.access(dir, fs.constants.W_OK);
      await fs.promises.copyFile(real, staged);
      await fs.promises.chmod(staged, 0o755);
      await fs.promises.rename(staged, current);
      await fs.promises.rm(real, { force: true }).catch(() => {});
      return { replaced: true, path: current };
    } catch {
      await fs.promises.rm(staged, { force: true }).catch(() => {});
      // (a folder it may not write: the new file goes to Downloads instead, below)
    }
  }
  const dest = path.join(app.getPath('downloads'), path.basename(real));
  const tmp = path.join(app.getPath('downloads'), `.twimshelf-update-${crypto.randomUUID()}.tmp`);
  try {
    await fs.promises.copyFile(real, tmp);
    if (process.platform === 'linux') await fs.promises.chmod(tmp, 0o755);
    await fs.promises.rename(tmp, dest);
    await fs.promises.rm(real, { force: true }).catch(() => {});
    shell.showItemInFolder(dest);
    return { replaced: false, path: dest };
  } catch (err) {
    await fs.promises.rm(tmp, { force: true }).catch(() => {});
    throw err;
  }
});

// 立即重新打开 after an update: the (replaced) AppImage starts again
ipcMain.handle('relaunch', (e) => {
  if (!fromPage(e)) return;
  // (not --autostart, from a start at login: the window opens this time)
  const args = process.argv.slice(1).filter((a) => a !== '--autostart');
  app.relaunch(process.env.APPIMAGE ? { execPath: process.env.APPIMAGE, args } : { args });
  app.isQuitting = true;
  app.quit();
});

app.on('second-instance', () => {
  if (win) {
    if (!win.isVisible()) win.show();
    if (win.isMinimized()) win.restore();
    win.focus();
  }
});
app.on('activate', () => { if (win && !win.isVisible()) win.show(); });
app.on('before-quit', () => { app.isQuitting = true; if (server) server.kill('SIGTERM'); });
app.on('window-all-closed', () => app.quit());
app.whenReady().then(() => {
  // run from the sources (not a packaged app): the Dock shows the app's own icon, not Electron's
  if (process.platform === 'darwin' && !app.isPackaged && fs.existsSync(icon)) app.dock.setIcon(icon);
  // the page needs no camera, microphone, location or notifications
  session.defaultSession.setPermissionRequestHandler((_c, permission, grant) => grant(['clipboard-read', 'clipboard-sanitized-write', 'fullscreen'].includes(permission)));
  return createWindow();
}).catch((e) => { console.error(e); app.exit(1); });
