import { languageFor, noticeKey, readLanguage, t } from './i18n.js';
import { defaults, listens, withSettingsLock } from './rules.js';
import { Handoff, transactionKey, isWaiting, needsDownloads, recoveryAction } from './handoff.js';

const store = chrome.storage.local;
const settings = async () => (await store.get('settings')).settings ?? defaults;
const recoverAlarm = 'dldm-recover';
const menu = 'dldm-link';
const hostName = 'com.dldm.bridge';
const inFlight = new Set();
const prompts = new Map();
const browserReminders = new Set();
let permissionGeneration = 0;
const permissionEditors = new Set();
let releasePending = false;
let reminderGeneration = 0;

// Keep listener registration synchronous when the service worker wakes.
let language;
const languageReady = readLanguage().then(value => { language ??= languageFor(value); });

async function setTitle(key) {
  await languageReady;
  const text = t(language, key);
  await chrome.action.setTitle({ title: text.startsWith('DLDM ') ? text : 'DLDM · ' + text });
}

// Title, badge and storage form one visible notice. Serialize them so a
// late successful commit cannot turn an unresolved reminder green, and
// acknowledging the last reminder cannot clear a more recent result.
let noticeQueue = Promise.resolve(), lastNotice;
function updateNotice(action) {
  const operation = noticeQueue.then(action, action);
  noticeQueue = operation.catch(() => {});
  return operation;
}

function restoreTitle() {
  return updateNotice(async () => {
    const { notice } = await store.get('notice');
    await setTitle(notice ? noticeKey(notice) : 'settings');
  });
}

async function publishNotice(ok, key) {
  if ((ok || key === 'disconnected') && browserReminders.size) {
    ok = false;
    key = 'resumeInBrowser';
  }
  if (key === 'resumeInBrowser' && !browserReminders.size) return;
  if (lastNotice?.key === key && lastNotice.ok === ok) return;
  await store.set({ notice: { ok, key } });
  await setTitle(key);
  await chrome.action.setBadgeBackgroundColor({ color: ok ? '#126951' : '#B3261E' });
  await chrome.action.setBadgeText({ text: ok ? '✓' : '!' });
  lastNotice = { ok, key };
}

function notify(ok, key) {
  return updateNotice(() => publishNotice(ok, key));
}

const reminderKeys = new Set(['resumeInBrowser', 'needsReview', 'missingTransaction',
  'uncertain', 'unconfirmed', 'recoveryFailed']);

function clearReminder(id) {
  return updateNotice(async () => {
    const { notice } = await store.get('notice');
    if (!reminderKeys.has(notice?.key) || browserReminders.size) return;
    const remaining = await transactions();
    // A failed retry retains its transaction and its specific error. A
    // successful recovery may remove it silently, just like "forget".
    if (browserReminders.size || remaining.some(tx => tx.id === id || tx.resumeInBrowser)) return;
    const waiting = remaining.filter(isWaiting);
    if (waiting.length) return publishNotice(false,
      waiting.every(tx => tx.phase === 'missing') ? 'missingTransaction' : 'needsReview');
    if (remaining.length && ['unconfirmed', 'recoveryFailed'].includes(notice.key)) return;
    await store.remove('notice');
    lastNotice = undefined;
    await setTitle('settings');
    await chrome.action.setBadgeText({ text: '' });
  });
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
    if (message.action === 'commit' && reply?.ok === false &&
        (reply.code === 'unknown_transaction' ||
          (reply.code == null && reply.error === 'Unknown transaction'))) {
      // Older hosts supplied only the error text. Never infer this from a timeout.
      return 'missing';
    }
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
const hasDownloads = () => chrome.permissions.contains({ permissions: ['downloads'] });

async function armRecovery() {
  if (!await chrome.alarms.get(recoverAlarm)) {
    await chrome.alarms.create(recoverAlarm, { delayInMinutes: 1 });
  }
}

const handoff = new Handoff({
  store: {
    async set(entry) {
      const [key, tx] = Object.entries(entry)[0];
      // A crash after Chrome pauses but before the next write must wake us
      // once for a manual review. Never auto-resume an ambiguous pause.
      if (tx.phase === 'pausing' || !isWaiting(tx)) await armRecovery();
      await store.set(entry);
      reminderGeneration++;
      if (tx.resumeInBrowser) browserReminders.add(key);
    },
    async remove(key) {
      await store.remove(key);
      reminderGeneration++;
      browserReminders.delete(key);
    }
  },
  get downloads() { return chrome.downloads; },
  generation: () => permissionGeneration,
  promptBusy: () => prompts.size > 0,
  lookup, settings, host, ask, notify, hasDownloads
});

async function transactions() {
  const items = Object.entries(await store.get(null));
  return items.filter(([key]) => key.startsWith('tx:')).map(([, tx]) => tx);
}

async function pending() {
  return (await transactions()).filter(tx => !handoff.active.has(tx.id));
}

async function releasePermission() {
  // The options list hides active transactions. Permission ownership must also
  // account for those records and any recovery that starts during these reads.
  const generation = permissionGeneration;
  const busy = () => Boolean(permissionEditors.size || inFlight.size || recoveries.size);
  releasePending = busy();
  if (releasePending || listens((await settings()).mode)) return;
  if ((await transactions()).some(needsDownloads) || !await hasDownloads()) return;
  if (generation !== permissionGeneration) return;
  releasePending = busy();
  if (!releasePending) await chrome.permissions.remove({ permissions: ['downloads'] });
}

let recovery, remindersReady;
function recover() {
  // Worker startup and an alarm can arrive in the same event loop turn.
  if (!recovery) recovery = sweep().finally(() => { recovery = null; });
  return recovery;
}

// Drain actions for the same record in order. A user may remove or update B
// while an unrelated A holds up a sweep, so never act on the sweep's snapshot.
const recoveries = new Map();
async function recoverRecord(id, decision, snapshot) {
  const previous = recoveries.get(id);
  const operation = (previous ?? Promise.resolve()).catch(() => {}).then(async () => {
    const key = transactionKey(id);
    const tx = (await store.get(key))[key];
    if (!tx || tx.id !== id || handoff.active.has(id)) return false;
    // A queued recovery must not turn into a resend on a newer record. Removing
    // a record still applies by id after an in-progress commit has settled.
    if (decision !== 'forget') {
      if (!snapshot || tx.id !== snapshot.id || tx.phase !== snapshot.phase ||
          tx.revision !== snapshot.revision || tx.attempts !== snapshot.attempts ||
          tx.created !== snapshot.created || tx.browserId !== snapshot.browserId) return false;
      if (decision !== 'auto' && decision !== recoveryAction(tx)) return false;
    }
    await handoff.recover(tx, decision);
    return true;
  });
  recoveries.set(id, operation);
  try {
    return await operation;
  } finally {
    if (recoveries.get(id) === operation) recoveries.delete(id);
  }
}

async function sweep() {
  // Seed the live set once. Later alarms may finish reading an old snapshot
  // after the user has already dismissed its reminders.
  const scan = pending();
  remindersReady ??= scan.then(entries => {
    for (const tx of entries) if (tx.resumeInBrowser) browserReminders.add(transactionKey(tx.id));
  }, () => { remindersReady = undefined; });
  const entries = await scan;
  const browser = [], native = [];
  for (const tx of entries) {
    if (!isWaiting(tx)) (needsDownloads(tx) ? browser : native).push(tx);
  }
  // Waiting records have no automatic side effects. Re-read and validate
  // only actionable records, prioritizing downloads paused by the extension.
  for (const tx of [...browser, ...native]) await recoverRecord(tx.id, 'auto', tx);
  const generation = reminderGeneration;
  const remaining = await pending();
  if (remaining.some(tx => !isWaiting(tx))) await armRecovery();
  const waiting = remaining.filter(tx => isWaiting(tx) &&
    (!tx.resumeInBrowser || browserReminders.has(transactionKey(tx.id))));
  if (waiting.length) {
    const key = browserReminders.size ? 'resumeInBrowser'
      : waiting.every(tx => tx.phase === 'missing') ? 'missingTransaction' : 'needsReview';
    // A manual decision may have completed while storage was replying or
    // while the previous notice was publishing. Reject both stale cases.
    await updateNotice(() => {
      if (generation === reminderGeneration) return publishNotice(false, key);
    });
  } else if (!remaining.length && (browser.length || native.length)) {
    // A successful automatic abort can remove the last record silently.
    await clearReminder();
  }
  if (entries.length) await releasePermission();
}

async function intercept(item) {
  if (inFlight.has(item.id) || item.incognito || item.paused || item.byExtensionId) return;
  const generation = permissionGeneration;
  const browserId = item.id;
  inFlight.add(browserId);
  const pause = {};
  handoff.pauses.set(browserId, pause);
  try {
    const prefs = await settings();
    if (generation !== permissionGeneration || pause.ended || !listens(prefs.mode)) return;
    // Skip even the delayed metadata lookups when we already know this item
    // would require a prompt and another confirmation is pending.
    if (handoff.promptBusy() && (prefs.mode === 'ask' ||
        /^http:/i.test(item.url) || /^http:/i.test(item.finalUrl))) return;
    // Chromium may report the filename or size a little after onCreated.
    for (const delay of [80, 180, 400, 750]) {
      if (item.filename && item.totalBytes > 0 && item.finalUrl) break;
      await new Promise(resolve => setTimeout(resolve, delay));
      if (generation !== permissionGeneration || pause.ended) return;
      item = await lookup(item.id);
      if (!item || item.state !== 'in_progress' || item.paused) return;
    }
    if (generation === permissionGeneration) await handoff.automatic(item, prefs, generation);
  } finally {
    handoff.pauses.delete(browserId);
    inFlight.delete(browserId);
    // A download seen between onAdded and the settings write never owned
    // the new grant. Only finish a cleanup already requested or invalidated.
    if (releasePending || generation !== permissionGeneration) await releasePermission();
  }
}

function onCreated(item) {
  run(intercept(item));
}

function onChanged(delta) {
  handoff.onDownloadChanged(delta);
}

function bindListener() {
  const event = chrome.downloads?.onCreated;
  if (event && !event.hasListener(onCreated)) event.addListener(onCreated);
  // Keep this listener during rollback even if the user has just disabled
  // interception. The permission may be held briefly for active transfers.
  const changed = chrome.downloads?.onChanged;
  if (changed && !changed.hasListener(onChanged)) changed.addListener(onChanged);
}

let modeGeneration = 0;
async function refreshMode() {
  const generation = ++modeGeneration;
  const prefs = await settings();
  if (generation !== modeGeneration) return;
  for (const prompt of prompts.values()) prompt.finish(false);
  await new Promise(resolve => chrome.contextMenus.removeAll(resolve));
  if (generation !== modeGeneration) return;
  if (prefs.mode !== 'off') {
    await languageReady;
    if (generation !== modeGeneration) return;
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
      if (!['recover', 'resend', 'forget'].includes(message.decision)) return false;
      await remindersReady;
      const resolved = await recoverRecord(message.id, message.decision, message.snapshot);
      if (resolved) await clearReminder(message.id);
      await releasePermission();
      return resolved;
    }
  }
  return false;
}

chrome.runtime.onMessage.addListener((message, sender, respond) => {
  if (sender.id !== chrome.runtime.id) return;
  dispatch(message).then(respond, () => respond(false));
  return true;
});

// An options page requests downloads in the original user gesture, then
// persists its mode. Retain the grant until the write completes. Closing a
// page early disconnects its port too, so no orphan timeout is required.
chrome.runtime.onConnect.addListener(port => {
  if (port.name !== 'save-download-mode' || port.sender?.id !== chrome.runtime.id) return;
  permissionEditors.add(port);
  port.onDisconnect.addListener(() => {
    permissionEditors.delete(port);
    if (!permissionEditors.size) run(releasePermission());
  });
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
  if (changes.settings) {
    permissionGeneration++;
    run(refreshMode());
  }
});
chrome.permissions.onAdded.addListener(change => {
  if (change.permissions?.includes('downloads')) permissionGeneration++;
  bindListener();
});
chrome.permissions.onRemoved.addListener(change => {
  if (!change.permissions?.includes('downloads')) return;
  const generation = ++permissionGeneration;
  handoff.pauses.clear();
  run(withSettingsLock(async () => {
    const prefs = await settings();
    if (generation === permissionGeneration && listens(prefs.mode)) {
      await store.set({ settings: { ...prefs, mode: 'manual' } });
      return true;
    }
  }).then(revoked => revoked && notify(false, 'revoked')));
});
chrome.alarms.onAlarm.addListener(alarm => {
  if (alarm.name === recoverAlarm) run(recover());
});

// Register synchronously on each service worker start to catch the waking event.
bindListener();
run(recover());
