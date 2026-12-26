// Shared by the background worker and the popup: the bound devices, the tasks, and how to talk
// to a device (the core's extension API: core/src/extension.rs in the TwimShelf repository).
//
// A device is a TwimShelf desktop app (native on macOS and Windows, Electron on Linux; older
// Flutter desktop versions still answer as "flutter") or a TwimShelf server (Docker). It is
// reached at one of its addresses ("http://192.168.1.5:27800",
// "https://twimshelf.example.com"), with the token it gave when it was bound.

export const API = 1;
/// Where the desktop apps listen on this computer (the first free one of these), and the server.
export const LOCAL_PORTS = [27800, 27801, 27802, 27803, 27804, 27805, 27806, 27807, 27808, 27809, 2778];
/// A task in one of these states is still followed.
export const ACTIVE = new Set(["sending", "queued", "downloading", "offline"]);
const KEEP_TASKS = 300;

export const t = (key, ...subs) => chrome.i18n.getMessage(key, subs.map(String)) || key;

// ------------------------------------------------------------------------------------------
// storage

export async function load() {
  const s = await chrome.storage.local.get({ devices: [], tasks: {}, defaultDevice: "" });
  return s;
}
export async function setDefault(id) { await chrome.storage.local.set({ defaultDevice: id || "" }); }

/// One read-modify-write at a time, in the worker and the popup together.
const exclusive = (name, run) => navigator.locks.request(`twimshelf.${name}`, run);

/// Changes the devices (`change` may return a new list).
export function updateDevices(change) {
  return exclusive("devices", async () => {
    const { devices } = await chrome.storage.local.get({ devices: [] });
    const next = change(devices) || devices;
    await chrome.storage.local.set({ devices: next });
    return next;
  });
}

/// Tasks are keyed by device and post: `${deviceId}|${url}`.
export const taskKey = (deviceId, url) => `${deviceId}|${url}`;

export function updateTasks(change) {
  return exclusive("tasks", async () => {
    const { tasks } = await chrome.storage.local.get({ tasks: {} });
    change(tasks);
    // the oldest finished ones go first when there are too many
    const keys = Object.keys(tasks);
    if (keys.length > KEEP_TASKS) {
      keys.sort((a, b) => (ACTIVE.has(tasks[a].state) - ACTIVE.has(tasks[b].state)) || tasks[a].updated - tasks[b].updated);
      for (const k of keys.slice(0, keys.length - KEEP_TASKS)) delete tasks[k];
    }
    await chrome.storage.local.set({ tasks });
    return tasks;
  });
}

// ------------------------------------------------------------------------------------------
// addresses and binding text

/// "192.168.1.5:27800" or a full address → a base URL without a trailing slash.
export function baseOf(address) {
  let a = String(address || "").trim().replace(/\/+$/, "");
  if (!a) return "";
  if (!/^https?:\/\//i.test(a)) a = (/:443$/.test(a) ? "https://" : "http://") + a;
  try {
    const u = new URL(a);
    return `${u.protocol}//${u.host}${u.pathname.replace(/\/+$/, "")}`;
  } catch { return ""; }
}

/// The app's binding text (`TWS1:` + base64url JSON {v, n, i, a, c}) → {name, id, addresses, code},
/// or null.
export function parseBinding(text) {
  const m = String(text || "").trim().match(/TWS1:([A-Za-z0-9_-]+)/);
  if (!m) return null;
  try {
    let b = m[1].replace(/-/g, "+").replace(/_/g, "/");
    while (b.length % 4) b += "=";
    const bytes = Uint8Array.from(atob(b), (c) => c.charCodeAt(0));
    const j = JSON.parse(new TextDecoder().decode(bytes));
    if (!Array.isArray(j.a) || !/^\d{6}$/.test(String(j.c))) return null;
    return { name: String(j.n || ""), id: String(j.i || ""), addresses: j.a.map(baseOf).filter(Boolean), code: String(j.c) };
  } catch { return null; }
}

/// This browser, as the app lists it ("Chrome · macOS").
export function browserName() {
  const d = navigator.userAgentData;
  const brand = d?.brands?.map((b) => b.brand).find((b) => !/not.?a.?brand|chromium/i.test(b)) || "Chromium";
  const platform = d?.platform || (/Mac/.test(navigator.userAgent) ? "macOS" : /Win/.test(navigator.userAgent) ? "Windows" : /Linux/.test(navigator.userAgent) ? "Linux" : "");
  return platform ? `${brand} · ${platform}` : brand;
}

// ------------------------------------------------------------------------------------------
// requests

async function request(base, method, path, { token, body, timeout = 6000 } = {}) {
  const headers = { "Content-Type": "application/json" };
  if (token) headers.Authorization = `Bearer ${token}`;
  const r = await fetch(base + path, { method, headers, body: body === undefined ? undefined : JSON.stringify(body), signal: AbortSignal.timeout(timeout), cache: "no-store", credentials: "omit" });
  let json = {};
  try { json = await r.json(); } catch { /* not JSON: an answer of something else */ }
  return { status: r.status, json };
}

const addressesOf = (device) => [...new Set([device.current, ...(device.addresses || [])])].filter(Boolean);

/// The address that answered becomes the device's current one.
async function setCurrent(device, base) {
  if (base === device.current && device.addresses?.includes(base)) return;
  const change = (d) => { d.current = base; d.addresses = [...new Set([...(d.addresses || []), base])]; };
  change(device);
  await updateDevices((devices) => { const d = devices.find((x) => x.id === device.id); if (d) change(d); });
}

/// The device on this very computer, whatever its LAN address is now (a binding text only carries
/// the LAN addresses of that moment: another network, or a new DHCP lease, and none of them
/// answers any more). Asked without the token: only the device with the same id is given it.
async function findLocal(device) {
  const found = await Promise.all(LOCAL_PORTS.map(async (port) => {
    const base = `http://127.0.0.1:${port}`;
    return (await hello(base))?.id === device.id ? base : null;
  }));
  return found.find(Boolean) || null;
}

/// A request to a bound device: its last good address first, then the others, then this computer.
/// `{status: 0}` when none answered.
export async function call(device, method, path, body) {
  const r = await callAt(device, addressesOf(device), method, path, body);
  if (r.status !== 0) return r;
  const local = await findLocal(device);
  return local ? callAt(device, [local], method, path, body) : r;
}

async function callAt(device, bases, method, path, body) {
  for (const base of bases) {
    try {
      const r = await request(base, method, path, { token: device.token, body });
      if (r.json?.app === undefined && r.status === 404 && path === "/ext/hello") continue; // something else lives there
      // a gateway or another program at an old address (no JSON answer of ours): the next address
      if ([404, 502, 503].includes(r.status) && Object.keys(r.json || {}).length === 0) continue;
      // another TwimShelf has this address now (an IP given to another computer, two apps that took
      // each other's port), or something else altogether: not this device's word on the binding
      if (r.status === 401 && (await hello(base))?.id !== device.id) continue;
      await setCurrent(device, base);
      return r;
    } catch { /* unreachable there: the next address */ }
  }
  return { status: 0, json: { error: "offline" } };
}

/// Is there a TwimShelf at `base`? Its hello, or null.
export async function hello(base, token) {
  try {
    const r = await request(base, "GET", "/ext/hello", { token, timeout: 1500 });
    return r.status === 200 && r.json?.app === "TwimShelf" ? r.json : null;
  } catch { return null; }
}

/// A bound device's hello, at whichever address answers (as [`call`] finds it), or null.
export async function helloOf(device) {
  for (const base of addressesOf(device)) {
    const h = await hello(base, device.token);
    if (h && h.id === device.id) return h;
  }
  const local = await findLocal(device);
  if (!local) return null;
  const h = await hello(local, device.token);
  if (h) await setCurrent(device, local);
  return h;
}

/// TwimShelf apps and servers on this computer that are not bound yet (all of them without
/// `devices`).
export async function discoverLocal(devices = []) {
  const found = await Promise.all(LOCAL_PORTS.map(async (port) => {
    const base = `http://127.0.0.1:${port}`;
    const h = await hello(base);
    return h ? { ...h, base } : null;
  }));
  // a device whose binding was withdrawn (unbound) is found again, to be bound anew
  const bound = new Set(devices.filter((d) => !d.unbound).map((d) => d.id));
  return found.filter((f) => f && !bound.has(f.id));
}

/// Binds this browser to the device at one of `addresses` with `code`. The new device, or an
/// error code ("wrong_code", "expired", "no_code", "offline", "too_old", …).
export async function bind(addresses, code, fallbackName = "") {
  let last = "offline";
  for (const base of addresses.map(baseOf).filter(Boolean)) {
    let r;
    try { r = await request(base, "POST", "/ext/pair", { body: { code: String(code).replace(/\s+/g, ""), name: browserName() } }); }
    catch { continue; }
    if (r.status === 200 && r.json.token) {
      if ((r.json.api ?? 1) > API) return { error: "too_new" };
      const device = {
        id: r.json.id, name: r.json.name || fallbackName || base, platform: r.json.platform || "", flavor: r.json.flavor || "",
        token: r.json.token, addresses: [...new Set([base, ...addresses.map(baseOf).filter(Boolean)])], current: base, added: Date.now(),
      };
      let old = null;
      await updateDevices((devices) => {
        old = devices.find((d) => d.id === device.id) || null;
        return [...devices.filter((d) => d.id !== device.id), device];
      });
      // the binding this one replaces is withdrawn, or the app would list this browser once more
      // for every time it was bound
      if (old?.token && old.token !== device.token) await revokeLater(old);
      await revokePending(device);
      return { device };
    }
    // the device answered: its answer is final (a code is used up after a few wrong tries)
    if (r.status === 404) { last = "too_old"; continue; }
    return { error: r.json.error || `http_${r.status}` };
  }
  return { error: last };
}

/// One entry for whatever the user has: a six-digit code (tried on every TwimShelf found on this
/// computer: only the one showing that code takes it, the others have none and say so), or the
/// app's binding text (which carries the addresses). An address is only needed for a device
/// reached some other way.
export async function bindAny(input, address = "") {
  const text = String(input || "").trim();
  const parsed = parseBinding(text);
  if (parsed) return bind(parsed.addresses, parsed.code, parsed.name);
  const code = text.replace(/\s+/g, "");
  if (!/^\d{6}$/.test(code)) return { error: text ? "bad_text" : "nothing" };
  if (address.trim()) return bind([address], code);
  // (a bound one too: it may be bound anew)
  const found = await discoverLocal();
  if (!found.length) return { error: "no_local" };
  // the most telling answer wins: a wrong code (it was this device) over "no code shown here"
  const rank = { wrong_code: 3, expired: 2, no_code: 1 };
  let best = "no_code";
  for (const f of found) {
    const r = await bind([f.base], code, f.name);
    if (r.device) return r;
    if ((rank[r.error] || 0) > (rank[best] || 0)) best = r.error;
  }
  return { error: best === "no_code" ? "no_code_here" : best };
}

/// How a device is named under its name: "Mac app", "Server", "Linux" (the Electron app), or
/// "Flutter · Windows" for an older Flutter desktop version.
export function kindOf(d) {
  const os = { macos: "macOS", windows: "Windows", linux: "Linux" }[d.platform] || "";
  if (d.platform === "server" || d.flavor === "server") return t("kindServer");
  if (d.flavor === "native") return t("kindNative", os);
  if (d.flavor === "flutter") return t("kindFlutter", os);
  return os;
}

// Bindings given up here that the device has not been told about: {id, token, addresses, current,
// since, tried}. It is told when it can be reached again.
const REVOKE_EVERY_MS = 5 * 60 * 1000;
const REVOKE_FOR_MS = 30 * 24 * 3600 * 1000;

const updateRevoked = (change) => exclusive("revoked", async () => {
  const { revoked } = await chrome.storage.local.get({ revoked: [] });
  await chrome.storage.local.set({ revoked: change(revoked).slice(-50) });
});
const revokeLater = ({ id, token, addresses, current }) =>
  updateRevoked((list) => [...list.filter((x) => x.token !== token), { id, token, addresses, current, since: Date.now(), tried: 0 }]);

/// Tells devices about the bindings given up here: those of `device` (at its addresses), or all
/// that are due.
export async function revokePending(device = null) {
  const { revoked } = await chrome.storage.local.get({ revoked: [] });
  for (const x of revoked) {
    const now = Date.now();
    if (device ? x.id !== device.id : now - x.tried < REVOKE_EVERY_MS) continue;
    const at = device ? { ...x, current: device.current, addresses: device.addresses } : x;
    const r = await call(at, "POST", "/ext/unbind", {});
    // (401: it does not know the binding any more, which is as good)
    const over = r.status === 200 || r.status === 401 || now - x.since > REVOKE_FOR_MS;
    await updateRevoked((list) => over ? list.filter((y) => y.token !== x.token) : list.map((y) => (y.token === x.token ? { ...y, tried: now } : y)));
  }
}

/// Gives up a binding here at once, then tells the device (which may take a while, or wait until it
/// is back: it may well be bound anew meanwhile).
export async function unbind(device) {
  await revokeLater(device);
  const { defaultDevice } = await load();
  await updateDevices((devices) => devices.filter((d) => d.token !== device.token));
  if (defaultDevice === device.id) await setDefault("");
  await updateTasks((tasks) => { for (const k of Object.keys(tasks)) if (tasks[k].deviceId === device.id && ACTIVE.has(tasks[k].state)) { tasks[k].state = "failed"; tasks[k].error = t("errorUnbound"); } });
  await revokePending(device);
}

/// "@user · 1234…" for a post's link.
export function shortPost(url) {
  const m = String(url).match(/x\.com\/([^/]+)\/status\/(\d+)/);
  return m ? `@${m[1]} · ${m[2].slice(-6)}` : url;
}
