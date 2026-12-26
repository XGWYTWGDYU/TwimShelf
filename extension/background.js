// The extension's worker: sends a post to the chosen device and follows the task there until it
// is done (or failed), whichever tab or window it came from. The buttons on X and the popup read
// the tasks from storage.
import { ACTIVE, call, kindOf, load, revokePending, t, taskKey, updateDevices, updateTasks, unbind } from "./common.js";

const POLL_MS = 2000;
/// A device that cannot be reached is asked again this often (it may be closed, or asleep).
const OFFLINE_MS = 15000;
/// A task nobody could finish in this long stops being followed.
const GIVE_UP_MS = 7 * 24 * 3600 * 1000;

let timer = null;
let pumping = false;

async function badge(tasks) {
  const n = Object.values(tasks).filter((x) => ACTIVE.has(x.state)).length;
  await chrome.action.setBadgeBackgroundColor({ color: "#0b57d0" });
  await chrome.action.setBadgeText({ text: n ? String(n) : "" });
}

/// Sends `url` to `device` and records the task.
async function send(device, url, tweet) {
  const key = taskKey(device.id, url);
  const now = Date.now();
  await updateTasks((tasks) => {
    tasks[key] = { key, url, tweet: tweet || "", deviceId: device.id, deviceName: device.name, state: "sending", error: "", created: now, updated: now, lastSeen: now };
  });
  const r = await ask(device, "/ext/download", { url });
  const tasks = await updateTasks((tasks) => {
    const x = tasks[key];
    if (!x) return;
    x.updated = Date.now();
    if (r.status === 200) {
      x.url = r.json.url || x.url;
      x.unsent = false;
      x.state = r.json.state === "unknown" ? "queued" : r.json.state;
      x.error = r.json.error || "";
      x.lastSeen = Date.now();
    } else if (r.status === 0) {
      // not reached (the app is closed, the computer asleep): sent when it is back
      x.state = "offline";
      x.unsent = true;
      x.error = t("errorOffline", device.name);
    } else if (r.status === 401) {
      x.state = "failed";
      x.error = t("errorUnbound");
    } else {
      x.state = "failed";
      x.error = r.json.error === "not_a_post" ? t("errorNotAPost") : (r.json.message || r.json.error || `HTTP ${r.status}`);
    }
  });
  if (r.status === 401) await markUnbound(device);
  await badge(tasks);
  schedule(POLL_MS);
  return tasks[key];
}

/// `call`, where a refusal of a token that was replaced meanwhile (the device was just bound anew)
/// only means: ask again later.
async function ask(device, path, body) {
  const r = await call(device, "POST", path, body);
  if (r.status !== 401) return r;
  const now = (await load()).devices.find((d) => d.id === device.id);
  return now && now.token !== device.token ? { status: 0, json: { error: "offline" } } : r;
}

async function markUnbound(device) {
  await updateDevices((devices) => { const d = devices.find((x) => x.id === device.id && x.token === device.token); if (d) d.unbound = true; });
}

/// Asks each device about its tasks still under way (`now`: an offline one too, however lately it
/// was asked: the popup was opened).
async function pump(now = false) {
  if (pumping) return;
  pumping = true;
  try {
    const { devices, tasks } = await load();
    // (a send the worker was stopped in the middle of is asked about like any other)
    const active = Object.values(tasks).filter((x) => ACTIVE.has(x.state) && (x.state !== "sending" || Date.now() - x.updated > 30000));
    let next = 0;
    for (const device of devices) {
      const mine = active.filter((x) => x.deviceId === device.id);
      if (!mine.length) continue;
      // an offline device is asked less often
      const due = now || mine.some((x) => x.state !== "offline" || Date.now() - x.updated >= OFFLINE_MS);
      if (!due) { next = next || OFFLINE_MS; continue; }
      // tasks the device never got are sent first (one that is not there is not tried for each)
      let away = false;
      for (const x of mine.filter((x) => x.unsent)) {
        const sent = away ? { status: 0 } : await ask(device, "/ext/download", { url: x.url });
        away = sent.status === 0;
        if (sent.status === 200) await updateTasks((all) => { const cur = all[x.key]; if (cur) { cur.unsent = false; cur.url = sent.json.url || cur.url; cur.state = "queued"; cur.error = ""; cur.updated = Date.now(); } });
        else if (sent.status === 0 && Date.now() - x.created > GIVE_UP_MS) await updateTasks((all) => { const cur = all[x.key]; if (cur) { cur.unsent = false; cur.state = "failed"; cur.updated = Date.now(); } });
        // not reached: still unsent, and asked again only after OFFLINE_MS like any offline task
        else if (sent.status === 0) await updateTasks((all) => { const cur = all[x.key]; if (cur) { cur.state = "offline"; cur.updated = Date.now(); } });
        else if (sent.status === 401) { await updateTasks((all) => { const cur = all[x.key]; if (cur) { cur.unsent = false; cur.state = "failed"; cur.error = t("errorUnbound"); cur.updated = Date.now(); } }); await markUnbound(device); }
        else await updateTasks((all) => { const cur = all[x.key]; if (cur) { cur.unsent = false; cur.state = "failed"; cur.error = sent.json.message || sent.json.error || `HTTP ${sent.status}`; cur.updated = Date.now(); } });
      }
      // (a device answers about 200 links at a time)
      const asked = mine.filter((x) => !x.unsent).map((x) => x.url);
      let r = { status: 200, json: { tasks: [] } };
      for (let i = 0; i < asked.length && r.status === 200; i += 200) {
        const part = away ? { status: 0 } : await ask(device, "/ext/status", { urls: asked.slice(i, i + 200) });
        r = part.status === 200 ? { status: 200, json: { tasks: [...r.json.tasks, ...(part.json.tasks || [])] } } : part;
      }
      await updateTasks((all) => {
        const now = Date.now();
        for (const x of mine) {
          // (sent just now or still unsent: asked about next time)
          if (x.unsent) continue;
          const cur = all[x.key];
          if (!cur || !ACTIVE.has(cur.state)) continue;
          if (r.status === 200) {
            const got = (r.json.tasks || []).find((y) => y.url === cur.url);
            const state = got?.state;
            if (state && state !== "unknown") {
              // paused or cancelled in the app: shown as such, and no longer followed
              cur.state = state;
              cur.error = got.error || "";
              cur.lastSeen = now;
            } else if (now - cur.created > 60000) {
              cur.state = "failed";
              cur.error = t("errorLost");
            }
          } else if (r.status === 401) {
            cur.state = "failed";
            cur.error = t("errorUnbound");
          } else {
            cur.state = "offline";
            if (now - (cur.lastSeen || cur.created) > GIVE_UP_MS) { cur.state = "failed"; cur.error = t("errorOffline", device.name); }
          }
          cur.updated = now;
        }
      });
      if (r.status === 401) await markUnbound(device);
      next = r.status === 200 && !away ? POLL_MS : (next || OFFLINE_MS);
    }
    // tasks of a device that is no longer bound end
    const ids = new Set(devices.map((d) => d.id));
    const orphans = active.filter((x) => !ids.has(x.deviceId));
    if (orphans.length) await updateTasks((all) => { for (const x of orphans) if (all[x.key]) { all[x.key].state = "failed"; all[x.key].error = t("errorUnbound"); } });
    const after = (await load()).tasks;
    await badge(after);
    if (Object.values(after).some((x) => ACTIVE.has(x.state))) schedule(next || POLL_MS);
  } finally {
    pumping = false;
  }
}

/// Which of these posts the bound devices have downloaded already, by their own queue: what this
/// extension remembers itself is only its latest tasks, and is gone when it was installed anew.
/// `{done: {url: deviceName}, answered}`; `answered` is false when a device could not be asked, or
/// took too long (the others' answers do not wait for it).
const LOOKUP_MS = 2500;
const awayUntil = new Map();
async function lookup(devices, wanted) {
  const urls = [...new Set(Array.isArray(wanted) ? wanted : [])].filter((u) => /^https:\/\/x\.com\/\w+\/status\/\d+$/.test(u)).slice(0, 200);
  const done = {};
  if (!urls.length) return { done, answered: true };
  const answers = await Promise.all(devices.map(async (device) => {
    if (awayUntil.get(device.id) > Date.now()) return false;
    // (`look`: only a question, which does not set the device's waiting downloads going)
    const asked = ask(device, "/ext/status", { urls, look: true }).then((r) => {
      if (r.status !== 200) awayUntil.set(device.id, Date.now() + OFFLINE_MS);
      return r;
    });
    const r = await Promise.race([asked, new Promise((late) => setTimeout(late, LOOKUP_MS))]);
    if (r?.status !== 200) return false;
    for (const x of r.json.tasks || []) if (x.state === "done") done[x.url] ??= device.name;
    return true;
  }));
  return { done, answered: answers.every(Boolean) };
}

function schedule(ms) {
  clearTimeout(timer);
  timer = setTimeout(() => { pump().catch(() => {}); }, ms);
}

chrome.runtime.onMessage.addListener((msg, sender, reply) => {
  // the page's button may only ask for a download, and what is downloaded; everything else is the extension's own pages
  const ownPage = sender.id === chrome.runtime.id && (sender.url || "").startsWith(chrome.runtime.getURL(""));
  if (sender.id !== chrome.runtime.id || (!ownPage && !["devices", "download", "lookup", "openSetup"].includes(msg?.type))) { reply({ error: "unknown" }); return false; }
  (async () => {
    const { devices, defaultDevice } = await load();
    const usable = devices.filter((d) => !d.unbound);
    switch (msg.type) {
      case "devices":
        return { devices: usable.map((d) => ({ id: d.id, name: d.name, platform: d.platform, kind: kindOf(d) })), defaultDevice };
      case "download": {
        if (!usable.length) return { needsBinding: true };
        let device = usable.find((d) => d.id === msg.deviceId);
        if (!device && !msg.choose) device = usable.length === 1 ? usable[0] : usable.find((d) => d.id === defaultDevice);
        if (!device) return { needsChoice: true, devices: usable.map((d) => ({ id: d.id, name: d.name, platform: d.platform, kind: kindOf(d) })) };
        return { task: await send(device, msg.url, msg.tweet) };
      }
      case "lookup":
        return lookup(usable, msg.urls);
      case "retry": {
        const { tasks } = await load();
        const x = tasks[msg.key];
        const device = x && usable.find((d) => d.id === x.deviceId);
        if (!device) return { needsBinding: true };
        return { task: await send(device, x.url, x.tweet) };
      }
      case "unbind": {
        const device = devices.find((d) => d.id === msg.id);
        if (device) await unbind(device);
        return { ok: true };
      }
      case "pump":
        await pump(true);
        return { ok: true };
      case "openSetup":
        await chrome.tabs.create({ url: chrome.runtime.getURL("popup.html?tab=1") });
        return { ok: true };
      case "openAppExtensionSettings": {
        const ordered = msg.deviceId
          ? [usable.find((d) => d.id === msg.deviceId), ...usable.filter((d) => d.id !== msg.deviceId)].filter(Boolean)
          : usable;
        for (const device of ordered) {
          const r = await call(device, "POST", "/ext/open-settings", {});
          if (r.status === 200) return { opened: true, deviceId: device.id };
        }
        return { opened: false };
      }
      default:
        return { error: "unknown" };
    }
  })().then(reply, (e) => reply({ error: String(e) }));
  return true; // answered asynchronously
});

// a worker woken up later (the browser stops idle workers) picks up where it was
chrome.alarms.create("pump", { periodInMinutes: 0.5 });
// (made once: made anew each time the worker wakes, it would never come due)
chrome.alarms.get("update").then((a) => a || chrome.alarms.create("update", { periodInMinutes: 12 * 60 })).catch(() => {});
chrome.alarms.onAlarm.addListener((a) => {
  if (a.name === "pump") {
    pump().catch(() => {});
    revokePending().catch(() => {});
    reloadWhenReplaced().catch(() => {});
  }
  if (a.name === "update") checkUpdate().catch(() => {});
});
chrome.runtime.onStartup.addListener(() => { pump().catch(() => {}); checkUpdate().catch(() => {}); });
chrome.runtime.onInstalled.addListener(({ reason }) => {
  pump().catch(() => {});
  checkUpdate().catch(() => {});
  if (reason === "install" || reason === "update") renewPages().catch(() => {});
});

// ------------------------------------------------------------------------------------------
// new files in the extension's folder (the desktop app's 更新, or a package unpacked over it) take
// effect by themselves: nobody has to press reload in chrome://extensions

async function reloadWhenReplaced() {
  const running = chrome.runtime.getManifest().version;
  const read = () => fetch(chrome.runtime.getURL("manifest.json"), { cache: "no-store" }).then((r) => r.json()).then((m) => m.version, () => running);
  const found = await read();
  const { replaced } = await chrome.storage.session.get({ replaced: "" });
  const { reloadedFor } = await chrome.storage.local.get({ reloadedFor: "" });
  if (found === running) {
    if (replaced) await chrome.storage.session.remove("replaced");
    if (reloadedFor) await chrome.storage.local.remove("reloadedFor");
    return;
  }
  // seen a second time, half a minute later: the files have all been written by now
  if (replaced !== found) { await chrome.storage.session.set({ replaced: found }); return; }
  // a link just being sent is let through
  const { tasks } = await load();
  if (Object.values(tasks).some((x) => x.state === "sending" && Date.now() - x.updated < 30000)) return;
  // (a version is tried once: one the browser would not take must not make it reload for ever)
  if (reloadedFor === found) return;
  await chrome.storage.local.set({ reloadedFor: found });
  chrome.runtime.reload();
}

/// The pages of X already open get the new script: the old one there cannot reach the extension
/// any more.
async function renewPages() {
  const { content_scripts: [script] } = chrome.runtime.getManifest();
  // (each by itself: one still loading keeps its answer until it is done; one that is asleep or
  // shows an error has no page to put the script in)
  await Promise.all((await chrome.tabs.query({ url: script.matches })).map(async (tab) => {
    const target = { tabId: tab.id };
    await chrome.scripting.insertCSS({ target, files: script.css }).then(() => chrome.scripting.executeScript({ target, files: script.js })).catch(() => {});
  }));
}

// ------------------------------------------------------------------------------------------
// 检查更新: the newest release on GitHub (the repository in the manifest's homepage_url), only
// told in the popup. An unpacked extension cannot update itself: the person replaces the folder.
// The extension has its own version and its own releases (extension-v<version>), with its package
// named after it (TwimShelf-extension-<version>.zip); GitHub's "latest" release is always the
// extension's (the apps' releases are never marked latest).

/** "1.5.6" newer than "1.5.4"? (numbers compared part by part; a "v" in front ignored) */
function newer(tag, current) {
  const parts = (v) => String(v).replace(/^v/i, "").split(/[.+-]/).map((x) => parseInt(x, 10) || 0);
  const a = parts(tag), b = parts(current);
  for (let i = 0; i < Math.max(a.length, b.length); i++) if ((a[i] || 0) !== (b[i] || 0)) return (a[i] || 0) > (b[i] || 0);
  return false;
}

async function checkUpdate() {
  const m = chrome.runtime.getManifest();
  const repo = /^https:\/\/github\.com\/([\w.-]+\/[\w.-]+)\/?$/.exec(m.homepage_url || "")?.[1];
  if (!repo) return;
  const r = await fetch(`https://api.github.com/repos/${repo}/releases/latest`, { headers: { Accept: "application/vnd.github+json" }, cache: "no-store" });
  if (!r.ok) return;
  const rel = await r.json();
  const latest = (rel.assets || []).map((a) => /extension-(\d[\d.]*)\.zip$/i.exec(a.name || "")?.[1]).find(Boolean);
  const update = latest && !rel.draft && !rel.prerelease && newer(latest, m.version)
    && /^https:\/\/github\.com\//.test(rel.html_url) ? { version: latest, url: rel.html_url } : null;
  await chrome.storage.local.set({ update });
}
pump().catch(() => {});
