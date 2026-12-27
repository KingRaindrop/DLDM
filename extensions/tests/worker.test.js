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

async function startWorker(context, data = {}, host = async () => ({ ok: true }), beforeStart) {
  const menus = new Map();
  const calls = [];
  const id = 'joklcacfcndbkoimedhlknndiochioog';
  const extensionOrigin = 'chrome-extension://' + id + '/';
  const send = message => new Promise(resolve => chrome.runtime.onMessage.emit(message, { id }, resolve));
  const ui = {};
  const item = {
    id: 4, filename: 'C:\\a.zip', mime: 'application/zip', state: 'in_progress',
    url: 'https://site.example/a.zip', finalUrl: 'https://site.example/a.zip',
    danger: 'safe', totalBytes: 1024, paused: false
  };
  const downloads = {
    onCreated: event(),
    onChanged: event(),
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
      id, onMessage: event(), onConnect: event(), onInstalled: event(), onStartup: event(),
      connect({ name }) {
        const port = { name, sender: { id }, onDisconnect: event(), disconnect() { this.onDisconnect.emit(); } };
        this.onConnect.emit(port);
        return port;
      },
      getURL: path => extensionOrigin + path,
      async sendNativeMessage(name, msg) {
        assert.equal(name, 'com.dldm.bridge');
        calls.push(msg);
        return host(msg);
      }
    },
    storage: { local, onChanged: event() },
    action: {
      onClicked: event(), setTitle(value) { ui.title = value.title; }, setBadgeBackgroundColor() {}, setBadgeText() {}
    },
    windows: {
      onRemoved: event(),
      async create({ url }) { ui.popup = new URL(url); return { id: 81 }; },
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
  context.after(() => { delete globalThis.chrome; });
  beforeStart?.(downloads, item, local);
  await import('../chromium/worker.js?test=' + encodeURIComponent(context.name));
  chrome.runtime.onInstalled.emit();
  await tick();
  return { menus, downloads, item, send, ui, data, calls, local };
}

test('MV3 worker handles permission churn, context actions and duplicate events', async context => {
  const { menus, downloads, item, send, ui, data, calls, local } = await startWorker(context);
  assert.equal(menus.size, 1);
  assert.equal(downloads.onCreated.size(), 0);
  const menuItemId = [...menus.keys()][0];
  assert.equal(menus.get(menuItemId).title, '使用 DLDM 下载');
  assert.equal(ui.title, 'DLDM · 浏览器接管设置');
  chrome.contextMenus.onClicked.emit({ menuItemId, linkUrl: 'http://localhost/a.zip?key=secret' }, {});
  await tick();
  assert.deepEqual(calls, []);
  const manualId = ui.popup.searchParams.get('id');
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
  assert.equal(ui.title, 'DLDM 已接收下载任务。');

  chrome.downloads = downloads;
  chrome.permissions.onAdded.emit({ permissions: ['downloads'] });
  await local.set({ settings: { ...defaults, mode: 'ask' } });
  await tick();
  downloads.onCreated.emit(item);
  await tick();
  assert.equal(item.paused, true);
  assert.equal(ui.popup.pathname, '/confirm.html');
  const promptId = ui.popup.searchParams.get('id');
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
  assert.equal(ui.title, 'DLDM received the download.');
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
  const autoId = ui.popup.searchParams.get('id');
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
  assert.match(ui.title, /Download permission was revoked/);
  await local.set({ uiLanguage: 'auto' });
  await tick();
  assert.equal(menus.size, 0);
  assert.match(ui.title, /下载管理权限已撤销/);
  assert.deepEqual(Object.keys(data).sort(), ['notice', 'settings', 'uiLanguage']);
});

test('an older menu removal callback cannot disable a newer automatic mode', async context => {
  const { downloads, local, menus, item, calls } = await startWorker(context);
  const auto = { ...defaults, mode: 'auto', allow: ['site.example'], minMiB: 0 };
  chrome.downloads = downloads;
  chrome.permissions.onAdded.emit({ permissions: ['downloads'] });
  await local.set({ settings: auto });
  await tick();
  const remove = chrome.contextMenus.removeAll;
  let stale;
  chrome.contextMenus.removeAll = callback => remove(() => { stale = callback; });
  await local.set({ settings: { ...auto, mode: 'off' } });
  await tick();
  chrome.contextMenus.removeAll = remove;
  await local.set({ settings: auto });
  await tick();
  stale();
  await tick();
  assert.equal(menus.size, 1);
  assert.equal(downloads.onCreated.size(), 1);
  downloads.onCreated.emit(item);
  await tick();
  assert.deepEqual(calls.map(c => c.action), ['ping', 'prepare', 'commit']);
});

test('a delayed settings read cannot recreate a menu after disabling', async context => {
  const { local, menus } = await startWorker(context);
  const gate = Promise.withResolvers();
  const read = local.get;
  let delayed = false;
  local.get = async key => {
    const snapshot = await read(key);
    if (key === 'settings' && !delayed) {
      delayed = true;
      await gate.promise;
    }
    return snapshot;
  };
  await local.set({ settings: defaults });
  await tick();
  assert.ok(delayed);
  await local.set({ settings: { ...defaults, mode: 'off' } });
  await tick();
  gate.resolve();
  await tick();
  assert.equal(menus.size, 0);
});

function pending(id, phase = 'committing') {
  return { id, phase, created: 1, attempts: 1 };
}

function resolve(snapshot, decision) {
  return { type: 'resolve', id: snapshot.id, decision, snapshot: structuredClone(snapshot) };
}

test('two recovery clicks cannot become an unconfirmed resend after the phase changes', async context => {
  const tx = { ...pending('A', 'cancelling'), browserId: 4, attempts: 3 };
  const { calls, downloads, item, send, data } = await startWorker(context, {
    settings: { ...defaults, mode: 'ask' }, 'tx:A': tx
  });
  chrome.downloads = downloads;
  item.paused = true;
  const [seen] = await send({ type: 'pending' });
  const recover = () => send(resolve(seen, 'recover'));
  assert.deepEqual(await Promise.all([recover(), recover()]), [true, false]);
  const [updated] = await send({ type: 'pending' });
  assert.equal(updated.phase, 'uncertain');
  assert.ok(updated.revision > 0);
  assert.equal(await send(resolve(seen, 'resend')), false);
  assert.equal(await send(resolve(updated, 'recover')), false);
  assert.equal(await send(resolve({ ...updated, revision: 0 }, 'resend')), false);
  assert.equal(await send({ type: 'resolve', id: 'A', decision: 'retry' }), false);
  assert.equal(await send({ type: 'resolve', id: 'A', decision: 'resend' }), false);
  assert.equal(item.paused, true);
  assert.deepEqual(calls, []);
  assert.equal(data.notice.key, 'uncertain');
  assert.equal(await send(resolve(updated, 'resend')), true);
  assert.deepEqual(calls, [{ action: 'commit', id: 'A' }]);
  assert.deepEqual(await send({ type: 'pending' }), []);
});

for (const scenario of ['switch to manual', 'cold start in manual', 'retry after lookup failure']) {
  test('download permission lasts until browser recovery finishes: ' + scenario, async context => {
    const gate = Promise.withResolvers();
    const mode = scenario === 'switch to manual' ? 'ask' : 'manual';
    const events = [];
    const { item, local, data, calls } = await startWorker(context, {
      settings: { ...defaults, mode },
      'tx:A': { ...pending('A', 'paused'), browserId: 4, attempts: 0 }
    }, undefined, (downloads, browser) => {
      chrome.downloads = downloads;
      browser.paused = true;
      downloads.search = async () => {
        events.push('lookup');
        await gate.promise;
        if (scenario === 'retry after lookup failure' && events.length === 1) throw Error('busy');
        return [{ ...browser }];
      };
      downloads.resume = async () => { events.push('resume'); browser.paused = false; };
      chrome.permissions.onRemoved.addListener(() => events.push('removed'));
    });
    if (mode === 'ask') await local.set({ settings: { ...defaults, mode: 'manual' } });
    await tick();
    assert.deepEqual(events, ['lookup']);
    assert.ok(chrome.downloads);
    gate.resolve();
    await tick();
    if (scenario === 'retry after lookup failure') {
      assert.deepEqual(events, ['lookup', 'lookup', 'removed']);
      chrome.alarms.onAlarm.emit({ name: 'dldm-recover' });
      await tick();
      assert.equal(events.length, 3);
    }
    assert.deepEqual(events.slice(-2), ['lookup', 'removed']);
    assert.equal(item.paused, true);
    assert.equal(chrome.downloads, undefined);
    assert.equal(data['tx:A'].phase, 'browser');
    assert.equal(data['tx:A'].resumeInBrowser, true);
    assert.deepEqual(calls, []);
  });
}

test('revocation while native prepare is pending aborts without cancelling or resending', async context => {
  const gate = Promise.withResolvers();
  const { item, downloads, data, calls, send } = await startWorker(context, {
    settings: { ...defaults, mode: 'auto', allow: ['site.example'], minMiB: 0 }
  }, async msg => {
    if (msg.action === 'prepare') await gate.promise;
    return { ok: true };
  });
  chrome.downloads = downloads;
  chrome.permissions.onAdded.emit({ permissions: ['downloads'] });
  downloads.onCreated.emit({ ...item });
  await tick();
  assert.deepEqual(calls.map(msg => msg.action), ['ping', 'prepare']);
  assert.equal(item.paused, true);
  await chrome.permissions.remove({ permissions: ['downloads'] });
  await tick();
  gate.resolve();
  await tick();
  assert.equal(data.settings.mode, 'manual');
  assert.equal(item.state, 'in_progress');
  assert.equal(item.paused, true);
  assert.deepEqual(calls.map(msg => msg.action), ['ping', 'prepare', 'abort']);
  assert.equal(calls[2].id, calls[1].id);
  assert.equal(data.notice.key, 'resumeInBrowser');
  const [reminder] = await send({ type: 'pending' });
  assert.equal(reminder.browserId, item.id);
  assert.equal(reminder.phase, 'browser');
  assert.equal(reminder.resumeInBrowser, true);
  assert.equal(await send(resolve(reminder, 'recover')), false);
  assert.equal(await send(resolve(reminder, 'resend')), false);
  assert.equal(await send(resolve(reminder, 'forget')), true);
  assert.deepEqual(await send({ type: 'pending' }), []);
  assert.equal(data.notice, undefined);
  assert.equal(calls.length, 3);
});

test('a slow first recovery cannot resubmit a forgotten or changed later record', async context => {
  const gate = Promise.withResolvers();
  const { data, send, calls } = await startWorker(context, {
    'tx:A': pending('A'), 'tx:B': pending('B'), 'tx:C': pending('C')
  }, async msg => {
    if (msg.id === 'A') await gate.promise;
    if (msg.id === 'C') throw Error('disconnect');
    return { ok: true };
  });
  assert.deepEqual(calls, [{ action: 'commit', id: 'A' }]);
  assert.equal(await send({ type: 'resolve', id: 'B', decision: 'forget' }), true);
  assert.equal(data['tx:B'], undefined);
  assert.equal(await send(resolve(data['tx:C'], 'resend')), true);
  assert.equal(data['tx:C'].attempts, 2);
  gate.resolve();
  await tick();
  assert.deepEqual(calls, [{ action: 'commit', id: 'A' }, { action: 'commit', id: 'C' }]);
  assert.equal(data['tx:B'], undefined);
  assert.equal(data['tx:C'].attempts, 2);
});

test('a forget action waits for its own retry without aborting the commit', async context => {
  const gate = Promise.withResolvers();
  const { data, send, calls } = await startWorker(context, { 'tx:A': pending('A', 'uncertain') },
    async () => { await gate.promise; throw Error('lost reply'); });
  const retry = send(resolve(data['tx:A'], 'resend'));
  await tick();
  assert.equal(data['tx:A'].phase, 'committing');
  const forget = send({ type: 'resolve', id: 'A', decision: 'forget' });
  await tick();
  gate.resolve();
  assert.deepEqual(await Promise.all([retry, forget]), [true, true]);
  assert.equal(data['tx:A'], undefined);
  assert.deepEqual(calls, [{ action: 'commit', id: 'A' }]);
});

test('explicit missing transaction stops retries, while a failed transport keeps its id', async context => {
  const { data, calls, send } = await startWorker(context, {
    'tx:A': pending('A'), 'tx:B': pending('B'), 'tx:C': pending('C')
  }, async msg => {
    if (msg.id === 'A') return { ok: false, code: 'unknown_transaction' };
    if (msg.id === 'B') return { ok: false, error: 'Unknown transaction' };
    throw Error('offline');
  });
  assert.equal(data['tx:A'].phase, 'missing');
  assert.equal(data['tx:B'].phase, 'missing');
  assert.equal(data['tx:C'].attempts, 2);
  assert.equal(data['tx:C'].phase, 'committing');
  assert.equal(await send(resolve(data['tx:A'], 'resend')), false);
  assert.equal(await send({ type: 'resolve', id: 'B', decision: 'forget' }), true);
  chrome.alarms.onAlarm.emit({ name: 'dldm-recover' });
  await tick();
  assert.deepEqual(calls.map(msg => msg.id), ['A', 'B', 'C', 'C']);
  assert.equal(data['tx:B'], undefined);
  assert.equal(data['tx:C'].attempts, 3);
  chrome.alarms.onAlarm.emit({ name: 'dldm-recover' });
  await tick();
  assert.equal(calls.length, 4);
});

test('an open manual popup keeps other prompted downloads out of native and browser APIs', async context => {
  const { downloads, item, send, ui, local, calls } = await startWorker(context);
  chrome.downloads = downloads;
  chrome.permissions.onAdded.emit({ permissions: ['downloads'] });
  await local.set({ settings: { ...defaults, mode: 'ask' } });
  await tick();
  chrome.contextMenus.onClicked.emit({ menuItemId: 'dldm-link', linkUrl: 'http://site.example/a.zip' }, {});
  await tick();
  const id = ui.popup.searchParams.get('id');
  let searches = 0;
  downloads.search = async () => { searches++; return [{ ...item }]; };
  downloads.onCreated.emit(item);
  downloads.onCreated.emit({ ...item, id: 5, filename: '', totalBytes: -1 });
  await new Promise(resolve => setTimeout(resolve, 125));
  await send({ type: 'answer', id, accept: false });
  await tick();
  assert.deepEqual(calls, []);
  assert.equal(searches, 0);
  assert.equal(item.paused, false);
});

const automatic = { ...defaults, mode: 'auto', allow: ['site.example'], minMiB: 0 };

for (const stage of ['initial settings', 'ping', 'settings after ping', 'writing pausing']) {
  test('a user pause before the extension request belongs to the browser: ' + stage, async context => {
    const gate = Promise.withResolvers();
    let blocked = false;
    const wait = () => { blocked = true; return gate.promise; };
    const { item, downloads, calls, local, send } = await startWorker(context,
      { settings: automatic }, async message => {
        if (message.action === 'ping' && stage === 'ping') await wait();
        return { ok: true };
      }, d => { chrome.downloads = d; });
    const get = local.get, set = local.set;
    local.get = async key => {
      if (key === 'settings' && !blocked &&
          (stage === 'initial settings' || (stage === 'settings after ping' && calls.length))) await wait();
      return get(key);
    };
    local.set = async entry => {
      await set(entry);
      if (stage === 'writing pausing' && Object.values(entry)[0]?.phase === 'pausing') await wait();
    };
    const transfers = [];
    for (const name of ['pause', 'resume', 'cancel']) downloads[name] = async () => transfers.push(name);
    downloads.onCreated.emit({ ...item });
    await tick();
    assert.ok(blocked);
    item.paused = true;
    downloads.onChanged.emit({ id: item.id, paused: { previous: false, current: true } });
    gate.resolve();
    await tick();
    assert.deepEqual(transfers, []);
    assert.ok(item.paused);
    assert.deepEqual(calls.map(m => m.action), stage === 'initial settings' ? [] : ['ping']);
    assert.deepEqual(await send({ type: 'pending' }), []);
  });
}

test('pausing schedules a wake before pause(), then a restart only asks for review', async context => {
  const alarms = [];
  const { item, downloads, data } = await startWorker(context,
    { settings: automatic }, undefined, d => {
      chrome.downloads = d;
      chrome.alarms.create = (name, options) => alarms.push({ name, ...options });
    });
  let checkpoint;
  downloads.pause = async () => {
    item.paused = true;
    checkpoint = structuredClone({ data, alarms });
    await new Promise(() => {}); // simulate worker termination before the next save
  };
  downloads.onCreated.emit({ ...item });
  await tick();
  assert.deepEqual(checkpoint.alarms, [{ name: 'dldm-recover', delayInMinutes: 1 }]);
  const restarted = await startWorker({ ...context, name: context.name + ' restart', after() {} },
    checkpoint.data, undefined, (d, browser) => {
      chrome.downloads = d;
      browser.paused = true;
      chrome.alarms.create = () => alarms.push('unexpected retry');
    });
  const [tx] = await restarted.send({ type: 'pending' });
  assert.equal(tx.phase, 'pausing');
  assert.ok(restarted.item.paused);
  assert.deepEqual(restarted.calls, []);
  assert.equal(restarted.data.notice.key, 'needsReview');
  assert.equal(alarms.length, 1);
});

for (const stage of ['before prepare', 'before cancel']) {
  for (const [property, changed] of Object.entries({
    danger: 'uncommon', filename: 'renamed.zip', totalBytes: 10,
    mime: 'application/octet-stream', finalUrl: 'https://site.example/new.zip'
  })) {
    test('candidate change during final settings read: ' + stage + ' / ' + property, async context => {
      const gate = Promise.withResolvers();
      const { downloads, local, calls, item, send } = await startWorker(context,
        { settings: automatic }, undefined, d => { chrome.downloads = d; });
      const get = local.get;
      let blocked = false;
      local.get = async key => {
        if (key === 'settings' && item.paused && !blocked &&
            calls.at(-1)?.action === (stage === 'before prepare' ? 'ping' : 'prepare')) {
          blocked = true;
          await gate.promise;
        }
        return get(key);
      };
      downloads.onCreated.emit({ ...item });
      await tick();
      assert.ok(blocked);
      for (const current of [changed, item[property]]) {
        const previous = item[property];
        item[property] = current;
        downloads.onChanged.emit({ id: item.id, [property]: { previous, current } });
      }
      gate.resolve();
      await tick();
      assert.equal(item.paused, false);
      assert.equal(item.state, 'in_progress');
      assert.deepEqual(calls.map(m => m.action), stage === 'before prepare'
        ? ['ping'] : ['ping', 'prepare', 'abort']);
      assert.deepEqual(await send({ type: 'pending' }), []);
    });
  }
}

test('initial filename discovery, our own pause and unrelated events allow takeover', async context => {
  const { downloads, calls, item } = await startWorker(context,
    { settings: automatic }, undefined, d => { chrome.downloads = d; });
  downloads.pause = async id => {
    item.paused = true;
    downloads.onChanged.emit({
      id, paused: { previous: false, current: true },
      filename: { previous: '', current: item.filename },
      canResume: { previous: false, current: true }
    });
    downloads.onChanged.emit({ id: id + 1, danger: { current: 'uncommon' } });
    downloads.onChanged.emit({ id, canResume: { current: true } });
  };
  downloads.onCreated.emit({ ...item, filename: '' });
  downloads.onChanged.emit({ id: item.id, filename: { previous: '', current: item.filename } });
  await new Promise(resolve => setTimeout(resolve, 120));
  assert.deepEqual(calls.map(m => m.action), ['ping', 'prepare', 'commit']);
});

test('a failed or successful ping leaves the browser reminder intact', async context => {
  let ok = false;
  const { data, send } = await startWorker(context, {
    'tx:A': { ...pending('A', 'browser'), browserId: 4, resumeInBrowser: true }
  }, async () => ({ ok }));
  for (ok of [false, true]) {
    assert.equal(await send({ type: 'ping' }), ok);
    assert.deepEqual(data.notice, { ok: false, key: 'resumeInBrowser' });
    assert.ok(data['tx:A'].resumeInBrowser);
  }
});

function repause(downloads, item) {
  for (const paused of [false, true]) {
    item.paused = paused;
    downloads.onChanged.emit({ id: item.id, paused: { previous: !paused, current: paused } });
  }
}

for (const failure of ['search', 'resume', 'resume and manual takeover']) {
  test('a failed release cannot override a later independent pause: ' + failure, async context => {
    const { downloads, item, calls, send, ui } = await startWorker(context, {
      settings: { ...defaults, mode: 'ask' }
    }, undefined, downloads => { chrome.downloads = downloads; });
    const search = downloads.search, resume = downloads.resume;
    let searches = 0, resumes = 0;
    downloads.search = async () => {
      if (++searches === 3 && failure === 'search') throw Error('busy');
      return search();
    };
    downloads.resume = async () => {
      if (++resumes === 1 && failure !== 'search') {
        if (failure !== 'resume') repause(downloads, item);
        throw Error('busy');
      }
      return resume();
    };
    downloads.onCreated.emit({ ...item });
    await tick();
    assert.equal(item.paused, true);
    await send({ type: 'answer', id: ui.popup.searchParams.get('id'), accept: false });
    await tick();
    assert.equal(item.paused, failure === 'resume and manual takeover');
    assert.deepEqual(await send({ type: 'pending' }), []);
    if (!item.paused) repause(downloads, item);
    const count = resumes;
    chrome.alarms.onAlarm.emit({ name: 'dldm-recover' });
    await tick();
    assert.equal(item.paused, true);
    assert.equal(resumes, count);
    assert.deepEqual(calls.map(msg => msg.action), ['ping']);
  });
}

test('neither legacy records nor a fresh worker can claim a pause after the user paused again', async context => {
  const { item, data, send, calls } = await startWorker(context, {
    settings: { ...defaults, mode: 'manual' },
    'tx:A': { ...pending('A', 'paused'), browserId: 4 }, // previous worker already failed to resume
    'tx:B': { ...pending('B', 'preparing'), browserId: 4, attempts: 0 }
  }, undefined, (downloads, item) => {
    chrome.downloads = downloads;
    // The restart took place between the original pause and these browser events.
    repause(downloads, item);
  });
  assert.equal(item.paused, true);
  for (const tx of await send({ type: 'pending' })) assert.equal(tx.phase, 'browser');
  assert.ok(data['tx:A'].resumeInBrowser && data['tx:B'].resumeInBrowser);
  assert.equal(chrome.downloads, undefined);
  assert.deepEqual(calls, [{ action: 'abort', id: 'B' }]);
});

test('a later successful commit cannot hide a revoked browser pause', async context => {
  const { item, downloads, data, send, calls } = await startWorker(context, {
    settings: { ...defaults, mode: 'manual' },
    'tx:A': { ...pending('A', 'preparing'), browserId: 4, attempts: 0 },
    'tx:B': pending('B')
  }, undefined, (_, browser) => { browser.paused = true; });
  assert.deepEqual(calls, [{ action: 'abort', id: 'A' }, { action: 'commit', id: 'B' }]);
  assert.deepEqual(data.notice, { ok: false, key: 'resumeInBrowser' });
  assert.equal(data['tx:A'].phase, 'browser');
  assert.equal(data['tx:B'], undefined);
  chrome.downloads = downloads;
  chrome.permissions.onAdded.emit({ permissions: ['downloads'] });
  chrome.alarms.onAlarm.emit({ name: 'dldm-recover' });
  await tick();
  assert.equal(item.paused, true);
  assert.equal(chrome.downloads, undefined);
  assert.equal(data.notice.key, 'resumeInBrowser');
  assert.ok(await send(resolve(data['tx:A'], 'forget')));
  assert.equal(calls.length, 2);
  assert.equal(data.notice, undefined);
});

for (const stage of ['before pause', 'before prepare', 'preparing saved', 'before cancel']) {
  for (const change of ['off', 'exclude', 'off and back']) {
    test('settings changes invalidate handoff ' + stage + ': ' + change, async context => {
      const gate = Promise.withResolvers();
      const { item, downloads, calls, local, send } = await startWorker(context, {
        settings: automatic
      }, undefined, d => { chrome.downloads = d; });
      const search = downloads.search, save = local.set;
      const stop = { 'before pause': 1, 'before prepare': 2, 'before cancel': 3 }[stage];
      let queries = 0, reached = false;
      downloads.search = async () => {
        if (++queries === stop) { reached = true; await gate.promise; }
        return search();
      };
      local.set = async values => {
        await save(values);
        if (stage === 'preparing saved' && Object.values(values)[0]?.phase === 'preparing') {
          reached = true;
          await gate.promise;
        }
      };
      downloads.onCreated.emit({ ...item });
      await tick();
      assert.equal(reached, true);
      await local.set({ settings: change === 'exclude'
        ? { ...automatic, block: ['site.example'] } : { ...automatic, mode: 'off' } });
      if (change === 'off and back') await local.set({ settings: automatic });
      gate.resolve();
      await tick();
      assert.equal(item.state, 'in_progress');
      assert.equal(item.paused, false);
      assert.deepEqual(calls.map(msg => msg.action),
        stage === 'before cancel' ? ['ping', 'prepare', 'abort'] : ['ping']);
      assert.deepEqual(await send({ type: 'pending' }), []);
    });
  }
}

test('an issued cancellation still commits when the receipt is positive after disabling', async context => {
  const gate = Promise.withResolvers();
  const { downloads, local, item, calls } = await startWorker(context, {
    settings: automatic
  }, undefined, d => { chrome.downloads = d; });
  const cancel = downloads.cancel;
  downloads.cancel = async () => { await gate.promise; return cancel(); };
  downloads.onCreated.emit({ ...item });
  await tick();
  await local.set({ settings: { ...defaults, mode: 'off' } });
  gate.resolve();
  await tick();
  assert.equal(item.error, 'USER_CANCELED');
  assert.deepEqual(calls.map(msg => msg.action), ['ping', 'prepare', 'commit']);
  assert.equal(calls[1].id, calls[2].id);
});

test('a fresh pause during native prepare revokes browser cancellation and automatic resume', async context => {
  const gate = Promise.withResolvers();
  const { downloads, item, calls, send } = await startWorker(context, {
    settings: automatic
  }, async msg => {
    if (msg.action === 'prepare') await gate.promise;
    return { ok: true };
  }, d => { chrome.downloads = d; });
  downloads.onCreated.emit({ ...item });
  await tick();
  assert.equal(item.paused, true);
  repause(downloads, item);
  gate.resolve();
  await tick();
  assert.equal(item.state, 'in_progress');
  assert.equal(item.paused, true);
  assert.deepEqual(calls.map(msg => msg.action), ['ping', 'prepare', 'abort']);
  assert.deepEqual(await send({ type: 'pending' }), []);
});

test('a declined prompt frees the next slot before browser release finishes', async context => {
  const gate = Promise.withResolvers();
  const { downloads, ui, item, calls, send } = await startWorker(context, {
    settings: { ...defaults, mode: 'ask' }
  }, undefined, d => { chrome.downloads = d; });
  const second = { ...item, id: 5, filename: 'second.zip' };
  const byId = id => id === second.id ? second : item;
  downloads.pause = async id => { byId(id).paused = true; };
  downloads.search = async ({ id }) => [{ ...byId(id) }];
  downloads.resume = async id => {
    if (id === item.id) await gate.promise;
    byId(id).paused = false;
  };
  downloads.onCreated.emit({ ...item });
  await tick();
  const firstId = ui.popup.searchParams.get('id');
  await send({ type: 'answer', id: firstId, accept: false });
  await tick();
  assert.equal(await send({ type: 'prompt', id: firstId }), null);
  downloads.onCreated.emit({ ...second });
  await tick();
  const nextId = ui.popup.searchParams.get('id');
  assert.notEqual(firstId, nextId);
  assert.equal((await send({ type: 'prompt', id: nextId })).filename, 'second.zip');
  assert.equal(item.paused, true);
  gate.resolve();
  await send({ type: 'answer', id: nextId, accept: false });
  await tick();
  assert.equal(item.paused || second.paused, false);
  assert.deepEqual(calls.map(msg => msg.action), ['ping', 'ping']);
});

for (const count of [50, 200]) {
  test('recovery storage cost with waiting records: ' + count, async context => {
    const data = { settings: { ...defaults, mode: 'ask' } };
    for (let i = 0; i < count; ++i) data['tx:' + i] = pending(String(i), 'uncertain');
    if (count === 50) data['tx:P'] = { ...pending('P', 'paused'), browserId: 4, attempts: 0 };
    const stats = { lists: 0, singleReads: 0, notices: 0, readsUntilLookup: null, resumes: 0 };
    const { calls } = await startWorker(context, data, undefined, (downloads, browser, local) => {
      const read = local.get, save = local.set;
      local.get = key => {
        if (key == null) stats.lists++;
        if (key?.startsWith('tx:')) stats.singleReads++;
        return read(key);
      };
      local.set = value => {
        if (value.notice) stats.notices++;
        return save(value);
      };
      chrome.downloads = downloads;
      browser.paused = true;
      downloads.search = async () => { stats.readsUntilLookup = stats.singleReads; return [{ ...browser }]; };
      downloads.resume = async () => { stats.resumes++; browser.paused = false; };
    });
    context.diagnostic(JSON.stringify({ count, ...stats }));
    assert.equal(stats.lists, 2);
    assert.equal(stats.notices, 1);
    assert.equal(stats.singleReads, count === 50 ? 1 : 0);
    assert.equal(stats.readsUntilLookup, count === 50 ? 1 : null);
    assert.equal(stats.resumes, 0);
    assert.deepEqual(calls, []);
    assert.equal(data.notice.key, count === 50 ? 'resumeInBrowser' : 'needsReview');
  });
}

test('browser rollback is not delayed by an earlier slow commit', async context => {
  const gate = Promise.withResolvers();
  const { item, data } = await startWorker(context, {
    settings: { ...defaults, mode: 'ask' }, 'tx:N': pending('N'),
    'tx:P': { ...pending('P', 'paused'), browserId: 4, attempts: 0 }
  }, async () => { await gate.promise; return { ok: true }; },
  (downloads, browser) => { chrome.downloads = downloads; browser.paused = true; });
  assert.equal(item.paused, true);
  assert.equal(data['tx:P'].phase, 'browser');
  assert.ok(data['tx:N']);
  gate.resolve();
  await tick();
  assert.equal(data['tx:N'], undefined);
});

test('clearing the last browser reminder preserves remaining review items', async context => {
  const { data, send } = await startWorker(context, {
    'tx:A': { ...pending('A', 'browser'), browserId: 4, resumeInBrowser: true },
    'tx:B': { ...pending('B', 'browser'), browserId: 5, resumeInBrowser: true },
    'tx:C': pending('C', 'uncertain')
  });
  assert.equal(data.notice.key, 'resumeInBrowser');
  assert.ok(await send(resolve(data['tx:A'], 'forget')));
  assert.equal(data.notice.key, 'resumeInBrowser');
  assert.ok(await send(resolve(data['tx:B'], 'forget')));
  await tick();
  assert.equal(data.notice.key, 'needsReview');
  assert.equal(data.notice.ok, false);
});

test('a delayed acknowledgement cannot erase a newer host result', async context => {
  const gate = Promise.withResolvers();
  const { local, data, send, ui } = await startWorker(context, {
    'tx:A': { ...pending('A', 'browser'), browserId: 4, resumeInBrowser: true }
  });
  const remove = local.remove;
  let clearing = false;
  local.remove = async key => {
    if (key === 'notice') { clearing = true; await gate.promise; }
    return remove(key);
  };
  const acknowledged = send(resolve(data['tx:A'], 'forget'));
  await tick();
  assert.ok(clearing);
  const ping = send({ type: 'ping' });
  await tick();
  gate.resolve();
  assert.ok(await acknowledged);
  assert.ok(await ping);
  assert.deepEqual(data.notice, { key: 'connected', ok: true });
  assert.equal(ui.title, 'DLDM · 本地下载程序连接正常。');
});

test('acknowledgement during a slow success notice cannot leave a stale reminder badge', async context => {
  const gate = Promise.withResolvers();
  let blocked = false;
  const { data, send, ui } = await startWorker(context, {
    'tx:A': { ...pending('A', 'browser'), browserId: 4, resumeInBrowser: true },
    'tx:B': pending('B')
  }, undefined, () => {
    chrome.action.setBadgeBackgroundColor = async () => { blocked = true; await gate.promise; };
    chrome.action.setBadgeText = ({ text }) => { ui.badge = text; };
  });
  assert.ok(blocked);
  assert.equal(data.notice.key, 'resumeInBrowser');
  const acknowledgement = send(resolve(data['tx:A'], 'forget'));
  await tick();
  gate.resolve();
  assert.ok(await acknowledgement);
  await tick();
  assert.equal(data.notice, undefined);
  assert.equal(ui.badge, '');
  assert.equal(ui.title, 'DLDM · 浏览器接管设置');
});

test('a stale alarm snapshot cannot resurrect a dismissed browser reminder', async context => {
  const gate = Promise.withResolvers();
  const { local, data, send } = await startWorker(context, {
    'tx:A': { ...pending('A', 'browser'), browserId: 4, resumeInBrowser: true }
  });
  const read = local.get;
  let delayed = false;
  local.get = async key => {
    const result = await read(key);
    if (key === null && !delayed) { delayed = true; await gate.promise; }
    return result;
  };
  chrome.alarms.onAlarm.emit({ name: 'dldm-recover' });
  await tick();
  assert.ok(delayed);
  assert.ok(await send(resolve(data['tx:A'], 'forget')));
  await tick();
  gate.resolve();
  await tick();
  assert.ok(await send({ type: 'ping' }));
  assert.equal(data['tx:A'], undefined);
  assert.deepEqual(data.notice, { key: 'connected', ok: true });
});

test('a download between granting access and saving the new mode leaves the grant intact', async context => {
  const { local, item, downloads, calls } = await startWorker(context);
  chrome.downloads = downloads;
  chrome.permissions.onAdded.emit({ permissions: ['downloads'] });
  downloads.onCreated.emit({ ...item, id: 1 });
  await tick();
  assert.equal(chrome.downloads, downloads);
  assert.deepEqual(calls, []);
  await local.set({ settings: automatic });
  await tick();
  downloads.onCreated.emit({ ...item });
  await tick();
  assert.deepEqual(calls.map(m => m.action), ['ping', 'prepare', 'commit']);
});

test('a sweep defers permission cleanup until all open saves have finished or disconnected', async context => {
  const { downloads } = await startWorker(context, { 'tx:A': pending('A', 'uncertain') });
  const first = chrome.runtime.connect({ name: 'save-download-mode' });
  const second = chrome.runtime.connect({ name: 'save-download-mode' });
  chrome.downloads = downloads;
  chrome.permissions.onAdded.emit({ permissions: ['downloads'] });
  chrome.alarms.onAlarm.emit({ name: 'dldm-recover' });
  await tick();
  first.disconnect();
  await tick();
  assert.equal(chrome.downloads, downloads);
  second.disconnect();
  await tick();
  assert.equal(chrome.downloads, undefined);
});

for (const phase of ['uncertain', 'missing', 'pausing']) {
  test('a delayed final sweep read cannot revive a dismissed ' + phase + ' reminder', async context => {
    const gate = Promise.withResolvers();
    const { local, data, send } = await startWorker(context, {
      'tx:A': { ...pending('A', phase), browserId: 4 }
    });
    const read = local.get;
    let lists = 0;
    local.get = async key => {
      const value = await read(key);
      if (key === null && ++lists === 2) await gate.promise;
      return value;
    };
    chrome.alarms.onAlarm.emit({ name: 'dldm-recover' });
    await tick();
    assert.equal(lists, 2);
    assert.ok(await send(resolve(data['tx:A'], 'forget')));
    assert.equal(data.notice, undefined);
    assert.ok(await send({ type: 'ping' }));
    gate.resolve();
    await tick();
    assert.deepEqual(data.notice, { key: 'connected', ok: true });
  });
}

test('dismissing a review item keeps the remaining missing transaction visible', async context => {
  const { data, send } = await startWorker(context, {
    'tx:A': pending('A', 'uncertain'), 'tx:B': pending('B', 'missing')
  });
  assert.ok(await send(resolve(data['tx:A'], 'forget')));
  assert.deepEqual(data.notice, { key: 'missingTransaction', ok: false });
  assert.ok(await send(resolve(data['tx:B'], 'forget')));
  assert.equal(data.notice, undefined);
});

test('retrying a stalled abort retains its error until recovery removes the record', async context => {
  let attempts = 0, badge;
  const { data, send } = await startWorker(context, {
    'tx:A': { ...pending('A', 'aborting'), attempts: 3 }
  }, async () => {
    if (++attempts === 1) throw new Error('offline');
    return { ok: true };
  }, () => {
    chrome.action.setBadgeText = ({ text }) => { badge = text; };
  });
  assert.equal(data.notice.key, 'needsReview');
  assert.ok(await send(resolve(data['tx:A'], 'recover')));
  assert.equal(data['tx:A'].attempts, 4);
  assert.equal(data.notice.key, 'recoveryFailed');
  assert.equal(badge, '!');
  assert.ok(await send(resolve(data['tx:A'], 'recover')));
  assert.equal(data['tx:A'], undefined);
  assert.equal(data.notice, undefined);
  assert.equal(badge, '');
});

test('the alarm clears a failed abort reminder after its last retry succeeds', async context => {
  let attempts = 0, badge;
  const { data, calls } = await startWorker(context, {
    'tx:A': { ...pending('A', 'aborting'), attempts: 0 }
  }, async () => {
    if (++attempts === 1) throw new Error('offline');
    return { ok: true };
  }, () => {
    chrome.action.setBadgeText = ({ text }) => { badge = text; };
  });
  assert.equal(data['tx:A'].attempts, 1);
  assert.equal(data.notice.key, 'recoveryFailed');
  assert.equal(badge, '!');
  chrome.alarms.onAlarm.emit({ name: 'dldm-recover' });
  await tick();
  assert.deepEqual(calls.map(m => m.action), ['abort', 'abort']);
  assert.equal(data['tx:A'], undefined);
  assert.equal(data.notice, undefined);
  assert.equal(badge, '');
});
