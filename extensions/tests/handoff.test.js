import { test } from 'node:test';
import assert from 'node:assert/strict';
import { Handoff, transactionKey } from '../chromium/handoff.js';
import { defaults } from '../chromium/rules.js';

const initial = {
  id: 7, url: 'https://cdn.example/a.zip', finalUrl: 'https://cdn.example/a.zip',
  filename: 'C:\\Downloads\\a.zip', totalBytes: 1024, state: 'in_progress', danger: 'safe',
  paused: false, mime: 'application/zip'
};

function fixture() {
  const item = { ...initial };
  const settings = { ...defaults, mode: 'auto', allow: ['cdn.example'], minMiB: 0 };
  const txs = new Map();
  const calls = [];
  const messages = [];
  const api = {
    lookup: async () => ({ ...item }),
    settings: async () => settings,
    ask: async () => true,
    notify: async () => {},
    store: {
      async set(entry) {
        const [[key, tx]] = Object.entries(entry);
        assert.equal(Object.hasOwn(tx, 'url'), false);
        assert.equal(Object.hasOwn(tx, 'filename'), false);
        txs.set(key, structuredClone(tx));
      },
      async remove(key) { txs.delete(key); }
    },
    async host(message) {
      calls.push(message.action);
      messages.push(message);
      if (message.action === 'commit') {
        assert.equal(txs.get(transactionKey(message.id)).phase, 'committing');
      }
    },
    downloads: {
      async pause() { calls.push('pause'); item.paused = true; },
      async resume() { calls.push('resume'); item.paused = false; },
      async cancel() {
        calls.push('cancel');
        item.state = 'interrupted';
        item.error = 'USER_CANCELED';
      }
    }
  };
  const handoff = new Handoff(api);
  return {
    api, handoff, calls, messages, item, settings, txs,
    run: () => handoff.automatic({ ...item }, { ...settings })
  };
}

test('automatic pauses, verifies prepare, cancels, checks result, commits once', async () => {
  const f = fixture();
  await f.run();
  assert.deepEqual(f.calls, ['ping', 'pause', 'prepare', 'cancel', 'commit']);
  assert.equal(f.messages[1].filename, 'a.zip');
  assert.equal(f.messages[1].manual, false);
  assert.equal(f.messages[1].id, f.messages[2].id);
  assert.equal(f.txs.size, 0);
});

test('only one concurrent download reserves the prompt, even before ping returns', async () => {
  for (const mode of ['ask', 'auto']) {
    const f = fixture();
    f.settings.mode = mode;
    if (mode === 'auto') f.item.finalUrl = 'http://cdn.example/a.zip';
    const gate = Promise.withResolvers();
    const host = f.api.host;
    f.api.host = async message => { await host(message); await gate.promise; };
    f.api.ask = async () => false;
    const first = f.run();
    const second = f.handoff.automatic({ ...f.item, id: 8 }, f.settings);
    assert.deepEqual(f.calls, ['ping']);
    gate.resolve();
    await Promise.all([first, second]);
    assert.deepEqual(f.calls, ['ping', 'pause', 'resume']);
    await f.run();
    assert.deepEqual(f.calls.slice(3), ['ping', 'pause', 'resume']);
  }
});

test('prompt slot is freed after early exits, errors and changed state', async () => {
  for (const reason of ['offline', 'completed', 'pause', 'store', 'ask', 'prepare', 'accepted']) {
    const f = fixture();
    f.settings.mode = 'ask';
    const api = f.api;
    const host = api.host, pause = api.downloads.pause, save = api.store.set;
    const fail = async () => { throw Error(reason); };
    if (reason === 'offline') api.host = fail;
    if (reason === 'completed') api.lookup = async () => ({ ...f.item, state: 'complete' });
    if (reason === 'pause') api.downloads.pause = fail;
    if (reason === 'store') api.store.set = fail;
    if (reason === 'ask') api.ask = fail;
    if (reason === 'prepare') api.host = m => m.action === 'prepare' ? fail() : host(m);
    await f.run();
    api.host = host;
    api.lookup = async () => ({ ...f.item });
    api.downloads.pause = pause;
    api.store.set = save;
    api.ask = async () => false;
    Object.assign(f.item, initial);
    delete f.item.error;
    f.calls.length = 0;
    await f.run();
    assert.deepEqual(f.calls, ['ping', 'pause', 'resume'], reason);
  }
});

test('manual requests and prompt-free HTTPS rules are independent of a busy confirmation', async () => {
  const f = fixture();
  f.api.promptBusy = () => true;
  await f.handoff.manual('http://cdn.example/a.zip');
  assert.deepEqual(f.calls, ['prepare', 'commit']);
  f.calls.length = 0;
  await f.run();
  assert.deepEqual(f.calls, ['ping', 'pause', 'prepare', 'cancel', 'commit']);
});

test('manual prepares exact wire shape without touching browser downloads', async () => {
  const f = fixture();
  f.api.ask = async (id, info) => {
    assert.equal(info.warning, 'http');
    assert.equal(info.manual, true);
    assert.equal(f.txs.size, 0);
    f.calls.push('ask');
    return true;
  };
  await f.handoff.manual('http://localhost/a.zip');
  assert.deepEqual(f.calls, ['ask', 'prepare', 'commit']);
  assert.deepEqual(f.messages[0], {
    action: 'prepare', id: f.messages[1].id, url: 'http://localhost/a.zip',
    filename: '', mime: '', manual: true, size: -1
  });
  assert.match(f.messages[1].id, /^[a-f0-9-]{36}$/);
  assert.equal(f.txs.size, 0);
});

test('manual HTTP refusal discloses only host and leaves no record, HTTPS skips prompt', async () => {
  const f = fixture();
  const prompts = [];
  f.api.ask = async (id, info) => { prompts.push(info); return false; };
  await f.handoff.manual('HTTP://site.example:8000/private/file?token=secret');
  assert.deepEqual(prompts, [{
    host: 'site.example:8000', filename: '', size: -1, manual: true, warning: 'http'
  }]);
  assert.deepEqual(f.calls, []);
  assert.equal(f.txs.size, 0);
  await f.handoff.manual('https://site.example/file');
  assert.equal(prompts.length, 1);
  assert.deepEqual(f.calls, ['prepare', 'commit']);
});

test('HTTP always asks exactly once, before prepare, even in automatic mode', async () => {
  for (const mode of ['ask', 'auto']) {
    for (const accept of [true, false]) {
      const f = fixture();
      f.settings.mode = mode;
      f.item.finalUrl = 'http://cdn.example/a.zip';
      f.api.ask = async (id, info) => {
        f.calls.push(info.warning);
        return accept;
      };
      await f.run();
      assert.deepEqual(f.calls, accept
        ? ['ping', 'pause', 'http', 'prepare', 'cancel', 'commit']
        : ['ping', 'pause', 'http', 'resume']);
      assert.equal(f.txs.size, 0);
    }
  }
});

test('HTTP redirect to HTTPS warns and re-checks original link before accepting', async () => {
  const f = fixture();
  f.item.url = 'http://cdn.example/link';
  f.api.ask = async (id, info) => {
    f.calls.push(info.warning);
    f.item.url = 'http://cdn.example/other';
    return true;
  };
  await f.run();
  assert.deepEqual(f.calls, ['ping', 'pause', 'redirect', 'resume']);
});

test('no host or browser already paused means no takeover', async () => {
  const f = fixture();
  f.api.host = async () => { throw Error('disconnected'); };
  await f.run();
  f.item.paused = true;
  await f.run();
  assert.deepEqual(f.calls, []);
  assert.equal(f.txs.size, 0);
});

test('user refusal, timeout or settings change while deciding resumes the original', async () => {
  for (const scenario of ['timeout', 'decline', 'modeChanged']) {
    const f = fixture();
    f.settings.mode = 'ask';
    f.api.ask = async () => {
      if (scenario === 'timeout') throw Error();
      if (scenario === 'modeChanged') f.settings.mode = 'manual';
      return scenario !== 'decline';
    };
    await f.run();
    assert.deepEqual(f.calls, ['ping', 'pause', 'resume']);
    assert.equal(f.txs.size, 0);
  }
});

test('rejected or timed out prepare is rolled back before cancellation', async () => {
  const f = fixture();
  f.api.host = async ({ action }) => {
    f.calls.push(action);
    if (action === 'prepare') throw Error('timeout');
  };
  await f.run();
  assert.deepEqual(f.calls, ['ping', 'pause', 'prepare', 'resume', 'abort']);
  assert.equal(f.txs.size, 0);
});

test('browser finishes during cancel or changes its danger flag before cancel', async () => {
  const f = fixture();
  f.api.downloads.cancel = async () => { f.item.state = 'complete'; };
  await f.run();
  assert.deepEqual(f.calls, ['ping', 'pause', 'prepare', 'abort']);
  assert.equal(f.txs.size, 0);

  const g = fixture();
  g.api.host = async ({ action }) => {
    g.calls.push(action);
    if (action === 'prepare') g.item.danger = 'file';
  };
  await g.run();
  assert.deepEqual(g.calls, ['ping', 'pause', 'prepare', 'resume', 'abort']);
});

test('ambiguous cancellation waits for user action instead of committing', async () => {
  const f = fixture();
  f.api.downloads.cancel = async () => { f.item.state = 'interrupted'; f.item.error = 'CRASH'; };
  await f.run();
  const [tx] = f.txs.values();
  assert.equal(tx.phase, 'uncertain');
  await f.handoff.recover(tx);
  assert.deepEqual(f.calls, ['ping', 'pause', 'prepare']);
  await f.handoff.recover(tx, 'forget');
  assert.equal(f.calls.at(-1), 'abort');
  assert.equal(f.txs.size, 0);
});

test('revocation after cancel is issued preserves the prepared job for review', async () => {
  for (const lostReply of [false, true]) {
    const f = fixture();
    f.api.downloads.cancel = async () => {
      f.calls.push('cancel');
      f.api.lookup = async () => { throw Error('revoked'); };
      f.api.downloads = undefined;
      if (lostReply) throw Error('lost reply');
    };
    await f.run();
    const [tx] = f.txs.values();
    assert.equal(tx.phase, 'uncertain');
    await new Handoff(f.api).recover(tx);
    assert.deepEqual(f.calls, ['ping', 'pause', 'prepare', 'cancel']);
  }
});

test('before cancellation a revoked permission and a lost abort retry only the native abort', async () => {
  const f = fixture();
  const host = f.api.host;
  f.api.host = async message => {
    await host(message);
    if (message.action === 'prepare') {
      f.api.lookup = async () => { throw Error('revoked'); };
      f.api.hasDownloads = async () => false;
    }
    if (message.action === 'abort') throw Error('lost reply');
  };
  await f.run();
  const [tx] = f.txs.values();
  assert.equal(tx.phase, 'aborting');
  assert.equal(tx.attempts, 1);
  f.api.host = host;
  f.api.hasDownloads = async () => true;
  f.api.lookup = async () => ({ ...f.item });
  await new Handoff(f.api).recover(tx);
  assert.equal(f.item.paused, true);
  assert.deepEqual(f.calls, ['ping', 'pause', 'prepare', 'abort', 'abort']);
  assert.equal(f.messages.at(-1).id, tx.id);
  const [reminder] = f.txs.values();
  assert.equal(reminder.phase, 'browser');
  assert.equal(reminder.resumeInBrowser, true);
  await new Handoff(f.api).recover(reminder, 'forget');
  assert.equal(f.txs.size, 0);
  assert.equal(f.messages.length, 4);
});

test('a failed browser resume does not block native abort or repeat a successful abort', async () => {
  const f = fixture();
  const host = f.api.host;
  f.api.host = async message => {
    await host(message);
    if (message.action === 'prepare') throw Error('timeout');
  };
  const resume = f.api.downloads.resume;
  f.api.downloads.resume = async () => { throw Error('busy'); };
  await f.run();
  const [tx] = f.txs.values();
  assert.equal(tx.phase, 'browser');
  assert.equal(tx.resumeInBrowser, true);
  assert.equal(f.item.paused, true);
  assert.deepEqual(f.calls, ['ping', 'pause', 'prepare', 'abort']);
  f.api.downloads.resume = resume;
  await new Handoff(f.api).recover(tx);
  assert.equal(f.item.paused, true);
  assert.deepEqual(f.calls, ['ping', 'pause', 'prepare', 'abort']);
  assert.equal(f.txs.size, 1);
});

test('lost commit reply after cancellation is retried with same id across restart', async () => {
  const f = fixture();
  const host = f.api.host;
  f.api.host = async message => {
    await host(message);
    if (message.action === 'commit') throw Error('lost reply');
  };
  await f.run();
  const [tx] = f.txs.values();
  assert.equal(tx.phase, 'committing');
  f.api.host = host;
  await new Handoff(f.api).recover(tx);
  assert.deepEqual(f.calls, ['ping', 'pause', 'prepare', 'cancel', 'commit', 'commit']);
  assert.deepEqual(f.messages.at(-1), f.messages.at(-2));
  assert.equal(f.txs.size, 0);
});

test('a restart cannot infer ownership from the saved phase or retry count', async () => {
  const f = fixture();
  f.item.paused = true;
  await f.handoff.recover({ id: 'one', phase: 'pausing', browserId: 7 });
  assert.deepEqual(f.calls, []);
  await f.handoff.recover({ id: 'two', phase: 'preparing', browserId: 7 });
  assert.deepEqual(f.calls, ['abort']);
  assert.equal(f.item.paused, true);
  assert.equal(f.txs.get(transactionKey('two')).phase, 'browser');
});

test('A06 retries a lost abort without resuming a second, independent browser pause', async () => {
  const f = fixture();
  const host = f.api.host;
  f.api.host = async message => {
    await host(message);
    if (message.action === 'prepare' || message.action === 'abort') throw Error('lost reply');
  };
  await f.run();
  const [tx] = f.txs.values();
  assert.equal(tx.phase, 'aborting');
  assert.equal(tx.attempts, 1);
  assert.equal(f.item.paused, false);
  f.item.paused = true;
  f.api.host = host;
  await new Handoff(f.api).recover(tx);
  assert.equal(f.item.paused, true);
  assert.deepEqual(f.calls, ['ping', 'pause', 'prepare', 'resume', 'abort', 'abort']);
  assert.equal(f.messages.at(-1).id, tx.id);
  assert.equal(f.txs.size, 0);
});

test('A06 waits for a delayed cancellation or completion before choosing an owner', async () => {
  for (const terminal of ['interrupted', 'complete']) {
    const f = fixture();
    let reads = 0;
    f.api.downloads.cancel = async () => { f.calls.push('cancel'); };
    f.api.lookup = async () => {
      if (f.calls.includes('cancel') && ++reads === 2) {
        f.item.state = terminal;
        if (terminal === 'interrupted') f.item.error = 'USER_CANCELED';
      }
      return { ...f.item };
    };
    await f.run();
    assert.equal(reads >= 2, true);
    assert.deepEqual(f.calls, ['ping', 'pause', 'prepare', 'cancel', terminal === 'complete' ? 'abort' : 'commit']);
    assert.equal(f.txs.size, 0);
  }
});

test('A06 ambiguous cancellation retains the prepared transaction across a worker restart', async () => {
  const f = fixture();
  f.api.downloads.cancel = async () => { f.calls.push('cancel'); };
  await f.run();
  const [tx] = f.txs.values();
  assert.equal(tx.phase, 'uncertain');
  const restarted = new Handoff(f.api);
  await restarted.recover({ ...tx, phase: 'cancelling' });
  assert.equal(f.txs.get(transactionKey(tx.id)).phase, 'uncertain');
  assert.deepEqual(f.calls, ['ping', 'pause', 'prepare', 'cancel']);
  await restarted.recover(tx, 'forget');
  assert.equal(f.calls.at(-1), 'abort');
  assert.equal(f.txs.size, 0);
});
