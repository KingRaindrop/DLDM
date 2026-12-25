import { languageFor, noticeKey, readLanguage, t } from './i18n.js';
import { defaults, listens, candidate } from './rules.js';
import { Handoff, transactionKey, isWaiting } from './handoff.js';

const store = chrome.storage.local;
const settings = async () => (await store.get('settings')).settings ?? defaults;
const recoverAlarm = 'dldm-recover';
const menu = 'dldm-link';
const hostName = 'com.dldm.bridge';
const inFlight = new Set();
const prompts = new Map();

// Keep listener registration synchronous when the service worker wakes.
let language;
const languageReady = readLanguage().then(value => { language ??= languageFor(value); });

async function setTitle(key) {
  await languageReady;
  const text = t(language, key);
  await chrome.action.setTitle({ title: text.startsWith('DLDM ') ? text : 'DLDM · ' + text });
}

async function restoreTitle() {
  const { notice } = await store.get('notice');
  await setTitle(notice ? noticeKey(notice) : 'settings');
}

async function notify(ok, key) {
  await store.set({ notice: { ok, key } });
  await setTitle(key);
  await chrome.action.setBadgeBackgroundColor({ color: ok ? '#126951' : '#B3261E' });
  await chrome.action.setBadgeText({ text: ok ? '✓' : '!' });
}

function run(promise) {
  promise.catch(() => notify(false, 'actionFailed').catch(() => {}));
}

async function host(message) {
  let timer;
  const timeout = message.action === 'ping' ? 2400 : 12000;
  try {
    const reply = await Promise.race([
      chrome.runtime.sendNativeMessage(hostName, message),
      new Promise((_, reject) => { timer = setTimeout(() => reject(Error('timeout')), timeout); })
    ]);
    if (reply?.ok !== true) throw Error('rejected');
  } finally {
    clearTimeout(timer);
  }
}

function ask(id, info) {
  // Leave simultaneous browser downloads alone. Explicit right-clicks have no browser fallback.
  if (prompts.size && !info.manual) return Promise.resolve(false);
  return new Promise(resolve => {
    const prompt = {
      info: { ...info, expires: Date.now() + 15000 },
      finish(accept) {
        if (!prompts.delete(id)) return;
        clearTimeout(prompt.timer);
        if (prompt.windowId != null) chrome.windows.remove(prompt.windowId).catch(() => {});
        resolve(accept);
      }
    };
    prompts.set(id, prompt);
    prompt.timer = setTimeout(() => prompt.finish(false), 15000);
    chrome.windows.create({
      url: chrome.runtime.getURL('confirm.html?id=' + id),
      type: 'popup', width: 480, height: info.warning ? 420 : 356, focused: true
    }).then(win => {
      prompt.windowId = win.id;
      if (!prompts.has(id)) chrome.windows.remove(win.id).catch(() => {});
    }).catch(() => prompt.finish(false));
  });
}

chrome.windows.onRemoved.addListener(windowId => {
  for (const prompt of prompts.values()) {
    if (windowId === prompt.windowId) prompt.finish(false);
  }
});

const lookup = async id => (await chrome.downloads.search({ id }))[0];

async function armRecovery() {
  if (!await chrome.alarms.get(recoverAlarm)) {
    await chrome.alarms.create(recoverAlarm, { delayInMinutes: 1 });
  }
}

const handoff = new Handoff({
  store: {
    async set(entry) {
      await armRecovery();
      await store.set(entry);
    },
    remove: key => store.remove(key)
  },
  get downloads() { return chrome.downloads; },
  lookup, settings, host, ask, notify
});

async function pending() {
  const items = Object.entries(await store.get(null));
  return items.filter(([key, tx]) => key.startsWith('tx:') && !handoff.active.has(tx.id))
    .map(([, tx]) => tx);
}

async function releasePermission() {
  if (!inFlight.size && !listens((await settings()).mode) &&
      !(await pending()).some(tx => tx.browserId != null) &&
      await chrome.permissions.contains({ permissions: ['downloads'] })) {
    await chrome.permissions.remove({ permissions: ['downloads'] });
  }
}

let recovery;
function recover() {
  // Worker startup and an alarm can arrive in the same event loop turn.
  if (!recovery) recovery = sweep().finally(() => { recovery = null; });
  return recovery;
}

async function sweep() {
  const entries = await pending();
  for (const tx of entries) await handoff.recover(tx);
  if ((await pending()).some(tx => !isWaiting(tx))) await armRecovery();
  if (entries.length) await releasePermission();
}

async function intercept(item) {
  const prefs = await settings();
  if (!listens(prefs.mode) || inFlight.has(item.id) || item.incognito || item.paused || item.byExtensionId) return;
  const browserId = item.id;
  inFlight.add(browserId);
  try {
    // Chromium may report the filename or size a little after onCreated.
    for (const delay of [80, 180, 400, 750]) {
      if (item.filename && item.totalBytes > 0 && item.finalUrl) break;
      await new Promise(resolve => setTimeout(resolve, delay));
      item = await lookup(item.id);
      if (!item || item.state !== 'in_progress' || item.paused) return;
    }
    if (candidate(item, prefs)) await handoff.automatic(item, prefs);
  } finally {
    inFlight.delete(browserId);
    await releasePermission();
  }
}

function onCreated(item) {
  run(intercept(item));
}

function bindListener() {
  const event = chrome.downloads?.onCreated;
  if (event && !event.hasListener(onCreated)) event.addListener(onCreated);
}

async function refreshMode() {
  const prefs = await settings();
  for (const prompt of prompts.values()) prompt.finish(false);
  await new Promise(resolve => chrome.contextMenus.removeAll(resolve));
  if (prefs.mode !== 'off') {
    await languageReady;
    chrome.contextMenus.create({
      id: menu, title: t(language, 'menu'), contexts: ['link'],
      targetUrlPatterns: ['http://*/*', 'https://*/*']
    });
  }
  if (listens(prefs.mode)) bindListener();
  else {
    chrome.downloads?.onCreated.removeListener(onCreated);
    await releasePermission();
  }
}

async function dispatch(message) {
  switch (message.type) {
    case 'ping': {
      try {
        await host({ action: 'ping' });
        await notify(true, 'connected');
        return true;
      } catch {
        await notify(false, 'disconnected');
        return false;
      }
    }
    case 'prompt':
      return prompts.get(message.id)?.info ?? null;
    case 'answer':
      prompts.get(message.id)?.finish(message.accept === true);
      return true;
    case 'pending':
      return pending();
    case 'resolve': {
      const key = transactionKey(message.id);
      const tx = (await store.get(key))[key];
      if (!tx || !['retry', 'forget'].includes(message.decision)) return false;
      await handoff.recover(tx, message.decision);
      await releasePermission();
      return true;
    }
  }
  return false;
}

chrome.runtime.onMessage.addListener((message, sender, respond) => {
  if (sender.id !== chrome.runtime.id) return;
  dispatch(message).then(respond, () => respond(false));
  return true;
});

chrome.contextMenus.onClicked.addListener((info, tab) => {
  if (info.menuItemId !== menu || tab?.incognito) return;
  run(settings().then(prefs => prefs.mode !== 'off' && handoff.manual(info.linkUrl)));
});
chrome.action.onClicked.addListener(() => run(chrome.runtime.openOptionsPage()));
function initializeUI() {
  run(refreshMode());
  run(restoreTitle());
}
chrome.runtime.onInstalled.addListener(initializeUI);
chrome.runtime.onStartup.addListener(initializeUI);
chrome.storage.onChanged.addListener((changes, area) => {
  if (area !== 'local') return;
  if (changes.uiLanguage) {
    language = languageFor(changes.uiLanguage.newValue);
    run(restoreTitle());
    // A language switch must not close pending prompts or change download permissions.
    if (!changes.settings) run(settings().then(prefs => {
      if (prefs.mode !== 'off') return chrome.contextMenus.update(menu, { title: t(language, 'menu') });
    }));
  }
  if (changes.settings) run(refreshMode());
});
chrome.permissions.onAdded.addListener(bindListener);
chrome.permissions.onRemoved.addListener(change => {
  if (!change.permissions?.includes('downloads')) return;
  run(settings().then(async prefs => {
    if (listens(prefs.mode)) {
      await store.set({ settings: { ...prefs, mode: 'manual' } });
      await notify(false, 'revoked');
    }
  }));
});
chrome.alarms.onAlarm.addListener(alarm => {
  if (alarm.name === recoverAlarm) run(recover());
});

// Register synchronously on each service worker start to catch the waking event.
bindListener();
run(recover());
