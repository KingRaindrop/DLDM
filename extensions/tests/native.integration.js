// Optional Windows integration test. Build the native host before running this file.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { createServer } from 'node:http';
import { once } from 'node:events';
import { spawn } from 'node:child_process';
import { access, mkdtemp, readFile, rm } from 'node:fs/promises';
import { fileURLToPath } from 'node:url';
import { basename, dirname, join } from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';
import { Handoff } from '../chromium/handoff.js';

const executable = fileURLToPath(new URL('../../build/dldm.exe', import.meta.url));
const testRoot = dirname(fileURLToPath(import.meta.url));
const origin = 'chrome-extension://joklcacfcndbkoimedhlknndiochioog/';

async function execute(env, args, frame) {
  const child = spawn(executable, args, { env, windowsHide: true, timeout: 12000 });
  const chunks = [];
  const errors = [];
  child.stdout.on('data', chunk => chunks.push(chunk));
  child.stderr.on('data', chunk => errors.push(chunk));
  child.stdin.on('error', () => {}); // A startup failure can close stdin before the write.
  child.stdin.end(frame);
  const [code, signal] = await once(child, 'close');
  assert.equal(code, 0, 'dldm.exe exit ' + (code ?? signal) + ' ' + Buffer.concat(errors).toString());
  return Buffer.concat(chunks);
}

test('unregistered Native Messaging host • prepare / abort / commit / replay / file bytes', async t => {
  await access(executable);
  const folder = await mkdtemp(join(testRoot, '.dldm-smoke-'));
  const env = { ...process.env, DLDM_HOME: folder, DLDM_DOWNLOADS: folder };
  const bytes = Buffer.alloc(128 * 1024 + 21);
  for (let i = 0; i < bytes.length; ++i) bytes[i] = i % 239;
  const filename = '浏览器样本.bin';
  const mime = 'application/octet-stream';
  const server = createServer((req, res) => {
    const range = /^bytes=(\d+)-(\d+)$/.exec(req.headers.range || '');
    const start = range ? Number(range[1]) : 0;
    const end = range ? Number(range[2]) : bytes.length - 1;
    const headers = {
      ETag: '"browser-v1"', 'Content-Type': mime, 'Content-Length': end - start + 1,
      'Content-Disposition': "attachment; filename*=UTF-8''" + encodeURIComponent(filename)
    };
    if (range) headers['Content-Range'] = 'bytes ' + start + '-' + end + '/' + bytes.length;
    res.writeHead(range ? 206 : 200, headers);
    res.end(bytes.subarray(start, end + 1));
  });
  t.after(async () => {
    server.close();
    server.closeAllConnections();
    // The worker exits shortly after the last transfer. Delete only our unique test directory.
    assert.equal(dirname(folder), testRoot);
    assert.match(basename(folder), /^\.dldm-smoke-[a-z0-9]{6}$/i);
    await delay(1400);
    await rm(folder, { recursive: true, force: true, maxRetries: 5, retryDelay: 250 });
  });
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  const url = 'http://127.0.0.1:' + server.address().port + '/sample.bin';
  const list = async () => JSON.parse(await execute(env, ['list']));
  async function native(message) {
    const body = Buffer.from(JSON.stringify(message));
    const header = Buffer.alloc(4);
    header.writeUInt32LE(body.length);
    const reply = await execute(env, [origin, '--parent-window=0'], Buffer.concat([header, body]));
    assert.equal(reply.readUInt32LE(0), reply.length - 4);
    return JSON.parse(reply.subarray(4));
  }
  assert.equal((await native({ action: 'ping' })).ok, true);
  const initial = await list();
  assert.equal(initial.directory, folder);
  assert.deepEqual(initial.tasks, []);

  // Host-level verification with known metadata. Automatic browser rules skip loopback.
  const id = crypto.randomUUID();
  const prepare = { action: 'prepare', id, filename, mime, size: bytes.length, manual: false, url };
  assert.equal((await native({ ...prepare, size: bytes.length + 100 })).ok, false);
  assert.equal((await native({ ...prepare, filename: '../invalid.bin' })).ok, false);
  assert.equal((await native(prepare)).state, 'ready');
  assert.deepEqual((await list()).tasks, []);
  assert.equal((await native({ action: 'abort', id })).ok, true);
  const missing = await native({ action: 'commit', id });
  assert.equal(missing.ok, false);
  assert.equal(missing.code, 'unknown_transaction');

  const records = new Map();
  const requests = [];
  const notices = [];
  const handoff = new Handoff({
    async ask(id, info) {
      assert.equal(info.warning, 'http');
      assert.equal(info.manual, true);
      assert.equal(requests.length, 0);
      return true;
    },
    store: {
      async set(entry) { for (const [key, tx] of Object.entries(entry)) records.set(key, tx); },
      async remove(key) { records.delete(key); }
    },
    async host(request) {
      requests.push(request);
      const reply = await native(request);
      assert.equal(reply.ok, true, JSON.stringify(reply));
    },
    async notify(ok, text) { notices.push({ ok, text }); }
  });
  await handoff.manual(url);
  assert.equal(notices.at(-1)?.ok, true, JSON.stringify(notices));
  assert.deepEqual(requests.map(r => r.action), ['prepare', 'commit']);
  assert.equal(records.size, 0);
  assert.equal((await native(requests[1])).ok, true);
  let jobs = [];
  for (let i = 0; i < 50; ++i) {
    jobs = (await list()).tasks;
    if (jobs[0]?.state === 'completed' || jobs[0]?.state === 'failed') break;
    await delay(120);
  }
  assert.equal(jobs.length, 1);
  assert.equal(jobs[0].state, 'completed', JSON.stringify(jobs));
  assert.equal(jobs[0].name, filename);
  assert.equal(jobs[0].id, requests[1].id);
  const saved = await readFile(join(folder, filename));
  assert.ok(saved.equals(bytes));
});
