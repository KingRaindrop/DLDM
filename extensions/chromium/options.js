import { defaults, listens, parseSettings } from './rules.js';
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

const [saved, selected, color] = await Promise.all([store.get('settings'), readLanguage(), readColor()]);
let previous = saved.settings ?? defaults;
function setForm(prefs) {
  previous = prefs;
  for (const [name, value] of Object.entries(prefs)) {
    form.elements[name].value = Array.isArray(value) ? value.join(', ') : value;
  }
  showMode();
}
applyLanguage(selected);
chooseColor(color);
get('main').hidden = false;
setForm(previous);
form.addEventListener('input', showMode);
form.addEventListener('submit', async e => {
  e.preventDefault();
  get('#save').disabled = true;
  try {
    const fields = Object.fromEntries(new FormData(form));
    for (const name of ['allow', 'block', 'types', 'minMiB']) {
      if (!(name in fields)) fields[name] = String(previous[name]);
    }
    const prefs = parseSettings(fields);
    // Request the optional permission directly in this click, before any async work.
    if (listens(prefs.mode) && !await chrome.permissions.request(permission)) {
      setForm(previous);
      status(result, false, 'denied');
      return;
    }
    await store.set({ settings: prefs });
    previous = prefs;
    status(result, true, 'saved');
  } catch (err) {
    status(result, false, Object.hasOwn(catalogs.en, err.message) ? err.message : 'saveFailed');
  } finally {
    get('#save').disabled = false;
  }
});

get('#ping').onclick = async () => {
  get('#ping').disabled = true;
  status(connection, true, 'connecting');
  try {
    await send({ type: 'ping' });
    await showNotice();
  } catch {
    status(connection, false, 'testFailed');
  } finally {
    get('#ping').disabled = false;
  }
};

async function showNotice() {
  const { notice } = await store.get('notice');
  if (notice) status(connection, notice.ok, noticeKey(notice));
}

async function showPending() {
  const entries = await send({ type: 'pending' });
  if (!Array.isArray(entries)) return;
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
    };
    recordLabels.push(updateLabel);
    updateLabel();
    row.append(label);
    const addAction = (decision, key) => {
      const b = document.createElement('button');
      b.className = 'tonal';
      b.dataset.i18n = key;
      b.textContent = t(language, key);
      b.onclick = async () => {
        if (decision === 'retry' && tx.phase === 'uncertain' &&
            !confirm(t(language, 'checkRetry'))) return;
        if (decision === 'forget' &&
            !confirm(t(language, 'checkForget'))) return;
        b.disabled = true;
        try {
          await send({ type: 'resolve', id: tx.id, decision });
        } finally {
          await showPending();
        }
      };
      row.append(b);
    };
    if (tx.phase === 'committing' || tx.phase === 'uncertain') addAction('retry', 'resend');
    else if (tx.phase !== 'pausing') addAction('retry', 'recover');
    addAction('forget', 'forget');
    records.append(row);
  }
}

chrome.storage.onChanged.addListener((changes, area) => {
  if (area !== 'local') return;
  if (changes.uiLanguage) applyLanguage(changes.uiLanguage.newValue);
  if (changes.uiAccent) chooseColor(changes.uiAccent.newValue);
  if (changes.notice) showNotice();
  if (changes.settings?.newValue?.mode === 'manual' && listens(previous.mode)) {
    setForm(changes.settings.newValue);
  }
  if (Object.keys(changes).some(key => key.startsWith('tx:'))) setTimeout(showPending, 400);
});
await Promise.all([showNotice(), showPending()]);
