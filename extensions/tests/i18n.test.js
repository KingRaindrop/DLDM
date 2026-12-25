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
    createElement: () => ({ style: { setProperty() {} }, setAttribute(k, v) { this[k] = v; } }),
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

test('options picker translates saved notices without submitting unsaved rules', async context => {
  const data = { uiLanguage: 'en', notice: { ok: true, text: '本地下载程序连接正常。' } };
  const page = {
    main: '', '#preferences': '', '#language': '', '#connection': 'testHelp', '#result': '',
    '#disclosure': '', '#rules': '', '#automatic': '', '#records': '', '#pending': '',
    '#ping': 'test', '#save': 'save', '#swatches': '', '#color-name': ''
  };
  const { expose } = mockPage(context, page, data, async message => {
    assert.deepEqual(message, { type: 'pending' });
    return [];
  });
  const options = [];
  const colors = [];
  page['#swatches'].append = swatch => colors.push(swatch);
  expose('Option', class Option {
    constructor(label, value) { this.label = label; this.value = value; }
  });
  page['#language'].add = option => options.push(option);
  page['#records'].replaceChildren = () => {};
  const fields = { mode: {}, allow: {}, types: {}, block: {}, minMiB: {} };
  Object.assign(page['#preferences'], { elements: fields, addEventListener() {} });
  await import('../chromium/options.js');
  assert.equal(document.documentElement.lang, 'en');
  assert.equal(page['#language'].value, 'en');
  assert.deepEqual(options.map(option => option.value), Object.keys(catalogs));
  assert.equal(page['#connection'].textContent, catalogs.en.connected);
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
