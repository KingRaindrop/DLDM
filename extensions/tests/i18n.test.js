import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { catalogs, languageFor, noticeKey, preference, readLanguage, t } from '../chromium/i18n.js';

const read = file => readFile(new URL('../chromium/' + file, import.meta.url), 'utf8');

test('browser language fallback, overrides and independent persisted preferences', async t => {
  for (const code of ['zh', 'zh-Hans-CN', 'zh-TW', 'ZH_hk']) {
    assert.equal(languageFor(undefined, code), 'zh');
    assert.equal(languageFor('en', code), 'en');
  }
  assert.equal(languageFor('zh', 'en-GB'), 'zh');
  assert.equal(languageFor('auto', 'fr-FR'), 'en');
  assert.equal(languageFor('unknown', 'zh-CN'), 'zh');
  assert.equal(preference('constructor'), 'auto');
  assert.equal(preference('__proto__'), 'auto');
  globalThis.chrome = {
    storage: { local: { async get(key) {
      assert.equal(key, 'uiLanguage');
      return { uiLanguage: 'en' };
    } } }
  };
  t.after(() => { delete globalThis.chrome; });
  assert.equal(await readLanguage(), 'en');
});

test('all language catalogs cover page text, validation and notices with equivalent placeholders', async () => {
  const placeholders = text => (text.match(/\{\w+\}/g) ?? []).sort();
  for (const [code, catalog] of Object.entries(catalogs)) {
    assert.deepEqual(Object.keys(catalog).sort(), Object.keys(catalogs.en).sort());
    for (const [key, value] of Object.entries(catalog)) {
      assert.ok(value.trim(), code + '.' + key);
      assert.deepEqual(placeholders(value), placeholders(catalogs.en[key]));
    }
  }
  for (const file of ['options.html', 'confirm.html', 'rules.js', 'worker.js', 'handoff.js', 'options.js']) {
    const text = await read(file);
    const keys = file.endsWith('.html') ? /data-i18n="(\w+)"/g :
      file === 'rules.js' ? /throw Error\('(\w+)'/g : /(?:notify|status)\([^)]*?(?:true|false), '(\w+)'/g;
    const matches = Array.from(text.matchAll(keys));
    assert.ok(matches.length, file);
    for (const [, key] of matches) assert.ok(Object.hasOwn(catalogs.en, key), file + ' ' + key);
  }
  assert.equal(t('en', 'resumeIn', { seconds: 9 }), 'Browser download resumes in 9 s');
  assert.equal(t('zh', 'cancelIn', { seconds: 1 }), '1 秒后自动取消');
  assert.equal(t('zh', 'browserRecord', { id: 18 }), '浏览器任务 #18');
  assert.equal(noticeKey({ text: 'DLDM 已接收下载任务。' }), 'accepted');
  assert.equal(noticeKey({ key: 'connected' }), 'connected');
});

test('the manifest has local names, descriptions and tooltips for both browser languages', async () => {
  const manifest = JSON.parse(await read('manifest.json'));
  assert.equal(manifest.default_locale, 'en');
  for (const locale of ['en', 'zh_CN', 'zh_TW']) {
    const messages = JSON.parse(await read('_locales/' + locale + '/messages.json'));
    for (const field of [manifest.name, manifest.description, manifest.action.default_title]) {
      const [, key] = field.match(/^__MSG_(\w+)__$/);
      const value = messages[key].message;
      assert.match(value, /DLDM/);
      assert.equal(/\p{Script=Han}/u.test(value), locale !== 'en');
    }
  }
});

function mockPage(context, elements, data, sendMessage) {
  const old = new Map();
  const expose = (name, value) => {
    old.set(name, globalThis[name]);
    globalThis[name] = value;
  };
  context.after(() => {
    for (const [name, value] of old) {
      if (value === undefined) delete globalThis[name];
      else globalThis[name] = value;
    }
  });
  for (const [selector, key] of Object.entries(elements)) {
    elements[selector] = { dataset: key ? { i18n: key } : {}, classList: { toggle() {} } };
  }
  const listeners = [];
  const store = {
    async get(key) { return { [key]: data[key] }; },
    async set(values) {
      Object.assign(data, values);
      const changes = Object.entries(values).map(([key, newValue]) => [key, { newValue }]);
      for (const callback of listeners) callback(Object.fromEntries(changes), 'local');
    }
  };
  expose('document', {
    documentElement: { dataset: {}, style: { setProperty() {} } }, addEventListener() {},
    createElement: () => ({
      style: { setProperty() {} }, setAttribute(k, v) { this[k] = v; },
      dataset: {}, children: [], append(child) { this.children.push(child); }
    }),
    querySelector: selector => elements[selector],
    querySelectorAll: selector => selector === '[data-i18n]'
      ? Object.values(elements).filter(element => element.dataset.i18n) : []
  });
  expose('chrome', {
    i18n: { getUILanguage: () => 'zh-CN' },
    runtime: { sendMessage },
    storage: { local: store, onChanged: { addListener(fn) { listeners.push(fn); } } }
  });
  return { expose, store };
}

async function optionsPage(context, data, sendMessage, beforeLoad) {
  const page = {
    main: '', '#preferences': '', '#language': '', '#connection': 'testHelp', '#notice': '', '#result': '',
    '#disclosure': '', '#rules': '', '#automatic': '', '#records': '', '#pending': '',
    '#ping': 'test', '#save': 'save', '#swatches': '', '#color-name': ''
  };
  const { expose } = mockPage(context, page, data, sendMessage);
  const options = [];
  const colors = [];
  page['#swatches'].append = swatch => colors.push(swatch);
  expose('Option', class Option {
    constructor(label, value) { this.label = label; this.value = value; }
  });
  page['#language'].add = option => options.push(option);
  let record;
  page['#records'].replaceChildren = () => { record = undefined; };
  page['#records'].append = row => { record = row; };
  const fields = { mode: {}, allow: {}, types: {}, block: {}, minMiB: {} };
  Object.assign(page['#preferences'], {
    elements: fields, addEventListener(name, fn) { this[name] = fn; }
  });
  beforeLoad?.(chrome.storage.local);
  await import('../chromium/options.js?test=' + encodeURIComponent(context.name));
  return { page, colors, options, fields, expose, current: () => record };
}

for (const outcome of ['saved', 'denied', 'revoked']) {
  test('downloads permission is checked through the end of a save (' + outcome + ')', async context => {
    const data = {};
    const { page, expose } = await optionsPage(context, data, async () => []);
    expose('FormData', class {
      constructor() { return Object.entries({ mode: 'ask' }); }
    });
    const events = [];
    chrome.runtime.connect = ({ name }) => {
      events.push(name);
      return { disconnect() { events.push('closed'); } };
    };
    chrome.permissions = {
      async request() { events.push('requested'); return outcome !== 'denied'; },
      async contains() { return outcome !== 'revoked' || !data.settings; }
    };
    const save = page['#preferences'].submit({ preventDefault() {} });
    assert.deepEqual(events, ['save-download-mode', 'requested']);
    await save;
    assert.equal(events.at(-1), 'closed');
    assert.equal(page['#result'].dataset.i18n, outcome);
    assert.equal(data.settings?.mode, { saved: 'ask', denied: undefined, revoked: 'manual' }[outcome]);
    assert.equal(page['#save'].disabled, false);
  });
}

const autoRules = {
  mode: 'auto', allow: ['allowed.example'], types: ['rar'], minMiB: 12, block: ['hidden.example']
};

async function ruleEditor(context, data) {
  const { page, expose, fields } = await optionsPage(context, data, async () => []);
  const form = page['#preferences'];
  expose('FormData', class {
    constructor() {
      const keys = fields.mode.value === 'auto' ? Object.keys(fields)
        : fields.mode.value === 'ask' ? ['mode', 'block'] : ['mode'];
      return keys.map(name => [name, fields[name].value]);
    }
  });
  chrome.runtime.connect = () => ({ disconnect() {} });
  chrome.permissions = { async request() { return true; }, async contains() { return true; } };
  return {
    fields,
    edit(name, value) { fields[name].value = value; form.input(); },
    async save() {
      await form.submit({ preventDefault() {} });
      assert.equal(form.inert, false);
      return page['#result'].dataset.i18n;
    }
  };
}

test('a second options page follows external edits and cannot reset hidden rules', async context => {
  const data = {};
  const { fields, edit, save } = await ruleEditor(context, data);
  await chrome.storage.local.set({ settings: autoRules });
  assert.equal(fields.mode.value, 'auto');
  assert.equal(fields.minMiB.value, '12');
  edit('mode', 'off');
  // Another page updates rules while this form is already hiding them.
  const latest = { ...autoRules, allow: ['new.example'], minMiB: 21 };
  await chrome.storage.local.set({ settings: latest });
  assert.equal(fields.mode.value, 'off');
  assert.equal(await save(), 'saved');
  assert.deepEqual(data.settings, { ...latest, mode: 'off' });
  assert.equal(fields.allow.value, 'new.example');
  await chrome.storage.local.set({ settings: undefined });
  assert.equal(fields.mode.value, 'manual');
  assert.equal(fields.minMiB.value, '10');
});

test('a save merges just the edited fields with changes during the permission prompt', async context => {
  const data = { settings: autoRules };
  const { fields, edit, save } = await ruleEditor(context, data);
  const request = Promise.withResolvers();
  chrome.permissions.request = () => request.promise;
  edit('types', '.zip, RAR');
  const submitted = save();
  const latest = { ...autoRules, allow: ['new.example'], minMiB: 23, block: [] };
  await chrome.storage.local.set({ settings: latest });
  request.resolve(true);
  assert.equal(await submitted, 'saved');
  assert.deepEqual(data.settings, { ...latest, types: ['zip', 'rar'] });
  assert.equal(fields.minMiB.value, '23');
});

test('same-field conflict retains the draft and requires an explicit retry', async context => {
  const data = { settings: autoRules };
  const { fields, edit, save } = await ruleEditor(context, data);
  edit('minMiB', '33');
  const latest = { ...autoRules, minMiB: 29, block: ['other.example'] };
  await chrome.storage.local.set({ settings: latest });
  assert.equal(await save(), 'settingsConflict');
  assert.deepEqual(data.settings, latest);
  assert.equal(fields.minMiB.value, '33');
  assert.equal(fields.block.value, 'other.example');
  assert.equal(await save(), 'saved');
  assert.deepEqual(data.settings, { ...latest, minMiB: 33 });
});

test('an in-flight initial settings or notice read cannot undo newer change events', async context => {
  const data = { notice: { key: 'needsReview', ok: false } };
  const { page, fields } = await optionsPage(context, data, async () => [], store => {
    const read = store.get;
    store.get = async key => {
      const snapshot = await read(key);
      if (key === 'settings') await store.set({ settings: autoRules });
      if (key === 'notice') await store.set({ notice: { key: 'connected', ok: true } });
      return snapshot;
    };
  });
  assert.equal(fields.mode.value, 'auto');
  assert.equal(page['#connection'].dataset.i18n, 'connected');
  assert.equal(page['#notice'].hidden, true);
});

test('options picker translates saved notices without submitting unsaved rules', async context => {
  const data = { uiLanguage: 'en', notice: { ok: true, text: '本地下载程序连接正常。' } };
  const { page, colors, options, fields, current } = await optionsPage(context, data, async message => {
    assert.deepEqual(message, { type: 'pending' });
    return [{ id: 'M', phase: 'missing', browserId: 7, created: 1 }];
  });
  const record = current();
  assert.equal(document.documentElement.lang, 'en');
  assert.equal(page['#language'].value, 'en');
  assert.deepEqual(options.map(option => option.value), Object.keys(catalogs));
  assert.equal(page['#connection'].textContent, catalogs.en.connected);
  assert.ok(record.children[0].textContent.includes(catalogs.en.missingTransaction));
  assert.deepEqual(record.children.slice(1).map(b => b.dataset.i18n), ['forget']);
  fields.allow.value = 'unsaved.example';
  assert.equal(colors.length, 16);
  assert.equal(document.documentElement.dataset.accent, 'amber');
  const sky = colors.find(color => color.value === 'sky');
  assert.equal(sky['aria-label'], 'Sky blue');
  sky.checked = true;
  await sky.onchange();
  assert.equal(data.uiAccent, 'sky');
  assert.equal(document.documentElement.dataset.accent, 'sky');
  page['#language'].value = 'auto';
  await page['#language'].onchange();
  assert.equal(data.uiLanguage, 'auto');
  assert.equal(page['#color-name'].textContent, '晴空蓝');
  assert.equal(sky['aria-label'], '晴空蓝');
  assert.equal(data.settings, undefined);
  assert.equal(fields.allow.value, 'unsaved.example');
  assert.equal(page['#save'].textContent, '保存设置');
  assert.equal(page['#connection'].textContent, catalogs.zh.connected);
  assert.ok(record.children[0].textContent.includes(catalogs.zh.missingTransaction));
});

test('options retain a browser-only reminder and never offer an automatic resend', async context => {
  const { page, current } = await optionsPage(context, {}, async () => [
    { id: 'P', phase: 'browser', browserId: 42, created: 1, resumeInBrowser: true }
  ]);
  const record = current();
  assert.ok(record.children[0].textContent.includes(catalogs.zh.resumeInBrowser));
  assert.match(record.children[0].textContent, /#42/);
  assert.deepEqual(record.children.slice(1).map(b => b.dataset.i18n), ['forget']);
  page['#language'].value = 'en';
  await page['#language'].onchange();
  assert.ok(record.children[0].textContent.includes(catalogs.en.resumeInBrowser));
});

test('connection results and a pending reminder stay independent in both languages', async context => {
  let online = true;
  const notice = { ok: false, key: 'resumeInBrowser' };
  const { page } = await optionsPage(context, { notice }, async msg =>
    msg.type === 'ping' ? online : []);
  for (online of [true, false]) {
    await page['#ping'].onclick();
    const key = online ? 'connected' : 'disconnected';
    assert.equal(page['#connection'].dataset.i18n, key);
    assert.equal(page['#notice'].hidden, false);
    assert.equal(page['#notice'].dataset.i18n, 'resumeInBrowser');
    await chrome.storage.local.set({ notice, uiLanguage: 'en' });
    await new Promise(resolve => setImmediate(resolve));
    assert.equal(page['#connection'].textContent, catalogs.en[key]);
    assert.equal(page['#notice'].textContent, catalogs.en.resumeInBrowser);
  }
});

test('a batch of reminders schedules a single list read and coalesces in-flight changes', async context => {
  context.mock.timers.enable({ apis: ['setTimeout'] });
  const gate = Promise.withResolvers();
  let requests = 0;
  const rows = Array.from({ length: 100 }, (_, i) => ({
    id: String(i), phase: 'browser', browserId: i + 1, created: 1, resumeInBrowser: true
  }));
  const { page } = await optionsPage(context, {}, async () => {
    if (++requests === 1) return [];
    if (requests === 2) {
      await gate.promise;
      return rows.slice(0, 50);
    }
    return rows;
  });
  const rendered = [];
  page['#records'].append = row => rendered.push(row);
  for (const tx of rows.slice(0, 50)) await chrome.storage.local.set({ ['tx:' + tx.id]: tx });
  context.mock.timers.tick(400);
  assert.equal(requests, 2);
  for (const tx of rows.slice(50)) await chrome.storage.local.set({ ['tx:' + tx.id]: tx });
  context.mock.timers.tick(400);
  assert.equal(requests, 2);
  gate.resolve();
  await new Promise(resolve => setImmediate(resolve));
  assert.equal(requests, 3);
  assert.equal(rendered.length, 100);
  assert.match(rendered[99].children[0].textContent, /#100/);
  assert.ok(rendered.every(row => row.children[0].textContent.includes(catalogs.zh.resumeInBrowser)));
  assert.equal(page['#pending'].hidden, false);
});

test('options refresh stale recovery and only resend after explicit confirmation of the new snapshot', async context => {
  const seen = { id: 'A', browserId: 4, created: 1, attempts: 3, phase: 'cancelling' };
  const changed = { ...seen, phase: 'uncertain', revision: 1 };
  const actions = [];
  const { current, expose } = await optionsPage(context, {}, async message => {
    if (message.type === 'pending') return [actions.length ? changed : seen];
    actions.push(message);
    return false;
  });
  const prompts = [];
  let accept = false;
  expose('confirm', text => { prompts.push(text); return accept; });
  assert.equal(current().children[1].textContent, catalogs.zh.recover);
  await current().children[1].onclick();
  assert.deepEqual(prompts, []);
  assert.deepEqual(actions, [{ type: 'resolve', id: 'A', decision: 'recover', snapshot: seen }]);
  assert.equal(current().children[1].textContent, catalogs.zh.resend);
  await current().children[1].onclick();
  assert.equal(actions.length, 1);
  accept = true;
  await current().children[1].onclick();
  assert.deepEqual(prompts, [catalogs.zh.checkRetry, catalogs.zh.checkRetry]);
  assert.deepEqual(actions[1], { type: 'resolve', id: 'A', decision: 'resend', snapshot: changed });
});

test('an open HTTP prompt changes language without replying, changing host or scheduling another timer', async context => {
  const page = {
    main: '', h1: 'chooseMode', '#warning': '', '#browser': 'useBrowser',
    '#accept': 'useApp', '#clock': '', '#filename': '', '#source': ''
  };
  const calls = [];
  const { expose, store } = mockPage(context, page, { uiLanguage: 'en' }, async message => {
    calls.push(message);
    return { manual: true, warning: 'http', host: 'example.org', expires: Date.now() + 15000 };
  });
  let timer;
  expose('location', { search: '?id=sample' });
  expose('setTimeout', callback => { assert.equal(timer, undefined); timer = callback; });
  page['#browser'].focus = () => {};
  await import('../chromium/confirm.js');
  assert.equal(page['#warning'].textContent, catalogs.en.httpWarning);
  assert.equal(page['#browser'].textContent, 'Cancel');
  assert.equal(page['#accept'].textContent, 'Continue download');
  assert.match(page['#clock'].textContent, /Cancels in/);
  await store.set({ uiAccent: 'teal' });
  assert.equal(document.documentElement.dataset.accent, 'teal');
  await store.set({ uiAccent: '__proto__' });
  assert.equal(document.documentElement.dataset.accent, 'amber');
  await store.set({ uiLanguage: 'zh' });
  assert.equal(page['#warning'].textContent, catalogs.zh.httpWarning);
  assert.equal(page['#browser'].textContent, '取消');
  assert.equal(page['#filename'].textContent, 'example.org');
  assert.deepEqual(calls, [{ type: 'prompt', id: 'sample' }]);
});
