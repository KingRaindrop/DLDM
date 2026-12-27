import { test } from 'node:test';
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { readFile } from 'node:fs/promises';
import { defaults, parseSettings, candidate, httpLink } from '../chromium/rules.js';

const item = {
  state: 'in_progress', paused: false, danger: 'safe', incognito: false, totalBytes: 10 * 1048576,
  filename: 'C:\\Users\\name\\Downloads\\Archive.TAR.GZ',
  url: 'https://site.example/redirect', finalUrl: 'https://cdn.site.example/Archive.TAR.GZ',
  mime: 'application/gzip'
};
const fields = { mode: 'auto', allow: 'site.example', block: 'private.site.example', minMiB: '10', types: '.zip，TAR.GZ' };
const prefs = parseSettings(fields);

test('unpacked host ID, no page access, no incognito, downloads optional', async () => {
  const manifest = JSON.parse(await readFile(new URL('../chromium/manifest.json', import.meta.url)));
  const hex = createHash('sha256').update(Buffer.from(manifest.key, 'base64')).digest('hex');
  const id = hex.slice(0, 32).replace(/./g, x => String.fromCharCode(97 + parseInt(x, 16)));
  assert.equal(id, 'joklcacfcndbkoimedhlknndiochioog');
  assert.equal(manifest.incognito, 'not_allowed');
  assert.equal(manifest.host_permissions, undefined);
  assert.equal(manifest.permissions.includes('downloads'), false);
  assert.deepEqual(manifest.optional_permissions, ['downloads']);
  assert.equal(defaults.mode, 'manual');
});

test('valid public candidate carries only basename, not absolute path', () => {
  assert.deepEqual(candidate(item, prefs), {
    url: item.finalUrl, filename: 'Archive.TAR.GZ', mime: item.mime, size: item.totalBytes, manual: false
  });
  assert.ok(candidate({ ...item, totalBytes: 1 }, { ...prefs, mode: 'ask' }));
  assert.equal(candidate(item, defaults), null);
  assert.equal(candidate(item, { ...defaults, mode: 'off' }), null);
});

test('reject unverified downloads, wrong suffix, private addresses and unsafe targets', () => {
  const rejected = [
    { url: 'https://site.example.evil.com/f' }, { url: 'https://evilsite.example/f' },
    { finalUrl: 'https://elsewhere.example/f' }, { finalUrl: 'https://a.private.site.example/f' },
    { url: 'https://site.example/f?token=123' }, { finalUrl: 'blob:https://site.example/f' },
    { filename: 'link.exe' }, { filename: 'bad\u202ename.zip' }, { filename: '' },
    { filename: 'wrong.gz' }, { mime: 'text/html; charset=utf-8' }, { totalBytes: 1024 },
    { totalBytes: -1 }, { danger: 'asyncScanning' }, { danger: 'file' }, { danger: 'unwanted' },
    { state: 'complete' }, { incognito: true }, { byExtensionId: 'a' }, { paused: true }
  ];
  for (const change of rejected) {
    assert.equal(candidate({ ...item, ...change }, prefs), null, JSON.stringify(change));
  }
  for (const url of ['http://127.0.0.1/f', 'http://[::1]/f', 'http://localhost/f', 'http://box.local/f']) {
    assert.equal(candidate({ ...item, url }, { ...prefs, mode: 'ask' }), null);
  }
});

test('invalid rules fail closed; context menu accepts only HTTP(S) without credentials', () => {
  for (const allow of ['', '*.example.com', 'bad_host', 'bad/url', 'site.example:80', 'https://site.example']) {
    assert.throws(() => parseSettings({ ...fields, allow }));
  }
  for (const url of ['http://u:p@bad.example', 'blob:https://site.example/1', 'file:///tmp/a', 'data:,x', 'x']) {
    assert.equal(httpLink(url), null);
  }
  assert.equal(httpLink('http://localhost:1234/a.zip#bottom').href, 'http://localhost:1234/a.zip');
});
