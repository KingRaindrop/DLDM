import { test } from 'node:test';
import assert from 'node:assert/strict';
import { defaults } from '../chromium/rules.js';

function event() {
  const callbacks = new Set();
  return {
    addListener: callback => callbacks.add(callback),
    removeListener: callback => callbacks.delete(callback),
    hasListener: callback => callbacks.has(callback),
    emit: (...args) => { for (const callback of callbacks) callback(...args); },
    size: () => callbacks.size
  };
}

const tick = () => new Promise(resolve => setImmediate(resolve));

test('MV3 worker handles permission churn, context actions and duplicate events', async () => {
  const data = {};
  const menus = new Map();
  const calls = [];
  const id = 'joklcacfcndbkoimedhlknndiochioog';
  const extensionOrigin = 'chrome-extension://' + id + '/';
  const send = message => new Promise(resolve => chrome.runtime.onMessage.emit(message, { id }, resolve));
  let popup, title;
  const item = {
    id: 4, filename: 'C:\\a.zip', mime: 'application/zip', state: 'in_progress',
    url: 'https://site.example/a.zip', finalUrl: 'https://site.example/a.zip',
    danger: 'safe', totalBytes: 1024, paused: false
  };
  const downloads = {
    onCreated: event(),
    async search() { return [{ ...item }]; },
    async pause() { item.paused = true; },
    async resume() { item.paused = false; },
    async cancel() { item.state = 'interrupted'; item.error = 'USER_CANCELED'; }
  };
  const local = {
    async get(key) { return structuredClone(key ? { [key]: data[key] } : data); },
    async set(values) {
      Object.assign(data, structuredClone(values));
      const changes = Object.entries(values).map(([k, newValue]) => [k, { newValue }]);
      chrome.storage.onChanged.emit(Object.fromEntries(changes), 'local');
    },
    async remove(key) { delete data[key]; }
  };
  globalThis.chrome = {
    i18n: { getUILanguage: () => 'zh-CN' },
    runtime: {
      id, onMessage: event(), onInstalled: event(), onStartup: event(),
      getURL: path => extensionOrigin + path,
      async sendNativeMessage(name, msg) {
        assert.equal(name, 'com.dldm.bridge');
        calls.push(msg);
        return { ok: true };
      }
    },
    storage: { local, onChanged: event() },
    action: {
      onClicked: event(), setTitle(value) { title = value.title; }, setBadgeBackgroundColor() {}, setBadgeText() {}
    },
    windows: {
      onRemoved: event(),
      async create({ url }) { popup = new URL(url); return { id: 81 }; },
      async remove(id) { this.onRemoved.emit(id); }
    },
    alarms: { onAlarm: event(), get() {}, create() {} },
    contextMenus: {
      onClicked: event(),
      create(menu) { menus.set(menu.id, menu); },
      update(id, changes) { Object.assign(menus.get(id), changes); },
      removeAll(callback) { menus.clear(); callback(); }
    },
    permissions: {
      onAdded: event(), onRemoved: event(),
      async contains() { return Boolean(chrome.downloads); },
      async remove(change) {
        delete chrome.downloads;
        chrome.permissions.onRemoved.emit(change);
      }
    }
  };
  await import('../chromium/worker.js');
  chrome.runtime.onInstalled.emit();
  await tick();
  assert.equal(menus.size, 1);
  assert.equal(downloads.onCreated.size(), 0);
  const menuItemId = [...menus.keys()][0];
  assert.equal(menus.get(menuItemId).title, '使用 DLDM 下载');
  assert.equal(title, 'DLDM · 浏览器接管设置');
  chrome.contextMenus.onClicked.emit({ menuItemId, linkUrl: 'http://localhost/a.zip?key=secret' }, {});
  await tick();
  assert.deepEqual(calls, []);
  const manualId = popup.searchParams.get('id');
  const manual = await send({ type: 'prompt', id: manualId });
  assert.equal(manual.warning, 'http');
  assert.equal(manual.manual, true);
  assert.equal(manual.host, 'localhost');
  assert.doesNotMatch(JSON.stringify(manual), /a\.zip|secret/);
  await send({ type: 'answer', id: manualId, accept: true });
  await tick();
  assert.deepEqual(calls.map(m => m.action), ['prepare', 'commit']);
  assert.equal(calls[0].url, 'http://localhost/a.zip?key=secret');
  assert.equal(calls[0].manual, true);
  assert.equal(data.notice.ok, true);
  assert.equal(title, 'DLDM 已接收下载任务。');

  chrome.downloads = downloads;
  chrome.permissions.onAdded.emit({ permissions: ['downloads'] });
  await local.set({ settings: { ...defaults, mode: 'ask' } });
  await tick();
  downloads.onCreated.emit(item);
  await tick();
  assert.equal(item.paused, true);
  assert.equal(popup.pathname, '/confirm.html');
  const promptId = popup.searchParams.get('id');
  const prompt = await send({ type: 'prompt', id: promptId });
  assert.equal(prompt.filename, 'a.zip');
  assert.equal(prompt.warning, null);
  assert.equal(prompt.host, 'site.example');
  assert.equal(prompt.url, undefined);
  // Changing the extension language must leave the current prompt and permissions alone.
  const beforeLanguage = calls.length;
  await local.set({ uiLanguage: 'en' });
  await tick();
  assert.equal(menus.get(menuItemId).title, 'Download with DLDM');
  assert.equal(title, 'DLDM received the download.');
  assert.equal(item.paused, true);
  assert.deepEqual(await send({ type: 'prompt', id: promptId }), prompt);
  assert.deepEqual(data.settings, { ...defaults, mode: 'ask' });
  assert.equal(downloads.onCreated.size(), 1);
  assert.equal(calls.length, beforeLanguage);
  chrome.windows.onRemoved.emit(81);
  await tick();
  assert.equal(item.paused, false);
  assert.equal((await send({ type: 'prompt', id: promptId })), null);
  assert.equal(calls.at(-1).action, 'ping');

  await local.set({ settings: { ...defaults, mode: 'auto', allow: ['site.example'], minMiB: 0 } });
  await tick();
  assert.equal(downloads.onCreated.size(), 1);
  item.finalUrl = 'http://site.example/a.zip';
  downloads.onCreated.emit(item);
  await tick();
  assert.equal(item.paused, true);
  const autoId = popup.searchParams.get('id');
  const auto = await send({ type: 'prompt', id: autoId });
  assert.equal(auto.warning, 'http');
  assert.equal(auto.manual, false);
  await send({ type: 'answer', id: autoId, accept: false });
  await tick();
  assert.equal(item.paused, false);
  assert.equal(calls.at(-1).action, 'ping');

  const before = calls.length;
  item.finalUrl = item.url;
  downloads.onCreated.emit(item);
  downloads.onCreated.emit(item);
  await tick();
  assert.deepEqual(calls.slice(before).map(m => m.action), ['ping', 'prepare', 'commit']);
  assert.equal(calls.at(-2).manual, false);
  assert.equal(item.error, 'USER_CANCELED');

  await chrome.permissions.remove({ permissions: ['downloads'] });
  await tick();
  assert.equal(data.settings.mode, 'manual');
  await local.set({ settings: { ...defaults, mode: 'off' } });
  await tick();
  assert.equal(menus.size, 0);
  assert.match(title, /Download permission was revoked/);
  await local.set({ uiLanguage: 'auto' });
  await tick();
  assert.equal(menus.size, 0);
  assert.match(title, /下载管理权限已撤销/);
  assert.deepEqual(Object.keys(data).sort(), ['notice', 'settings', 'uiLanguage']);
  delete globalThis.chrome;
});
