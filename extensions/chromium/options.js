import { defaults, listens, parseSettings, withSettingsLock } from './rules.js';
import { recoveryAction } from './handoff.js';
import { catalogs, languageFor, noticeKey, preference, readLanguage, t, translatePage } from './i18n.js';

import { applyColor, colors, colorKey, readColor } from './accent.js';

const get = selector => document.querySelector(selector);
const form = get('#preferences');
const store = chrome.storage.local;
const send = message => chrome.runtime.sendMessage(message);
const connection = get('#connection');
const result = get('#result');
const permission = { permissions: ['downloads'] };
const picker = get('#language');
let language;
let recordLabels = [];

for (const [code, catalog] of Object.entries(catalogs)) {
  const option = new Option(catalog.languageName, code);
  option.lang = code;
  picker.add(option);
}

const swatches = new Map();
for (const [id, [day, night]] of Object.entries(colors)) {
  const input = document.createElement('input');
  input.type = 'radio';
  input.name = 'uiAccent';
  input.value = id;
  input.style.setProperty('--day', day);
  input.style.setProperty('--night', night);
  input.onchange = async () => {
    if (!input.checked) return;
    chooseColor(id);
    try {
      await store.set({ uiAccent: id });
    } catch {
      chooseColor(await readColor());
      status(result, false, 'saveFailed');
    }
  };
  swatches.set(id, input);
  get('#swatches').append(input);
}

function chooseColor(value) {
  const id = applyColor(value);
  swatches.get(id).checked = true;
  get('#color-name').dataset.i18n = colorKey(id);
  get('#color-name').textContent = t(language, colorKey(id));
}

function applyLanguage(value) {
  picker.value = preference(value);
  language = languageFor(value);
  translatePage(language);
  for (const [id, input] of swatches) {
    input.title = t(language, colorKey(id));
    input.setAttribute('aria-label', input.title);
  }
  for (const update of recordLabels) update();
}

picker.onchange = async () => {
  try {
    await store.set({ uiLanguage: picker.value });
  } catch {
    applyLanguage(await readLanguage());
    status(result, false, 'saveFailed');
  }
};

function status(element, ok, key) {
  element.dataset.i18n = key;
  element.textContent = t(language, key);
  element.classList.toggle('error', !ok);
}

function showMode() {
  const mode = form.elements.mode.value;
  get('#disclosure').hidden = !listens(mode);
  get('#rules').hidden = !listens(mode);
  get('#automatic').hidden = mode !== 'auto';
  for (const input of document.querySelectorAll('#rules input')) {
    input.disabled = Boolean(input.closest('[hidden]'));
  }
  delete result.dataset.i18n;
  result.textContent = '';
}

const names = Object.keys(defaults);
const readSettings = async () => (await store.get('settings')).settings ?? defaults;
const displayValue = value => Array.isArray(value) ? value.join(', ') : String(value);

function parseForm(prefs, fields = {}) {
  return parseSettings(Object.fromEntries(names.map(name => [name, fields[name] ?? displayValue(prefs[name])])));
}

let previous;
function setForm(prefs, edits = {}) {
  previous = prefs;
  for (const name of names) form.elements[name].value = displayValue(edits[name] ?? prefs[name]);
  showMode();
}

function syncSettings(current) {
  if (form.inert || names.every(name => displayValue(previous[name]) === displayValue(current[name]))) return;
  // Preserve a draft's original baseline until the three-way merge on save.
  if (names.some(name => String(form.elements[name].value) !== displayValue(previous[name]))) return;
  setForm(current);
}

async function saveSettings(base, edits, needsDownloads) {
  const current = await readSettings();
  const merged = { ...current };
  for (const [name, value] of Object.entries(edits)) {
    if (displayValue(current[name]) !== displayValue(base[name]) &&
        displayValue(current[name]) !== displayValue(value)) {
      // Keep the draft, but rebase it so the user can explicitly retry.
      setForm(current, edits);
      status(result, false, 'settingsConflict');
      return;
    }
    merged[name] = value;
  }
  // Validate the combined rules as well, e.g. another page may have
  // removed the allow-list while this page switched to automatic mode.
  const prefs = parseForm(merged);
  if (needsDownloads && !await chrome.permissions.contains(permission)) {
    setForm(current);
    status(result, false, 'denied');
    return;
  }
  if (Object.keys(edits).length) await store.set({ settings: prefs });
  if (listens(prefs.mode) && !await chrome.permissions.contains(permission)) {
    // Revocation can arrive while storage is writing. The worker uses the
    // same lock and will see this rollback before attempting its own.
    const fallback = { ...prefs, mode: 'manual' };
    await store.set({ settings: fallback });
    setForm(fallback);
    status(result, false, 'revoked');
    return;
  }
  setForm(prefs);
  status(result, true, 'saved');
}

form.addEventListener('input', showMode);
form.addEventListener('submit', async e => {
  e.preventDefault();
  if (form.inert) return;
  get('#save').disabled = true;
  form.inert = true;
  let editor;
  try {
    const base = previous;
    const fields = Object.fromEntries(new FormData(form));
    const prefs = parseForm(base, fields);
    const edits = {};
    for (const name of names) {
      if (name in fields && displayValue(prefs[name]) !== displayValue(base[name])) edits[name] = prefs[name];
    }
    // Request the optional permission directly in this click, before any async work.
    const needsDownloads = listens(prefs.mode);
    if (needsDownloads) editor = chrome.runtime.connect({ name: 'save-download-mode' });
    if (needsDownloads && !await chrome.permissions.request(permission)) {
      setForm(await readSettings());
      status(result, false, 'denied');
      return;
    }
    await withSettingsLock(() => saveSettings(base, edits, needsDownloads));
  } catch (err) {
    status(result, false, Object.hasOwn(catalogs.en, err.message) ? err.message : 'saveFailed');
  } finally {
    editor?.disconnect();
    form.inert = false;
    get('#save').disabled = false;
  }
});

let tested = false;
get('#ping').onclick = async () => {
  tested = true;
  get('#ping').disabled = true;
  status(connection, true, 'connecting');
  try {
    const ok = await send({ type: 'ping' });
    status(connection, ok, ok ? 'connected' : 'disconnected');
  } catch {
    status(connection, false, 'testFailed');
  } finally {
    get('#ping').disabled = false;
  }
};

let noticeChanged = false;
function showNotice(notice) {
  const key = notice && noticeKey(notice);
  const isTest = key === 'connected' || key === 'disconnected';
  // A browser reminder owns the badge, but must not hide this page's ping.
  if (!tested && isTest) status(connection, notice.ok, key);
  const message = get('#notice');
  message.hidden = !notice || isTest;
  if (!message.hidden) status(message, notice.ok, key);
}

let pendingTimer, pendingRequest, refreshAgain;
function showPending() {
  clearTimeout(pendingTimer);
  pendingTimer = undefined;
  if (pendingRequest) {
    refreshAgain = true;
    return pendingRequest;
  }
  pendingRequest = readPending().finally(() => { pendingRequest = undefined; });
  return pendingRequest;
}

async function readPending() {
  do {
    refreshAgain = false;
    const entries = await send({ type: 'pending' });
    if (!refreshAgain && Array.isArray(entries)) renderPending(entries);
  } while (refreshAgain);
}

function renderPending(entries) {
  const records = get('#records');
  recordLabels = [];
  records.replaceChildren();
  get('#pending').hidden = !entries.length;
  for (const tx of entries) {
    const row = document.createElement('div');
    row.className = 'row';
    const label = document.createElement('span');
    const updateLabel = () => {
      const name = tx.browserId == null ? t(language, 'manualRecord')
        : t(language, 'browserRecord', { id: tx.browserId });
      label.textContent = name + ' · ' + new Date(tx.created).toLocaleTimeString(language);
      if (tx.phase === 'missing') label.textContent += ' · ' + t(language, 'missingTransaction');
      if (tx.resumeInBrowser) label.textContent += ' · ' + t(language, 'resumeInBrowser');
    };
    recordLabels.push(updateLabel);
    updateLabel();
    row.append(label);
    const addAction = decision => {
      const b = document.createElement('button');
      b.className = 'tonal';
      b.dataset.i18n = decision;
      b.textContent = t(language, decision);
      b.onclick = async () => {
        if (decision === 'resend' && !confirm(t(language, 'checkRetry'))) return;
        if (decision === 'forget' &&
            !confirm(t(language, 'checkForget'))) return;
        b.disabled = true;
        try {
          await send({ type: 'resolve', id: tx.id, decision, snapshot: tx });
        } finally {
          await showPending();
        }
      };
      row.append(b);
    };
    const action = recoveryAction(tx);
    if (action) addAction(action);
    addAction('forget');
    records.append(row);
  }
}

// Subscribe before the first reads. A change received while opening the
// page takes precedence over the snapshot that was already in flight.
let opening = {};
chrome.storage.onChanged.addListener((changes, area) => {
  if (area !== 'local') return;
  if (opening) {
    for (const name of ['settings', 'uiLanguage', 'uiAccent']) {
      if (changes[name]) opening[name] = changes[name].newValue;
    }
    return; // Notices and pending transactions are read after the form opens.
  }
  if (changes.uiLanguage) applyLanguage(changes.uiLanguage.newValue);
  if (changes.uiAccent) chooseColor(changes.uiAccent.newValue);
  if (changes.notice) {
    noticeChanged = true;
    showNotice(changes.notice.newValue);
  }
  if (changes.settings) syncSettings(changes.settings.newValue ?? defaults);
  // A sweep may update hundreds of records. Keep one timer for the whole
  // burst, with at most one outstanding list read and one follow-up.
  if (Object.keys(changes).some(key => key.startsWith('tx:'))) {
    pendingTimer ??= setTimeout(showPending, 400);
  }
});
const [saved, selected, color] = await Promise.all([readSettings(), readLanguage(), readColor()]);
applyLanguage('uiLanguage' in opening ? opening.uiLanguage : selected);
chooseColor('uiAccent' in opening ? opening.uiAccent : color);
setForm('settings' in opening ? opening.settings ?? defaults : saved);
opening = null;
get('main').hidden = false;
await Promise.all([store.get('notice').then(({ notice }) => {
  if (!noticeChanged) showNotice(notice);
}), showPending()]);
